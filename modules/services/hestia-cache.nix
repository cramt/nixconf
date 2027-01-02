# The fleet binary cache. CI's build legs push everything they build to
# ghcr.io through hestia (.github/workflows/build.yml), and hosts substitute
# from it through hestia's read-only daemon. hestia only serves through a
# local HTTP daemon, never to Nix directly.
#
# Per CI runner system, a host either reads luna's daemon over the tailnet or
# runs its own on localhost straight from ghcr (`source.<system>`). One enum
# per system, so a host can't do both for the same one. Most hosts read luna:
# the daemon peaked at ~878 MB RSS there, which eros/mercury/venus can't
# spare. The big machines opt into their own so that luna being off (as it was
# overnight on 2026-12-28) doesn't take their cache with it. The server, whichever
# host site.hestia.host names, can only be "local", and is the one that
# listens beyond localhost.
#
# Unsigned narinfos, so `trusted=true`: only this repo's workflows can push
# to the package (fork PRs get read-only tokens), the same people a cachix
# token trusted. The tailnet carries luna's, and tailscale0 is the only
# interface its ports are open on.
{inputs, ...}: let
  site = import ../../myLib/site.nix;
  h = site.hestia;
in {
  flake.nixosModules."services.hestia-cache" = {
    config,
    lib,
    pkgs,
    ...
  }: let
    cfg = config.myNixOS.services.hestia-cache;
    isServer = config.networking.hostName == h.host;
    localPorts = lib.filterAttrs (system: _: cfg.source.${system} == "local") h.ports;
    address = system:
      if cfg.source.${system} == "local"
      then "127.0.0.1"
      else "${h.host}.${site.tailnet_domain}";
    listen =
      if isServer
      then "[::]"
      else "127.0.0.1";
    hestia = inputs.hestia.packages.${pkgs.stdenv.hostPlatform.system}.default;
  in {
    options.myNixOS.services.hestia-cache = {
      enable =
        lib.mkEnableOption "myNixOS.services.hestia-cache"
        // {default = true;};

      source = lib.mapAttrs (system: _:
        lib.mkOption {
          type = lib.types.enum (
            if isServer
            then ["local"]
            else [h.host "local"]
          );
          default =
            if isServer
            then "local"
            else h.host;
          description = ''
            Where this host's ${system} substitutions come from: ${h.host}'s daemon
            over the tailnet, or a daemon of its own on localhost reading ghcr
            directly (~0.9 GB RSS at peak).
          '';
        })
      h.ports;
    };

    config = lib.mkIf cfg.enable (lib.mkMerge [
      {
        # priority 30 asks it before cache.nixos.org (40). It holds no
        # upstream-signed paths (CI's upstream-cache-filter), so those miss
        # here in one cheap lookup.
        nix.settings.substituters =
          lib.mapAttrsToList
          (system: port: "http://${address system}:${toString port}?trusted=true&priority=30")
          h.ports;
      }

      (lib.mkIf (localPorts != {}) {
        port-selector.set-ports =
          lib.mapAttrs' (system: port: lib.nameValuePair (toString port) "hestia-${system}") localPorts;

        systemd.services =
          lib.mapAttrs' (system: port:
            lib.nameValuePair "hestia-${system}" {
              description = "hestia substituter for CI's ${system} builds";
              wantedBy = ["multi-user.target"];
              wants = ["network-online.target"];
              after = ["network-online.target"];
              # It lists ghcr at startup and exits if it can't, so a boot
              # without DNS or a route yet used to burn the default five starts
              # in ~5s and leave the host without its cache until a reboot.
              # Retry forever instead, backing off to once a minute.
              unitConfig.StartLimitIntervalSec = 0;
              # Public package: anonymous pulls, read-only.
              environment.HESTIA_OCI = h.oci;
              serviceConfig = {
                ExecStart = lib.escapeShellArgs ([
                    "${hestia}/bin/hestia"
                    "serve"
                    "--read-only"
                    "--listen"
                    "${listen}:${toString port}"
                    "--socket"
                    "/run/hestia-${system}/hook.sock"
                    "--system"
                    system
                    "--branch"
                    (builtins.head h.branches)
                  ]
                  ++ lib.concatMap (b: ["--serve-branch" b]) (builtins.tail h.branches)
                  # A CI push is visible within a minute; a relist is a few
                  # anonymous registry requests.
                  ++ ["--reload-interval" "60"]);
                Restart = "always";
                RestartSec = 1;
                RestartSteps = 6;
                RestartMaxDelaySec = "1min";
                DynamicUser = true;
                RuntimeDirectory = "hestia-${system}";
              };
            })
          localPorts;
      })
    ]);
  };
}
