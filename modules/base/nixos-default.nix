# NixOS base configuration — imported as nixosModules.default
# Provides core nix settings, overlays, and imports shared modules
{ inputs, ... }: {
  flake.nixosModules.default = { config, lib, pkgs, ... }: let
    determinate = inputs.nix-src.packages ? ${pkgs.stdenv.hostPlatform.system};
    otlpEndpoint = config.myNixOS.services.otel.otlpEndpoint;
  in {
    imports = [
      inputs.home-manager.nixosModules.home-manager
      inputs.stylix.nixosModules.stylix
      inputs.nixarr.nixosModules.default
      inputs.jellarr.nixosModules.default
      inputs.quadlet-nix.nixosModules.quadlet
      ./portselector.nix
    ];

    config = {
      systemd.user.settings.Manager.DefaultEnvironment = ''"PATH=/run/wrappers/bin:/etc/profiles/per-user/%u/bin:/nix/var/nix/profiles/default/bin:/run/current-system/sw/bin"'';
      stylix.enable = true;
      # facter's DHCP sets useDHCP per detected NIC, which starts dhcpcd on it
      # alongside NetworkManager. NM already owns DHCP wherever it runs.
      hardware.facter.detected.dhcp.enable = lib.mkIf config.networking.networkmanager.enable (lib.mkDefault false);
      services.gnome.gcr-ssh-agent.enable = false;
      # Determinate Nix (nix-src, no determinate-nixd) is the whole Nix, root
      # daemon included, on every platform nix-src builds for. venus (armv7l)
      # isn't one, so it keeps Felix (Alex's Lix fork, see overlays/default.nix),
      # whose package.nix cross-builds where stock nixpkgs lix can't. A Lix
      # security release still means rebasing Felix for venus.
      nix.package =
        if determinate
        then pkgs.determinate-nix
        else pkgs.felix;

      # quadlet-nix auto-enables when this is left null (its default), which
      # pulls podman — and transitively matplotlib — into the build of hosts that
      # never mentioned containers. Nothing in this repo uses quadlet today, so
      # off unless a host asks; mkDefault keeps that a one-liner.
      virtualisation.quadlet.enable = lib.mkDefault false;
      # nixpkgs' resolvconf.conf try-restarts nscd on every resolv.conf write to
      # flush glibc nscd's hosts cache. nsncd caches nothing, so all that does is
      # bounce it: a switch that restarts tailscaled rewrites resolv.conf 5+ times
      # in ~3s, trips nscd's StartLimitBurst, and leaves it failed, which fails
      # the activation and makes deploy-rs roll back (saturn, 2026-11-15).
      # resolvconf.conf is sourced as shell and extraConfig comes last, so this
      # reassignment wins. Drop it once nixpkgs gates libc_restart on
      # !enableNsncd; closest upstream report: https://github.com/NixOS/nixpkgs/issues/148306
      networking.resolvconf.extraConfig = lib.mkIf config.services.nscd.enableNsncd ''
        libc_restart=:
      '';
      # systemd-hostnamed is activated two ways at once: varlink through
      # systemd-hostnamed.socket, and D-Bus through org.freedesktop.hostname1.
      # On a systemd bump switch-to-configuration stops both, and NetworkManager
      # — which it restarts in the same run — asks hostname1 before the socket
      # comes back, so systemd refuses to start the socket over an already-live
      # service and activation exits 4 (deploy-rs then rolls the host back).
      # Not restarting it is safe: hostnamed exits when idle, so the new binary
      # gets picked up on the next activation anyway.
      # https://github.com/NixOS/nixpkgs/issues/449092
      # Drop this once that issue is closed.
      systemd.services.systemd-hostnamed.restartIfChanged = false;

      # avahi clears a stale /run/avahi-daemon/pid as root before dropping
      # privileges, but nixpkgs' sandbox bounds root to CAP_SYS_CHROOT/SETUID/
      # SETGID, so it can't unlink in the avahi-owned dir. One unclean exit (a
      # dbus-broker reload at boot did it on saturn, 2026-12-07) then fails every
      # later start, which deploy-rs turns into a rollback. "+" runs this outside
      # the sandbox; systemd only starts the unit with no instance running, so
      # the file is always stale here.
      # https://github.com/NixOS/nixpkgs/issues/554650
      # Drop once that issue is closed.
      systemd.services.avahi-daemon.serviceConfig.ExecStartPre = lib.mkIf config.services.avahi.enable [
        "+${pkgs.coreutils}/bin/rm -f /run/avahi-daemon/pid"
      ];

      # nix.optimise dedupes the store but never deletes from it, so a host
      # without a gc timer only grows: mars reached 100% of its 468G root
      # holding 103k unrooted paths (133G) against 3 live generations.
      # Declared here rather than per-host so a new host can't inherit the
      # unbounded default by omission.
      # Nightly, so a run only has a day of dead paths to delete: a weekly one
      # left the min-free GC below to do the collecting, mid-deploy (saturn
      # 2027-01-01 spent 40 min deleting between build and activation; luna's
      # deploy waited 31 min on the GC lock on 2026-12-29). 02:30 finishes
      # ahead of nix-optimise's 03:45, which then has less to hardlink.
      nix.gc = {
        automatic = true;
        dates = "02:30";
        # Generations are pruned by count below, not age: an age cutoff leaves
        # a host nobody deployed for two weeks with no rollback target at all.
        options = "";
      };
      systemd.services.nix-gc = {
        # A closure deploy-rs or catch-up has copied but not activated yet is
        # unrooted, so a GC in that window deletes it. A skipped night is
        # picked up by the next one.
        serviceConfig.ExecCondition = pkgs.writeShellScript "nix-gc-not-deploying" ''
          ! ${pkgs.procps}/bin/pgrep -x 'activate-rs|deploy|nh|nixos-rebuild|switch-to-confi' >/dev/null &&
            ! ${config.systemd.package}/bin/systemctl is-active -q catch-up.service
        '';
        # Five system generations is a few deploys of rollback (saturn makes
        # ~2 a day); the 38 that 14d kept there held only 18G beyond the
        # current system, but nothing needs them. As each profile's owner, so
        # root leaves nothing of its own in a home.
        preStart = ''
          for p in /nix/var/nix/profiles/system /nix/var/nix/profiles/per-user/*/* /home/*/.local/state/nix/profiles/*; do
            [[ -L $p && $p != *-link ]] || continue
            ${pkgs.util-linux}/bin/runuser -u "$(stat -c %U "$p")" -- \
              ${config.nix.package.out}/bin/nix-env -p "$p" --delete-generations +5
          done
        '';
      };

      # The nightly timer can't help a single build that fills the disk
      # between runs, so the daemon GCs mid-build once free space drops under
      # min-free, instead of dying with ENOSPC part-way through a closure.
      # Builds wait on that GC's lock for as long as it runs, and it deletes
      # until max-free is free or nothing dead is left, so it's an emergency
      # brake: min-free is 5% of the store's filesystem up to 20G (big enough
      # for the largest single build's output plus its /tmp build dir), and
      # each firing frees at most 10G past it. The old 5%/15% asked saturn's
      # 931G disk for 140G free on every firing, which sat at 94% and so
      # deleted every dead path in the store, at ~1G/min under the daemon's
      # idle IO class. Sized off the filesystem holding the store at boot,
      # since one fixed pair can't fit both luna's 228G root and an SD card:
      # the old 10G/50G kept a 98%-full luna permanently under min-free, and
      # the daemon re-runs a full-store GC every 3% of shrinkage there. Each
      # one deleted whatever deploy-rs had just copied over and not yet
      # activated (2026-11-15 deploy, missing activate-rs).
      # Wanted by multi-user.target, not nix-daemon.service: Lix's socket is
      # Accept=yes, so each connection is a nix-daemon@ instance and the plain
      # service never starts. Hung off it, this never ran on luna, the
      # !include read a missing file silently, and root fell to 4G free with
      # no mid-build GC (2026-11-29). Each instance reads nix.conf afresh, so
      # the file only has to exist before the socket takes connections.
      # Early boot, without default dependencies: those order it after
      # basic.target, which waits on sockets.target, which waits on
      # nix-daemon.socket, which waits on this. systemd broke that cycle by
      # dropping the socket, so saturn came up with no nix daemon (2026-11-30).
      systemd.services.nix-free-space = {
        description = "Size the nix daemon's min-free/max-free off the store's filesystem";
        wantedBy = [ "sockets.target" "multi-user.target" ];
        before = [ "nix-daemon.socket" "nix-daemon.service" "shutdown.target" ];
        after = [ "local-fs.target" ];
        requires = [ "local-fs.target" ];
        unitConfig.DefaultDependencies = false;
        conflicts = [ "shutdown.target" ];
        path = [ pkgs.coreutils ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          size=$(( $(stat -f -c '%b * %S' /nix/store) ))
          gib=$(( 1024 * 1024 * 1024 ))
          min_free=$(( size * 5 / 100 ))
          (( min_free > 20 * gib )) && min_free=$(( 20 * gib ))
          step=$(( size * 5 / 100 ))
          (( step > 10 * gib )) && step=$(( 10 * gib ))
          mkdir -p /run/nix
          {
            echo "min-free = $min_free"
            echo "max-free = $(( min_free + step ))"
          } > /run/nix/free-space.conf
        '';
      };
      nix.extraOptions = ''
        !include /run/nix/free-space.conf
        !include /etc/nix/otlp.conf
      '';

      # Behind !include, not nix.settings: nixpkgs validates nix.conf by
      # running `nix config show` in the sandbox, which with otlp on fails to
      # export there and warns, and the check fails on any warning. Felix
      # doesn't know these settings, so it never gets the file.
      environment.etc."nix/otlp.conf" = lib.mkIf (determinate && otlpEndpoint != null) {
        text = ''
          otlp = true
          otlp-endpoint = ${otlpEndpoint}
        '';
      };
      systemd.services.nix-daemon.restartTriggers =
        lib.mkIf (determinate && otlpEndpoint != null) [config.environment.etc."nix/otlp.conf".source];

      nix.daemonCPUSchedPolicy = "idle";
      nix.daemonIOSchedClass = "idle";
      nix.settings = {
        experimental-features = ["nix-command" "flakes"];
        # Honor the substituters/trusted-public-keys declared in flake.nix's
        # nixConfig. Without this, nix prints "ignoring untrusted flake
        # configuration setting 'extra-substituters'" and drops the flake's
        # caches (e.g. niri.cachix.org, only declared there), silently falling
        # back to building from source on any host where the system-level
        # substituters list below doesn't already cover them.
        accept-flake-config = true;
        # A cache that collects a NAR and gets it pushed again serves it under a
        # new URL. The default 30-day cache keeps the daemon on the old, now-404
        # one, so a build that should be fully cached rebuilds or crashes the
        # daemon instead (cachix did this: deploy 2026-10-13, flash-venus
        # 2026-11-07). One hour still covers back-to-back deploys.
        narinfo-cache-positive-ttl = 3600;
        # Hosts substitute from luna over the tailnet, and tailscale drops
        # packets to an offline peer rather than refusing them, so every
        # connect to a powered-off luna runs out the timeout, five attempts per
        # cache: 76s per substituter at Determinate's default 15s (Felix's 0
        # leaves it to the kernel, 136s each as curl measured). A live one answers in ~0.1s
        # even relayed; 5s makes a dead one cost 26s.
        connect-timeout = 5;
        trusted-users = ["cramt" "root"];
        substituters = [
          "https://nvf.cachix.org"
          "https://nixos-raspberrypi.cachix.org"
          # The CUDA team's Hydra: cache.nixos.org builds no unfree CUDA.
          # Fleet-wide because whichever host runs `just deploy` builds
          # luna's CUDA whisper.cpp.
          "https://cache.nixos-cuda.org"
        ];
        trusted-public-keys = [
          "nvf.cachix.org-1:GMQWiUhZ6ux9D5CvFFMwnc2nFrUHTeGaXRlVBXo+naI="
          "nixos-raspberrypi.cachix.org-1:4iMO9LXa8BqhU+Rpg6LQKiGa2lsNh/j2oiYLNOQ5sPI="
          "cache.nixos-cuda.org:74DUi4Ye579gUqzH4ziL9IyiJBlDpMRn9MBN8oNan9M="
        ];
        # flake.nix's nixConfig caches system-wide as well, read from the one
        # place they are written. accept-flake-config only reaches `nix`
        # commands on this flake; anything else talking to the daemon
        # (iets, which never applies a flake's nixConfig, triskaidekaphile,
        # a plain nix-build) ran without cache.numtide.com and the rest. On
        # a 5-host update, nix build fetched 304 paths from cache.numtide.com
        # that the others got more slowly elsewhere.
        extra-substituters = (import ../../flake.nix).nixConfig.extra-substituters;
        extra-trusted-public-keys = (import ../../flake.nix).nixConfig.extra-trusted-public-keys;
      };
      # /tmp lives on the root fs and survives reboots, so whatever a crashed
      # process leaves behind stays indefinitely -- mars was holding 1.4G of
      # orphaned puppeteer chrome profiles from runs weeks earlier.
      boot.tmp.cleanOnBoot = true;

      # Chromium reserves terabytes of address space (V8 pointer cages), so one
      # crashing headless renderer under agent-browser made systemd-coredump
      # chew CPU for its full 5-minute timeout, peak 13.5G RAM and write 45G
      # to a 94%-full root — then the next crash started another. With these
      # caps an oversized process only gets a journal entry, no core.
      systemd.coredump.settings.Coredump = {
        ProcessSizeMax = "2G";
        ExternalSizeMax = "2G";
        MaxUse = "5G";
      };

      programs.nix-ld.enable = true;
      nixpkgs = {
        overlays = import ../../overlays inputs;
        config.allowUnfree = true;
      };
    };
  };
}
