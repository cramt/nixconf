# Work's tailnet next to the fleet one, both up at once, for ssh into work's
# machines.
#
# The fleet tailscaled owns tailscale0, the 100.64.0.0/10 route, routing table
# 52 and the system DNS. A second kernel-mode daemon would fight it for all of
# that (real multi-tailnet support is tailscale/tailscale#183), so this one
# runs in userspace: no interface, no routes, no DNS. ssh reaches work's
# machines through `tailscale nc`, which dials over that daemon's netstack and
# resolves names against work's netmap. Only the hosts in sshHosts go that
# way, so a bare `ssh <name>` works for them and nothing else is captured.
#
# Shields up: a userspace node hands incoming connections to localhost, which
# would put everything bound there in reach of a tailnet whose ACLs we don't
# control.
{ ... }: {
  flake.nixosModules."services.work-tailnet" = {
    config,
    lib,
    pkgs,
    ...
  }: let
    cfg = config.myNixOS.services.work-tailnet;
    tailscale = config.services.tailscale.package;
    socket = "/run/tailscale-work/tailscaled.sock";
    # The fleet tailscaled has 41641.
    port = 41642;
    cli = pkgs.writeShellScriptBin "tailscale-work" ''
      exec ${lib.getExe tailscale} --socket=${socket} "$@"
    '';
  in {
    options.myNixOS.services.work-tailnet = {
      enable = lib.mkEnableOption "a second, userspace tailscaled for the work tailnet";
      authKeyReference = lib.mkOption {
        type = lib.types.strMatching "op://.+";
        description = "1Password reference to work's auth key (reusable, or the node can't rejoin after a state wipe).";
      };
      loginServer = lib.mkOption {
        type = lib.types.str;
        default = "https://controlplane.tailscale.com";
        description = "Work's control server; set it if they run headscale.";
      };
      sshHosts = lib.mkOption {
        type = lib.types.nonEmptyListOf (lib.types.strMatching "[a-z0-9-]+");
        description = "Work machines `ssh <name>` reaches over the work tailnet, by their MagicDNS short name.";
      };
    };

    config = lib.mkIf cfg.enable {
      myNixOS.secrets.workTailnetAuthKey = {
        reference = cfg.authKeyReference;
        services = ["tailscaled-work-up"];
      };

      environment.systemPackages = [cli];
      # Direct connections instead of DERP relays; nothing else listens here.
      networking.firewall.allowedUDPPorts = [port];

      programs.ssh.extraConfig = ''
        Host ${lib.concatStringsSep " " cfg.sshHosts}
          ProxyCommand ${lib.getExe cli} nc %h %p
      '';

      systemd.services.tailscaled-work = {
        description = "Tailscale node agent for the work tailnet (userspace)";
        wantedBy = ["multi-user.target"];
        after = ["network-online.target"];
        wants = ["network-online.target"];
        serviceConfig = {
          ExecStart = lib.escapeShellArgs [
            "${tailscale}/bin/tailscaled"
            "--tun=userspace-networking"
            "--statedir=/var/lib/tailscale-work"
            "--socket=${socket}"
            "--port=${toString port}"
          ];
          StateDirectory = "tailscale-work";
          StateDirectoryMode = "0700";
          RuntimeDirectory = "tailscale-work";
          Restart = "on-failure";
        };
      };

      # Like the fleet's tailscaled-autoconnect, but a node that's already in
      # gets `set` on every start, so a changed flag lands on the next switch
      # without a re-login.
      systemd.services.tailscaled-work-up = {
        description = "Join the work tailnet";
        after = ["tailscaled-work.service"];
        requires = ["tailscaled-work.service"];
        wantedBy = ["multi-user.target"];
        path = [cli pkgs.jq];
        serviceConfig = {
          Type = "oneshot";
          # Active after it exits, so switch-to-configuration restarts it
          # when its flags change.
          RemainAfterExit = true;
          Restart = "on-failure";
          RestartSec = 30;
        };
        unitConfig.StartLimitIntervalSec = 0;
        script = let
          # `set` takes these too; the login server only changes on a fresh `up`.
          setFlags = [
            "--hostname=${config.networking.hostName}"
            "--shields-up"
            # So ssh's ProxyCommand can run `tailscale-work nc` as cramt.
            "--operator=cramt"
          ];
        in ''
          for _ in $(seq 30); do
            tailscale-work status --json >/dev/null 2>&1 && break
            sleep 1
          done
          if [ "$(tailscale-work status --json | jq -r .BackendState)" = Running ]; then
            tailscale-work set ${lib.escapeShellArgs setFlags}
          else
            tailscale-work up --reset \
              --auth-key "$(cat ${config.myNixOS.secrets.workTailnetAuthKey.path})" \
              --login-server=${cfg.loginServer} ${lib.escapeShellArgs setFlags}
          fi
        '';
      };
    };
  };
}
