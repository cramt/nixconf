# Alex's phone, managed by Nixup (modules/flake/phones.nix). The fleet bits
# (tailscale on the fleet tailnet, ssh) come from nixupModules; this file is only what's
# specific to the phone. Anything left unset stays as set by hand on the phone.
#
# OnePlus Nord CE5 (CPH2719, EU firmware), rooted with Magisk on init_boot.
# `nix run .#nixup-config -- create` writes a config from what it has now (apps, settings, debloat list); merge the parts
# worth keeping into here. Every option, with comments:
# https://github.com/by-architect/Nixup/blob/main/templates/default/configuration.nix
{ lib, pkgs, inputs, ... }:
let
  t3code = inputs.my-nixpkgs.packages.x86_64-linux.t3code-fork-android;
  # Magisk modules for passing Play Integrity (Google Wallet, MobilePay/Vipps,
  # bank apps) on a rooted phone. Plain release zips, pinned by hash and fetched
  # like any store path (CI prebuilds the phone-phobos closure into hestia).
  #
  # The bootloader is unlocked (ro.boot.verifiedbootstate=orange), so the ceiling
  # is MEETS_DEVICE_INTEGRITY — enough for MobilePay. STRONG won't pass without a
  # locked bootloader + a keybox (TrickyStore), which isn't set up here.
  #
  # Google bans Play Integrity Fix's spoofed fingerprint from time to time; when
  # the verdict starts failing again, bump this to the newest release.
  playIntegrityFix = pkgs.fetchurl {
    url = "https://github.com/osm0sis/PlayIntegrityFork/releases/download/v19/PlayIntegrityFork-v19.zip";
    hash = "sha256-g7TV8ydDgFxbWmk2HXO4q5wJUyXiTyBxGvoavqg3tY8=";
  };
  # Hides root from the apps on the DenyList; leave "Enforce DenyList" off.
  shamiko = pkgs.fetchurl {
    url = "https://github.com/LSPosed/LSPosed.github.io/releases/download/shamiko-414/Shamiko-v1.2.5-414-release.zip";
    hash = "sha256-MI0xsvUqgOSetY9GvEx2SmWIp55LjRAbRIYIMgI/iLQ=";
  };
  # Standalone Zygisk implementation (LSPosed devs) that hides its own injection
  # better than Magisk's built-in Zygisk — needed against Promon-shielded apps
  # (MobilePay/Vipps) that crash on detecting the injection. It REPLACES Magisk's
  # Zygisk, so `myNixup.magisk.zygisk = false` disables the built-in one.
  zygiskNext = pkgs.fetchurl {
    url = "https://github.com/Dr-TSNG/ZygiskNext/releases/download/v1.5.3/Zygisk-Next-1.5.3-880-22a1bf5-release.zip";
    hash = "sha256-GGoKJsn8uJWvGVS0LegxQzwj1y0b0HWLmGBpFUNZ22c=";
  };
in
{
  # OnePlus's system-app preloads, removed for the user with their data kept:
  # drop one from the list and the next build reinstalls it as it was. Only apps
  # nothing else leans on; com.oplus.* services and the Google apps worth using
  # (Maps, Gmail, Photos, Calendar, Messages, Drive, Auto, Wallet) stay. The
  # preloads OnePlus drops onto the user partition at first boot (Amazon,
  # Booking, Facebook, LinkedIn, Netflix, Fitbit, OnePlus Store/Forums/Notes/
  # Recorder/Clone Phone/widgets, ...) and setup's Play pushes (TikTok, Block
  # Blast) aren't system apps, so debloat refuses them: uninstalled by hand.
  android.apps = lib.genAttrs [
    "com.facebook.appmanager"
    "com.facebook.services"
    "com.facebook.system"
    # Link to Windows
    "com.microsoft.appmanager"
    "com.microsoft.deviceintegrationservice"
    "com.microsoftsdk.crossdeviceservicebroker"
    "com.oneplus.membership"
    "com.heytap.browser"
    "com.nearme.instant.platform"
    "com.oplus.games"
    "com.coloros.childrenspace"
    "com.google.android.apps.tachyon"
    # Stock YouTube: Morphe's replaces it
    "com.google.android.youtube"
  ] (_: { debloat = true; });

  time.timeZone = "Europe/Copenhagen";

  android.settings.display.darkMode = true;

  android.settings.sound = {
    touchSounds = false;
    dialpadTones = false;
    screenLockSound = false;
    chargingSound = false;
    keyboardVibration = false;
  };

  # OxygenOS's own key for the back gesture's buzz; touchVibration would kill every haptic.
  android.settings.raw.secure.gesture_side_back_vibrate_enable = 0;

  # nixup-rebuild applies over adb until ssh is up, so a rebuild must never turn it off.
  android.settings.developer = {
    enable = true;
    usbDebugging = true;
  };

  # Apps by repo, as package-name strings. Not pkgs.fdroid.<name>: those come
  # from the index the phone downloads, so they'd only evaluate under
  # nixup-rebuild. A typo here fails on the phone's build instead, before it
  # changes anything. Play Store apps need android.playstore.tokenFile
  # (nix run .#nixup-play-login).
  # android.packages.fdroid = [ "org.fdroid.fdroid" ];
  # android.packages.playstore = [ ];

  # Straight from GitHub releases, newest one each build. T3 Code isn't here:
  # the fork's build below installs under its package name instead.
  android.packages.obtainium = [ ];

  # YouTube and Reddit with Morphe's patches, from j-hc's CI by way of my-nixpkgs
  # (hash-pinned there and bumped by its updater). The non-root APKs: Nixup can't
  # install a Magisk module, and Reddit only ships as an APK.
  # The T3 Code app reaches the servers through the Tailscale app's node, so
  # that's the node the servers have to know as Alex (myLib/t3code-fleet.nix).
  # Only that tag: the fleet's OAuth client mints either tag alone but refuses
  # the pair ("requested tags [tag:fleet] are invalid or not permitted"), and
  # tag:fleet buys nothing here, since the ACL grants every node everything.
  myNixup.tailscaleApp.tags = [ "tag:t3-client" ];

  myNixup.apks = with pkgs.revanced-magisk-module.apps; {
    # Beside stock YouTube under its own name, signing in through microG.
    "app.morphe.android.youtube" = youtube.apk;
    # Reddit's own package name, so stock Reddit must be uninstalled first:
    # Android won't replace it with a differently signed APK.
    # Patched Reddit can't log in with a password or Google ("Something went
    # wrong"; https://github.com/MorpheApp/morphe-patches/issues/1369, drop this
    # note once it's closed). Request the email login link, don't tap it, and open
    # it in the app over root ssh:
    #   am start --user 0 -a android.intent.action.VIEW -p com.reddit.frontpage -d '<link>'
    "com.reddit.frontpage" = reddit.apk;
    ${pkgs.microg-re.packageName} = pkgs.microg-re;
    # T3 Code as the fork builds it (cramt/t3code, with car mode for Android
    # Auto), under the official app's package name. Debug-signed, so the
    # official app had to be uninstalled first. Built from source: its Android
    # SDK and NDK only run on x86_64, so it comes from the x86_64 package set;
    # the APK itself is arm64, and the phone downloads it from cachix.
    ${t3code.packageName} = t3code;
  };

  # Gboard buzzes on every key whatever the system's keyboardVibration says, and
  # Nixup has no option for an app's own preferences. Gboard keeps them in
  # device-protected storage; a file it hasn't written yet (fresh install, never
  # opened) is left alone, as there's nothing to fix until it exists.
  systemd.services.gboard-no-vibrate = {
    description = "Gboard: no haptic feedback on keypress";
    wantedBy = [ "multi-user.target" ];
    serviceConfig.Type = "oneshot";
    script = ''
      f=/data/user_de/0/com.google.android.inputmethod.latin/shared_prefs/com.google.android.inputmethod.latin_preferences.xml
      [ -f "$f" ] || { echo "Gboard has no preferences yet"; exit 0; }
      grep -q '<boolean name="enable_vibrate_on_keypress" value="false" />' "$f" && exit 0
      # Its running copy would write the old value back over the edit.
      am force-stop com.google.android.inputmethod.latin
      if grep -q 'name="enable_vibrate_on_keypress"' "$f"; then
        sed 's|<boolean name="enable_vibrate_on_keypress" value="true" />|<boolean name="enable_vibrate_on_keypress" value="false" />|' "$f" > "$f.new"
      else
        sed 's|</map>|    <boolean name="enable_vibrate_on_keypress" value="false" />\n</map>|' "$f" > "$f.new"
      fi
      # cat over the original keeps its owner and SELinux label.
      cat "$f.new" > "$f" && rm "$f.new"
      echo "keypress vibration off"
    '';
  };

  # Pass Play Integrity so MobilePay (and Google Wallet) run with root present.
  # Zygisk + Shamiko + Play Integrity Fix, and the DenyList naming the apps to
  # hide root from. See modules/phone/magisk.nix. After a build that changes any
  # of this, reboot the phone; then confirm DEVICE_INTEGRITY in a checker and, if
  # MobilePay had already failed once, clear its data.
  myNixup.magisk = {
    # Off: Zygisk Next (below) provides Zygisk instead, and the two can't both run.
    zygisk = false;
    # On: makes magiskd unmount Magisk's + Nixup's mounts from denylisted apps'
    # namespaces at spawn, so MobilePay's Promon shield can't see them and crash.
    # Shamiko's own unmount didn't fire under Zygisk Next here; see magisk.nix.
    enforceDenylist = true;
    denylist = [
      "dk.danskebank.mobilepay"
      "dk.mitid.app.android"
      "com.google.android.gms"
      "com.android.vending"
    ];
    modules = {
      inherit shamiko;
      zygisknext = zygiskNext;
      playintegrityfix = playIntegrityFix;
    };
  };

  environment.systemPackages = with pkgs; [
    git
    htop
  ];
}
