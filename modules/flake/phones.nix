# Phones: rooted Android managed by Arcanix (inputs.arcanix). Not NixOS, so they
# can't live in hosts/ (every directory there becomes a nixosConfiguration);
# phones/ is discovered the same way instead. Each phones/<name>/configuration.nix
# is an Arcanix module, evaluated with every arcanixModules.* entry, the way mkSystem
# hands a host every nixosModules.* entry.
#
# Applied by `just deploy` like the hosts, over ssh on the tailnet. Before a
# phone is on the tailnet (freshly rooted), over adb instead:
# `nix run .#arcanix-rebuild -- switch --flake .#<name>`. Either way arcanix-rebuild
# evaluates here and pushes the profile; the phone fetches the store paths itself.
{ lib, inputs, config, ... }:
let
  phonesDir = ../../phones;
  site = import ../../myLib/site.nix;
  runners = import ../../myLib/ci-runners.nix;
  phoneNames = builtins.attrNames (
    lib.filterAttrs (_: type: type == "directory") (builtins.readDir phonesDir)
  );
in
{
  # Freeform flake outputs don't merge per key across files, so the
  # accumulator is typed, like hmModules (hm-modules.nix).
  options.arcanixModules = lib.mkOption {
    type = lib.types.attrsOf lib.types.deferredModule;
    default = { };
    description = "Arcanix modules every phone imports, by name.";
  };

  # arcanix-rebuild, arcanix-config and the arcanix menu, at the rev .tack pins
  # (following our nixpkgs), not whatever `nix run github:cramt/arcanix` locks.
  config.perSystem = { system, ... }: {
    apps = lib.filterAttrs (name: _: name != "default") (inputs.arcanix.apps.${system} or { });

    # Arcanix's toplevel is profile data, not a derivation, so nothing builds it
    # as a whole. Writing it to the store does: the store paths in the JSON are
    # its references, so its closure is exactly what the phone fetches, and
    # CI's build of `phone-<name>` puts all of it in the hestia cache.
    #
    # On the x86 runner, with aarch64 under qemu (ci.nix's `emulate`): the
    # closure mixes both, since androidenv's SDK (t3code-fork-android) only
    # builds on x86_64-linux and the ARM runner can't build it at all.
    packages = lib.mapAttrs' (name: phone:
      let pkgs = phone._module.args.pkgs;
      in lib.nameValuePair "phone-${name}"
        (lib.addMetaAttrs { ci.runner = runners.x86_64-linux; }
          (pkgs.writeText "arcanix-${name}-profile.json"
            (builtins.toJSON phone.config.system.build.toplevel))))
      (lib.filterAttrs (_: phone: phone._module.args.pkgs.stdenv.hostPlatform.system == system)
        config.flake.arcanixConfigurations);
  };

  # Over the tailnet: a phone is rarely on the LAN, and the router's DNS
  # doesn't know it by name anyway.
  config.deployTargets = lib.genAttrs phoneNames (name: {
    phone.address = "${name}.${site.tailnet_domain}";
  });

  config.flake = {
    arcanixModules = config.arcanixModules;

    arcanixConfigurations = lib.genAttrs phoneNames (name:
      inputs.arcanix.lib.arcanixSystem {
        modules = lib.attrValues config.arcanixModules ++ [
          (phonesDir + "/${name}/configuration.nix")
          # Like hosts: the folder name is the device and tailnet name.
          { networking.hostName = lib.mkDefault name; }
        ];
        specialArgs = { inherit inputs; };
      });
  };
}
