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
# newer than what the phone has. Arcanix's own fetch reads these nix.settings
# (its profile's nixFetch), so a freshly rooted phone needs nothing by hand.
{ inputs, ... }:
let
  site = import ../../myLib/site.nix;
in
{
  arcanixModules.myNixpkgs = {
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
      # No negative narinfo cache: a deploy that runs before CI pushes a path
      # would otherwise hold that miss for Nix's default hour, and the redeploy
      # once CI is done fails the same way.
      narinfo-cache-negative-ttl = 0;
    };
  };
}
