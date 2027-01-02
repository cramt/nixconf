# Distributed builds across whichever fleet machines are switched on. Members
# are the hosts whose host.nix sets `builder` (see modules/flake/hosts.nix);
# each one serves builds to the others and offloads to them in turn, so it
# doesn't matter which machine `just deploy` runs from. Determinate Nix, like
# upstream Nix, offloads to any peer with a free slot even while local max-jobs
# slots sit idle (build-remote only checks local capacity when no peer is free).
# Felix's local-first patch never made it upstream.
{ inputs, ... }: {
  flake.nixosModules."networking.build-pool" = { config, lib, pkgs, hostDir, buildPool, ... }:
    let
      self = baseNameOf hostDir;
      peers = lib.filterAttrs (name: _: name != self) buildPool;
      machinesFile = "/run/build-pool/machines";
      member = buildPool ? ${self};
      # iets with the derivation feed and `tri` (both on the iets-tri pin).
      iets = inputs.iets-tri.packages.${pkgs.stdenv.hostPlatform.system}.default;
      ietsFeed = pkgs.runCommand "iets-feed" { } ''
        mkdir -p $out/bin
        ln -s ${lib.getExe' iets "iets"} $out/bin/iets-feed
      '';
      # `tri` is iets run under that name: iets' own `nix` with
      # triskaidekaphile building, and the real nix for anything else or
      # anything that fails (iets src/cli/classic/tri.rs). A binary wrapper,
      # not a symlink, so it finds this triskaidekaphile whatever PATH says;
      # iets dispatches on argv[0], which --argv0 keeps `tri`.
      tri = pkgs.runCommand "tri" { nativeBuildInputs = [ pkgs.makeBinaryWrapper ]; } ''
        makeBinaryWrapper ${lib.getExe' iets "iets"} $out/bin/tri --argv0 tri \
          --set-default TRI_TRISKAIDEKAPHILE ${lib.getExe' config.programs.triskaidekaphile.package "triskaidekaphile"}
      '';
      # Same on every member, since peers dial each other's.
      loadPort = 38780;
      grpcPort = 50051;

      # Rendered inside the probe's double quotes: $slots is filled in per run.
      machineLine = peer: lib.concatStringsSep " " [
        "ssh-ng://nix-ssh@${peer.address}"
        (lib.concatStringsSep "," peer.systems)
        "/etc/ssh/ssh_host_ed25519_key"
        "$slots"
        (toString peer.speedFactor)
        (lib.concatStringsSep "," peer.features)
        "-"
      ];
    in
    {
      imports = [
        inputs.nix-grpc-store.nixosModules.server
        inputs.triskaidekaphile.nixosModules.default
      ];

      options.myNixOS.tri.enable = lib.mkEnableOption ''
        `tri`, iets' `nix` with triskaidekaphile building across the pool,
        and the real nix for everything else. On by default on every pool
        member; a machine that only sends builds out (a laptop) sets it
        itself
      '' // { default = member; };

      config = lib.mkMerge [
      (lib.mkIf config.myNixOS.tri.enable {
        # iets roots every closure it builds under ~/.cache/iets/roots and
        # never lets one go, so a builder keeps every whole-fleet deploy it
        # ever ran: on luna 2026-12-29, 18 roots back to Dec 14 pinned ~160G
        # of a 228G root, and the min-free GC looped freeing nothing while
        # builds queued on its lock. A root iets still uses is rewritten on
        # each run, so ageing by mtime only drops the ones nothing asked for
        # in two days. Remove once iets expires its own roots.
        systemd.user.tmpfiles.rules = ["e %C/iets/roots - - - m:2d"];
        # triskaidekaphile with the pool as its machines, so a plain
        # `triskaidekaphile build DRV` places each build on whichever member
        # will finish it first. Home is this machine's own daemon, whichever
        # machine that is (a desktop running `tri` builds there, and the
        # pool helps); a peer is reached over grpc where it serves it, else
        # ssh-ng as the user running it (a trusted user everywhere,
        # modules/base); a desktop (builder.spare) only lends what its owner
        # leaves idle. Each run pushes its metrics and trace to this host's
        # OTLP agent, which tags them with the host and forwards them to
        # luna (modules/services/otel.nix), and keeps its record in
        # ~/.local/state/triskaidekaphile/runs.
        # iets with the derivation feed comes as `iets-feed`, beside the
        # `iets` the dev bundle installs, so `iets-feed eval-jobs … |
        # triskaidekaphile stream` builds while it evaluates.
        programs.triskaidekaphile =
          let
            url = peer:
              if peer.grpc
              then "grpc://${peer.address}:${toString grpcPort}?insecure=1"
              else "ssh-ng://${peer.address}";
          in
          {
            enable = true;
            stores = [ "daemon" ] ++ lib.mapAttrsToList (_: url) (lib.filterAttrs (_: p: !p.spare) peers);
            spares = lib.mapAttrsToList (_: url) (lib.filterAttrs (_: p: p.spare) peers);
            evaluator = ietsFeed;
          };
        environment.systemPackages = [
          tri
          # deploy-rs's `nix` under `just deploy`, which links it there
          (pkgs.writeShellApplication {
            name = "tri-deploy-rs-nix";
            runtimeInputs = [ pkgs.jq pkgs.git pkgs.coreutils ietsFeed ];
            text = builtins.readFile ./_build-pool/deploy-rs-nix.sh;
          })
        ];

        programs.ssh.knownHosts = lib.mapAttrs (_: peer: {
          hostNames = [ peer.address ];
          publicKey = peer.hostKey;
        }) peers;

        # Nix's build hook and triskaidekaphile reach peers over ssh with no
        # keepalive (`ssh -G`: ServerAliveInterval 0), so a peer that drops
        # off mid-build holds its connection until TCP keepalive gives up,
        # about 2 hours (triskaidekaphile docs/research/simulator.md,
        # question 3). Keepalives are ssh's own, answered by sshd, so a
        # build that prints nothing for an hour is not cut.
        programs.ssh.extraConfig = lib.concatMapStrings (peer: ''
          Host ${peer.address}
            ServerAliveInterval 15
            ServerAliveCountMax 4
        '') (lib.attrValues peers);
      })

      (lib.mkIf member {
        # The store over gRPC as well as ssh, for clients that dial grpc://
        # (triskaidekaphile): one TLS-less HTTP/2 connection carries every
        # worker-protocol session, where ssh opens a session and a process
        # per connection; about 20 at once tripped sshd's MaxStartups. Plain
        # text on purpose: the port is closed on the LAN (only tailscale0 is
        # a trusted interface), and every tailnet device is ours. Clients are
        # trusted, since they ship unsigned build inputs, as over ssh-ng.
        services.nix-grpc-daemon = lib.mkIf buildPool.${self}.grpc {
          enable = true;
          listen = "0.0.0.0:${toString grpcPort}";
          trustClients = true;
        };
        port-selector.set-ports.${toString grpcPort} = lib.mkIf buildPool.${self}.grpc "nix_grpc_daemon";

        nix.sshServe = {
          enable = true;
          protocol = "ssh-ng";
          write = true;
          # Untrusted, the daemon refuses the peer's unsigned build inputs.
          trusted = true;
          keys = lib.mapAttrsToList (_: peer: peer.hostKey) peers;
        };

        # A client keeping a member awake while it has builds there reaches it
        # over ssh, which logind counts as neither a local nor an active
        # session, so blocking sleep asks for admin auth nobody can type
        # (allow_any = auth_admin_keep in org.freedesktop.login1.policy).
        # saturn sat at its login screen with GDM's 15-minute auto-suspend
        # due and no way for a bench on luna to hold it up. Wheel could
        # already do this with a password; this drops the prompt for these
        # two actions only.
        security.polkit.extraConfig = ''
          polkit.addRule(function(action, subject) {
            if ((action.id == "org.freedesktop.login1.inhibit-block-sleep" ||
                 action.id == "org.freedesktop.login1.inhibit-block-idle") &&
                subject.isInGroup("wheel")) {
              return polkit.Result.YES;
            }
          });
        '';

        # A cgroup per build, so the daemon reports each build's CPU time in
        # its result, to a client over ssh as well. Without it a scheduler
        # only knows a remote build's wall time, not how many cores it used,
        # and costs crowding by guesswork. ~0.3 ms a build; a cancelled
        # build is then killed with cgroup.kill. nix-daemon.service already
        # has Delegate=yes. (triskaidekaphile docs/research/build-overheads.md)
        nix.settings.experimental-features = [ "cgroups" ];
        nix.settings.use-cgroups = true;

        # Pipelined derivations: an input-addressed derivation that requires
        # builder-rpc-v0 submits outputs while it builds (`nix store
        # submit-output`), so triskaidekaphile can start what needs only those
        # outputs before it ends (nix-src's pipelined-outputs patch, and
        # triskaidekaphile docs/research/pipelined-derivations.md). The daemon
        # takes such builds only with dynamic-derivations on, and with it the
        # store advertises the builder-rpc-v0 system feature, unless nix.conf
        # lists system-features, as NixOS does, hence the extra one. Peers
        # list it in the machines file (`builder.features`,
        # modules/flake/hosts.nix). Input-addressed ones need no
        # ca-derivations.
        nix.settings.extra-experimental-features = [ "dynamic-derivations" ];
        nix.settings.extra-system-features = [ "builder-rpc-v0" ];

        # A build dir in RAM, which triskaidekaphile gives a build only when
        # its history says the scratch tree fits with room to spare, and
        # otherwise not (it finds this path when it describes the machine).
        # Under load, luna's configure-heavy builds ran ~2.4x faster with it
        # (bench set ram1). Nix's own build-dir stays where each host has it:
        # the Windows ISO needs ~25G of scratch. A tmpfs of its own, not
        # /run, so a build that fills it fails alone (triskaidekaphile then
        # builds it again on disk) and takes nothing else in /run with it.
        # A quarter of RAM, since no member has swap and tmpfs pages can't
        # be reclaimed. 0755: Nix refuses a build-dir under anything
        # world-writable, and tmpfs defaults to 1777.
        fileSystems."/nix/var/nix/builds-ram" = {
          device = "tmpfs";
          fsType = "tmpfs";
          options = [ "mode=0755" "size=25%" ];
        };

        # Without distributedBuilds the nixpkgs module forces `builders` to null.
        nix.distributedBuilds = true;
        nix.settings = {
          builders = "@${machinesFile}";
          # Builders fetch cached deps themselves instead of us uploading them.
          builders-use-substitutes = true;
        };

        # The build hook only counts the slots *this* client holds, so it
        # can't tell a peer busy with its own work (luna streaming, another
        # client's builds) from an idle one. Each member answers with its
        # 1-minute load and core count; tailscale0 is a trusted interface, so
        # this is reachable over the tailnet and nowhere the firewall guards.
        port-selector.set-ports.${toString loadPort} = "build_pool_load";
        systemd.sockets.build-pool-load = {
          wantedBy = [ "sockets.target" ];
          listenStreams = [ (toString loadPort) ];
          socketConfig.Accept = true;
        };
        systemd.services."build-pool-load@" = {
          description = "Report load and core count to a build pool peer";
          path = [ pkgs.coreutils ];
          script = ''
            read -r load _ < /proc/loadavg
            echo "$load $(nproc)"
          '';
          serviceConfig = {
            StandardInput = "socket";
            StandardOutput = "socket";
            DynamicUser = true;
          };
        };

        # Nix's build hook (Determinate Nix here) is started per derivation,
        # re-reads the machine list each time and only skips a dead builder
        # for that one derivation, so a static list
        # with a powered-off peer costs a connect timeout per uncached build.
        # Listing only the peers that answer right now makes offline ones free.
        #
        # Each peer gets maxJobs scaled by its idle fraction, rounded:
        # luna (8 cores, maxJobs 2) keeps both slots under load 2, one under
        # load 6, and drops out entirely past that until it calms down. A peer
        # that's up but doesn't answer on loadPort (not yet deployed with it)
        # keeps its full maxJobs.
        systemd.services.build-pool-probe = {
          description = "List the reachable, not-overloaded build pool peers for the nix daemon";
          path = [ pkgs.coreutils pkgs.bash pkgs.gawk ];
          serviceConfig = {
            Type = "oneshot";
            RuntimeDirectory = "build-pool";
            RuntimeDirectoryPreserve = true;
          };
          script = ''
            tmp=$(mktemp -d)
            trap 'rm -rf "$tmp"' EXIT
            ${lib.concatStrings (lib.mapAttrsToList (name: peer: ''
              (
                timeout 2 bash -c '</dev/tcp/${peer.address}/22' 2>/dev/null || exit 0
                slots=${toString peer.maxJobs}
                if reply=$(timeout 2 bash -c 'exec 3<>/dev/tcp/${peer.address}/${toString loadPort}; cat <&3' 2>/dev/null) \
                    && [ -n "$reply" ]; then
                  slots=$(awk -v m=${toString peer.maxJobs} '{ s = int(m * ($2 - $1) / $2 + 0.5); print (s < 0 ? 0 : s) }' <<<"$reply")
                fi
                [ "$slots" -gt 0 ] || exit 0
                echo "${machineLine peer}" > "$tmp/${name}"
              ) &
            '') peers)}
            wait
            cat "$tmp"/* > ${machinesFile}.new 2>/dev/null || : > ${machinesFile}.new
            mv ${machinesFile}.new ${machinesFile}
          '';
        };
        systemd.timers.build-pool-probe = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnActiveSec = "0";
            OnUnitActiveSec = "15s";
            AccuracySec = "1s";
          };
        };
      })
      ];
    };
}
