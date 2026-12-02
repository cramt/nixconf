# T3 Code's Android app, as the fork builds it (cramt/t3code: car mode for
# Android Auto, managed servers), signed in to every fleet server with no
# pairing by hand.
#
# The fork reads the servers it should be signed in to from its Android managed
# configuration, key `servers` (FORK.md's "Managed servers" there), the way an
# MDM would set it: the system's restrictions file, written here as root like
# tailscale-app.nix does Tailscale's. They're platform-managed in the app:
# listed, unremovable, and dropped once undeclared. No secret reaches the
# phone. The app goes out through the Tailscale app's node, tag:t3-client,
# which every server trusts (myLib/t3code-fleet.nix's trustedClients), so each
# server mints the app its own session when asked.
#
# The APK is built from source on x86_64 (its Android SDK and NDK only run
# there), so it comes from that package set; the APK itself is arm64 and the
# phone downloads it from cachix. It's debug-signed under the official app's
# package name, so the official app had to be uninstalled first.
{ ... }:
{
  nixupModules.t3code = { config, lib, pkgs, inputs, ... }:
    let
      cfg = config.myNixup.t3code;
      fleet = import ../../myLib/t3code-fleet.nix;
      package = cfg.package.packageName;
      restrictions = "/data/system/users/0/res_${package}.xml";
      servers = lib.mapAttrsToList (host: _: { url = fleet.url host; label = host; }) fleet.servers;
      declared = pkgs.writeText "t3code-restrictions.xml" ''
        <?xml version='1.0' encoding='utf-8' standalone='yes' ?>
        <restrictions>
        <entry key="servers" type="s">${lib.escapeXML (builtins.toJSON servers)}</entry>
        </restrictions>
      '';
    in
    {
      options.myNixup.t3code = {
        enable = lib.mkEnableOption "T3 Code's Android app, signed in to the fleet's servers";
        package = lib.mkOption {
          type = lib.types.package;
          default = inputs.my-nixpkgs.packages.x86_64-linux.t3code-fork-android;
          defaultText = lib.literalExpression "inputs.my-nixpkgs.packages.x86_64-linux.t3code-fork-android";
        };
      };

      config = lib.mkIf cfg.enable {
        myNixup.apks.${package} = cfg.package;

        # Not RemainAfterExit: it runs on every switch, so a reinstall (which
        # drops the app's restrictions) is put right on the next one.
        systemd.services.t3code-managed-servers = {
          description = "Declare the fleet's T3 Code servers to the app";
          wantedBy = [ "multi-user.target" ];
          after = [ "install-apks.service" ];
          serviceConfig.Type = "oneshot";
          path = [ pkgs.diffutils ];
          script = ''
            pm path ${package} > /dev/null 2>&1 || { echo "${package} is not installed" >&2; exit 1; }
            cmp -s ${declared} ${restrictions} && exit 0
            cat ${declared} > ${restrictions}
            # Android's system user, by number: Nixup's /etc/passwd doesn't name it.
            chown 1000:1000 ${restrictions}
            chmod 600 ${restrictions}
            # Android's toybox: Nix's coreutils is built without SELinux.
            /system/bin/chcon u:object_r:system_data_file:s0 ${restrictions}
            # The app reads its managed configuration once per start.
            am force-stop ${package}
            echo "declared ${toString (lib.length servers)} servers"
          '';
        };
      };
    };
}
