# my-nixpkgs on a phone, as hosts have it: its overlay, and the caches its
# packages come from. Chiefly for APKs (revanced-magisk-module, microg-re,
# tailscale-android, t3code-fork-android), which go in android.packages:
#
#   android.packages = [
#     { id = "com.reddit.frontpage"; apk = pkgs.revanced-magisk-module.apps.reddit.apk; }
#   ];
#
# The phone fetches each APK from cramt.cachix.org like any other store path
# (my-nixpkgs' CI pushes them there), and Arcanix installs whichever one is
# newer than what the phone has.
{ inputs, ... }:
let
  site = import ../../myLib/site.nix;
in
{
  arcanixModules.myNixpkgs = { config, lib, ... }: {
    nixpkgs.overlays = [ inputs.my-nixpkgs.overlays.default ];
    nix.settings = {
      substituters = [
        "https://cramt.cachix.org"
        # luna's hestia (modules/services/hestia-cache.nix), over the
        # tailnet: CI builds phone-<name> on the ARM runner, so the
        # profile lands in the aarch64 root.
        "http://${site.hestia.host}.${site.tailnet_domain}:${toString site.hestia.ports.aarch64-linux}?trusted=true&priority=30"
      ];
      trusted-public-keys = [ "cramt.cachix.org-1:F7DlWw50o0gCn5TxMuep2PPku+7L9dxTIarTnPaNvls=" ];
    };

    # Arcanix (as Nixup 0.1.16 did) fetches a build's packages with NIX_CONF_DIR
    # pointed at its own nix.conf (module/common.sh nix_conf), so
    # nix.settings.substituters never reaches the fetch and nothing from cachix
    # comes down. Nix still reads the user config under that HOME, so this puts
    # them there for every later build. The very first build on a phone needs it
    # written by hand once.
    # Remove once Arcanix's fetch reads the config's substituters.
    # No negative narinfo cache: a deploy that runs before CI pushes a path
    # would otherwise hold that miss for Nix's default hour, and the redeploy
    # once CI is done fails the same way.
    systemd.services.arcanix-fetch-caches = {
      description = "nix.settings caches for Arcanix's own package fetch";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = let s = config.nix.settings; in ''
        mkdir -p /data/adb/arcanix/home/.config/nix
        cat > /data/adb/arcanix/home/.config/nix/nix.conf <<'EOF'
        extra-substituters = ${lib.concatStringsSep " " s.substituters}
        extra-trusted-public-keys = ${lib.concatStringsSep " " s.trusted-public-keys}
        narinfo-cache-negative-ttl = 0
        EOF
      '';
    };
  };
}
