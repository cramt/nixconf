# my-nixpkgs on a phone, as hosts have it: its overlay, and the caches its
# packages come from. Chiefly for APKs (revanced-magisk-module, microg-re,
# tailscale-android, t3code-fork-android), which go in android.packages:
#
#   android.packages = [
#     { id = "com.reddit.frontpage"; apk = pkgs.revanced-magisk-module.apps.reddit.apk; }
#   ];
#
# The phone fetches each APK from luna's hestia like any other store path
# (CI builds phone-<name>, APKs included), and Arcanix installs whichever one
# is newer than what the phone has. Arcanix's own fetch reads these nix.settings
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
        # luna's hestia (modules/services/hestia-cache.nix), over the
        # tailnet: CI builds phone-<name> on the ARM runner, so the
        # profile lands in the aarch64 root.
        "http://${site.hestia.host}.${site.tailnet_domain}:${toString site.hestia.ports.aarch64-linux}?trusted=true&priority=30"
        # ...but APKs are built on x86_64 (my-nixpkgs' CI, any system's
        # output is the same file), so those only sit in the x86_64 root, and
        # the ARM leg doesn't push them again. Without it the 2026-12-30
        # deploy failed on t3code-fork-android: "don't know how to build".
        "http://${site.hestia.host}.${site.tailnet_domain}:${toString site.hestia.ports.x86_64-linux}?trusted=true&priority=31"
        # ...and luna's own store (catch-up's harmonia), for an APK newer
        # than CI has pushed: `just deploy` builds it on the deploying
        # machine and copies it there first, since the phone can't build an
        # x86_64 derivation ("platform mismatch", 2027-01-02).
        "https://${site.catch_up.host}.${site.tailnet_domain}:${toString site.catch_up.port}?trusted=true&priority=32"
      ];
      # No negative narinfo cache: a deploy that runs before CI pushes a path
      # would otherwise hold that miss for Nix's default hour, and the redeploy
      # once CI is done fails the same way.
      narinfo-cache-negative-ttl = 0;
    };
  };
}
