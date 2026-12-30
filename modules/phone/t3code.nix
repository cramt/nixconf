# T3 Code's Android app, as the fork builds it (cramt/t3code: car mode for
# Android Auto, managed servers), signed in to every fleet server with no
# pairing by hand.
#
# The fork reads the servers it should be signed in to from its Android managed
# configuration, key `servers` (FORK.md's "Managed servers" there), the way an
# MDM would set it: Arcanix's android.apps.<app>.managedConfig. They're
# platform-managed in the app: listed, unremovable, and dropped once
# undeclared. No secret reaches the phone. The app goes out through the
# Tailscale app's node, tag:t3-client, which every server trusts
# (myLib/t3code-fleet.nix's trustedClients), so each server mints the app its
# own session when asked.
#
# The APK is built from source on x86_64 (its Android SDK and NDK only run
# there), so it comes from that package set; the APK itself is arm64 and the
# phone downloads it from luna's hestia. It's debug-signed under the official app's
# package name, so the official app had to be uninstalled first.
{ ... }:
{
  arcanixModules.t3code = { config, lib, inputs, ... }:
    let
      cfg = config.myArcanix.t3code;
      fleet = import ../../myLib/t3code-fleet.nix;
      package = cfg.package.packageName;
      servers = lib.mapAttrsToList (host: _: { url = fleet.url host; label = host; }) fleet.servers;
    in
    {
      options.myArcanix.t3code = {
        enable = lib.mkEnableOption "T3 Code's Android app, signed in to the fleet's servers";
        package = lib.mkOption {
          type = lib.types.package;
          default = inputs.my-nixpkgs.packages.x86_64-linux.t3code-fork-android;
          defaultText = lib.literalExpression "inputs.my-nixpkgs.packages.x86_64-linux.t3code-fork-android";
        };
      };

      config = lib.mkIf cfg.enable {
        android.packages = [ { id = package; apk = cfg.package; } ];
        android.apps.${package}.managedConfig.servers = builtins.toJSON servers;
      };
    };
}
