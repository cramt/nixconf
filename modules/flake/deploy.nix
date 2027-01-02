{ lib, config, inputs, ... }:
let
  platformsOf = name: let
    inherit (inputs.self.nixosConfigurations.${name}.config.nixpkgs) buildPlatform hostPlatform;
  in {
    localSystem = buildPlatform.system;
    crossSystem = hostPlatform.system;
  };
  hostSystem = name: (platformsOf name).crossSystem;

  # deploy-rs's own lib builds the activation binary from its flake's source.
  # Swap in nixpkgs' prebuilt deploy-rs while keeping deploy-rs's lib functions,
  # otherwise eros's aarch64 wrapper compiles Rust under binfmt on every deploy.
  # Documented pattern: https://github.com/serokell/deploy-rs#overall-usage
  #
  # Imported with the host's own build/host pair, so a cross-built host (venus)
  # gets a cross-compiled activate-rs instead of one nothing here can build.
  # Native hosts pass the same system twice, which nixpkgs treats as native.
  deployLibFor = platforms:
    let
      basePkgs = import inputs.nixpkgs platforms;
    in
    (import inputs.nixpkgs (platforms // {
      overlays = [
        inputs.deploy-rs.overlays.default
        (final: prev: {
          deploy-rs = {
            # v1.0.0's activate writes the cancel file before it rolls back, so
            # the client exits, its ssh session closes and the rollback dies
            # half way: profile reset, old system never switched to (saturn,
            # 2027-01-02 11:38). https://github.com/serokell/deploy-rs/issues/411,
            # fixed by #412. Drop once nixpkgs' deploy-rs is past 1.0.0.
            deploy-rs = basePkgs.deploy-rs.overrideAttrs (old: {
              patches = (old.patches or [ ]) ++ [
                (basePkgs.fetchpatch {
                  url = "https://github.com/serokell/deploy-rs/commit/80e48e420aa2ccffdb37cca09bce9b877607af6c.patch";
                  includes = [ "src/bin/activate.rs" ];
                  hash = "sha256-2QR5CDRxxRy0maGjCnrtF/uyBrYGDBEiGTj5v3EjodM=";
                })
              ];
            });
            inherit (prev.deploy-rs) lib;
          };
        })
      ];
    })).deploy-rs.lib;

  # The activation wrapper runs on the *target*, so index deploy-rs's lib by the
  # host's own platform rather than the deploying machine's — eros needs
  # aarch64. One lib per distinct platform, not per host: instantiating nixpkgs
  # is expensive and saturn/mars/luna/ganymede all share x86_64-linux. Keyed by
  # host system alone, which assumes no two hosts share a target but build it
  # from different platforms.
  deployLibs = lib.listToAttrs (map
    (name: lib.nameValuePair (hostSystem name) (deployLibFor (platformsOf name)))
    (builtins.attrNames config.nixosHosts));

  nodeFor = name: {
    # Never build on the target — eros is a 2GB Pi that falls over on eval
    # alone. Whoever runs `just deploy` builds, and the closure is copied.
    remoteBuild = false;

    # deploy-rs's activate.nixos, plus a timeout on the switch (catch-up's
    # client has the same). switch-to-configuration waits on its start jobs
    # with no limit, and a start job on a unit that Requires= a crash-looping
    # one never ends: the restarts keep re-queuing it under the same job id.
    # luna's 2027-01-01 rollback sat 4 hours on bazarr-api that way, holding
    # the switch lock against the next deploy.
    profiles.system.path = let
      nixos = inputs.self.nixosConfigurations.${name};
      inherit (nixos.config.boot) loader;
    in
      ((deployLibs.${hostSystem name}).activate.custom // {
        dryActivate = "$PROFILE/bin/switch-to-configuration dry-activate";
        boot = "$PROFILE/bin/switch-to-configuration boot";
        test = "$PROFILE/bin/switch-to-configuration test";
      })
      nixos.config.system.build.toplevel
      ''
        # work around https://github.com/NixOS/nixpkgs/issues/73404
        cd /tmp

        timeout ${toString switchTimeout} $PROFILE/bin/switch-to-configuration switch

        # https://github.com/serokell/deploy-rs/issues/31
        ${lib.optionalString loader.systemd-boot.enable
          "sed -i '/^default /d' ${loader.efi.efiSysMountPoint}/loader/loader.conf"}
      '';
  };

  switchTimeout = 900;

  # Over the tailnet, so a deploy works the same from off the home network.
  nodes = lib.mapAttrs
    (name: host: nodeFor name // { hostname = host.tailnetAddress; })
    config.nixosHosts;

  # Structure-only copy of the deploy tree; see the comment on `checks` below.
  schemaOnlyDeploy = inputs.self.deploy // {
    nodes = lib.mapAttrs
      (_: node: node // {
        profiles = lib.mapAttrs
          (_: profile: profile // { path = "<activation profile>"; })
          node.profiles;
      })
      inputs.self.deploy.nodes;
  };
  inherit (lib) mkOption types;
in
{
  # Everything `just deploy` can deploy, as data the Justfile dispatches on.
  # One tag per target, so a name can't be both a host and a phone: two files
  # contributing different tags under one name fails at eval. Each kind is
  # added by the module that owns it (phones.nix, infra.nix, below for hosts).
  options.deployTargets = mkOption {
    type = types.attrsOf (types.attrTag {
      infra = mkOption {
        description = "The Cloudflare/Tailscale infra (`nix run .#infra -- apply`). Goes first, so DNS for a new vhost exists before a host asks ACME for its cert.";
        type = types.submodule { };
      };
      nixos = mkOption {
        description = "A deploy-rs node of the same name.";
        type = types.submodule {
          options.address = mkOption { type = types.str; };
        };
      };
      phone = mkOption {
        description = "A arcanixConfiguration, applied with arcanix-rebuild over ssh.";
        type = types.submodule {
          options.address = mkOption { type = types.str; };
        };
      };
    });
    default = { };
  };

  config.deployTargets = lib.mapAttrs
    (_: node: { nixos.address = node.hostname; })
    nodes;

  config.flake.deployTargets = config.deployTargets;

  config.flake.deploy = {
    sshUser = "root";
    user = "root";
    # luna starts a lot of heavy units in one go (postgres, jellyfin,
    # the *arrs), and deploy-rs' 240s/30s defaults are sized for
    # a machine that activates in seconds. Too short and magic rollback reverts
    # a perfectly good deploy just for being slow. The client waits through
    # the switch and, when it fails, the rollback's switch, each bounded by
    # switchTimeout, so it doesn't walk away mid-rollback.
    activationTimeout = 2 * switchTimeout + 60;
    confirmTimeout = 120;

    inherit nodes;
  };

  # Schema validation for the above. Only for platforms we actually deploy to,
  # so `nix flake check` on darwin doesn't instantiate nixpkgs for nothing.
  #
  # The check validates the *shape* of the deploy attrset, but rendering that
  # attrset to JSON makes every node's activation profile a build-time
  # dependency of the check — and deploy-rs runs `nix flake check` before every
  # deploy, so `just deploy luna` ended up building the whole fleet, eros's
  # aarch64 closure included, to validate a JSON document. The schema types
  # `path` as a plain string, so feeding it a placeholder keeps the structural
  # validation honest and costs nothing.
  #
  # deployChecks also ships `deploy-activate`, which is dropped: it realises
  # every node's activation profile by design, which is the same full-fleet
  # build. `just deploy` does that build against the hosts it's actually
  # deploying to, so the check buys nothing for its cost. Subtractive so
  # upstream's future checks still run by default.
  config.perSystem = { system, ... }: {
    checks = lib.optionalAttrs (deployLibs ? ${system})
      (builtins.removeAttrs
        (deployLibs.${system}.deployChecks schemaOnlyDeploy)
        [ "deploy-activate" ]);
  };
}
