# A host that was off during `just deploy` applies that deploy when it's back.
#
# For each host it had to skip, `just deploy` puts the closure on luna, roots
# it there and records "<deploy start time> <store path>" (catch-up-record).
# Every other host asks luna for its record on a timer, copies the path and
# activates it (_catch-up/client.sh). It never evaluates or builds.
#
# Only root on luna writes records, which is whoever could run the deploy
# anyway. Hosts trust luna by its Tailscale certificate (myNixOS.tailnet-https):
# plain HTTP would let any network that spoofs the name before tailscaled is up
# hand a host its next system.
{ inputs, ... }: let
  site = import ../../myLib/site.nix;
  inherit (site.catch_up) port;
  webroot = "/var/lib/catch-up-server";
  records = "${webroot}/records";
  roots = "/nix/var/nix/gcroots/catch-up";
in {
  flake.nixosModules."services.catch-up" = { config, lib, pkgs, ... }: let
    cfg = config.myNixOS.services.catch-up;
    isServer = config.networking.hostName == site.catch_up.host;
  in {
    options.myNixOS.services.catch-up = {
      enable = lib.mkEnableOption "myNixOS.services.catch-up" // { default = true; };
      confirmTimeout = lib.mkOption {
        type = lib.types.ints.positive;
        default = 120;
        description = "Seconds a host has to reach luna after switching before it rolls back. The default is deploy-rs's confirmTimeout (modules/flake/deploy.nix).";
      };
    };

    config = lib.mkIf cfg.enable (lib.mkMerge [
      (lib.mkIf isServer {
        port-selector.set-ports.${toString port} = "catch-up";
        port-selector.auto-assign = [ "harmonia" ];

        services.harmonia.cache = {
          enable = true;
          settings.bind = "127.0.0.1:${toString config.port-selector.ports.harmonia}";
        };

        # Not with `handle` or `route`: caddy sorts those before `respond`, so
        # they'd answer ahead of tailnet-https's 403 for off-tailnet clients.
        myNixOS.tailnet-https.ports.${toString port} = ''
          @records path /records/*
          @cache not path /records/*
          root @records ${webroot}
          file_server @records
          reverse_proxy @cache 127.0.0.1:${toString config.port-selector.ports.harmonia}
        '';

        systemd.tmpfiles.rules = [
          "d ${webroot} 0755 root root"
          "d ${records} 0755 root root"
          "d ${roots} 0755 root root"
        ];

        environment.systemPackages = [
          (pkgs.writeShellApplication {
            name = "catch-up-record";
            runtimeInputs = [ pkgs.coreutils pkgs.util-linux config.nix.package ];
            runtimeEnv = { RECORDS = records; ROOTS = roots; };
            text = builtins.readFile ./_catch-up/record.sh;
          })
        ];
      })

      (lib.mkIf (!isServer) {
        systemd.services.catch-up = {
          description = "Apply the deploy this host was offline for";
          after = [ "network-online.target" "tailscaled.service" ];
          wants = [ "network-online.target" ];
          # It runs switch-to-configuration, which must not stop it, neither for
          # a changed unit nor for one the new system no longer has.
          restartIfChanged = false;
          unitConfig.X-StopOnRemoval = false;
          environment = {
            HOME = "/root";
            URL = "https://${site.catch_up.host}.${site.tailnet_domain}:${toString port}";
            HOST = config.networking.hostName;
            CONFIRM_TIMEOUT = toString cfg.confirmTimeout;
          };
          serviceConfig = {
            Type = "oneshot";
            StateDirectory = "catch-up";
            ExecStart = lib.getExe (pkgs.writeShellApplication {
              name = "catch-up";
              # gnused: deploy-rs-activate expects it on PATH.
              runtimeInputs = [ pkgs.coreutils pkgs.curl pkgs.gnused config.nix.package ];
              text = builtins.readFile ./_catch-up/client.sh;
            });
          };
        };
        # Polling also covers the tailnet coming back and resume from suspend,
        # which have no event common to every host. One small request a run.
        systemd.timers.catch-up = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "30s";
            OnUnitInactiveSec = "5min";
          };
        };
      })
    ]);
  };

  perSystem = { system, pkgs, lib, ... }: {
    checks = lib.optionalAttrs (system == "x86_64-linux") {
      catch-up = import ./_catch-up/test.nix { inherit inputs pkgs lib site; };
    };
  };
}
