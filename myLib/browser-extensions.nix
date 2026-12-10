# The browser extensions every one of Alex's browsers gets. Keyed by the
# AMO slug (rycee's firefox-addons attr); the value is the Chrome Web Store id
# Helium force-installs (modules/hm-features/helium.nix), or null where Helium
# has no use for one.
#
# Zen on Linux (modules/hm-features/zen.nix) installs `firefox addons`, and
# saturn's Windows Firefox (modules/flake/windows.nix) force-installs the same
# addon ids from AMO through enterprise policy.
let
  extensions = {
    # Built into Helium as a component, which it keeps on MV2.
    ublock-origin = null;
    sponsorblock = "mnjggcdmjocbbbhaepdhchncahnbgone";
    vimium = "dbepggeogbaibhgnhhndojpepiihcmeb";
    refined-github = "hlepfoohegkhhmjieoechaddaejaokhf";
    onepassword-password-manager = "aeblfdkhhhdcdjpifhhbdiojplfjncoa";
    bitwarden = "nngceckbapebfimnlniiiahkandclblb";
    # Helium has containers natively (Brave's).
    multi-account-containers = null;
  };
in {
  firefox = addons: map (name: addons.${name}) (builtins.attrNames extensions);
  chromeWebStore = builtins.filter (id: id != null) (builtins.attrValues extensions);
}
