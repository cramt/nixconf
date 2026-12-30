# Niri scrollable-tiling Wayland compositor (system side).
#
# inputs.niri-flake.nixosModules.niri carries the heavy lifting when
# programs.niri.enable is set: it registers the session with the display
# manager (services.displayManager.sessionPackages), wires xdg-desktop-portal
# (gnome for screencast + niri's own config), enables polkit + a polkit-kde
# agent user service, gnome-keyring, the swaylock PAM service, and adds the
# niri.cachix substituter (niri-flake.cache.enable, default true).
#
# The companion user shell (noctalia) and the actual niri config/keybinds live
# in the Home Manager feature (modules/hm-features/niri.nix → myHomeManager.niri).
{ inputs, ... }: {
  flake.nixosModules."desktop.niri" = { config, lib, pkgs, ... }: let
    cfg = config.myNixOS.niri;
  in {
    imports = [ inputs.niri-flake.nixosModules.niri ];

    options.myNixOS.niri.enable = lib.mkEnableOption "myNixOS.niri";

    config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      programs.niri = {
        enable = true;
        # nixpkgs' niri (26.04), not niri-flake's niri-stable: that one is still
        # v25.08, whose pipewire-rs (libspa-sys 0.8.0) now generates bindings that
        # fail their own layout asserts (CI run 52640538998), and niri-flake hasn't
        # had a commit since 2026-08-04. nixpkgs' is on cache.nixos.org. Back to niri-stable only if niri-flake
        # moves it past 25.08. Integrated XWayland still pairs with
        # xwayland-satellite-stable (hm-features/niri.nix).
        package = pkgs.niri;
      };

      # Route the Settings portal interface to the gtk backend. niri-flake's
      # default niri-portals.conf prefers the gnome backend (default=gnome;gtk),
      # whose org.freedesktop.impl.portal.Settings.Read takes ~1s per call;
      # GTK apps read portal settings several times during startup, so this
      # added ~5s to every GTK launch (e.g. ghostty on Super+T). The gtk
      # backend answers the same reads in ~10ms with identical values.
      # Setting xdg.portal.config.niri writes /etc/xdg-desktop-portal/
      # niri-portals.conf, which fully replaces the package file (portal
      # configs are not merged across dirs), so the other backend routes from
      # niri-flake's config are replicated here. gnome stays the default for
      # everything else (screencast still needs it).
      xdg.portal.config.niri = {
        default = [ "gnome" "gtk" ];
        "org.freedesktop.impl.portal.Access" = "gtk";
        "org.freedesktop.impl.portal.Notification" = "gtk";
        "org.freedesktop.impl.portal.Secret" = "gnome-keyring";
        "org.freedesktop.impl.portal.Settings" = "gtk";
      };
    })

    # The import above is unconditional — `imports` can't depend on config — and
    # myLib/mkSystem feeds every nixosModule to every host, so niri-flake's
    # homeModules.config lands in home-manager.sharedModules even on hosts that
    # never asked for niri. That module writes ~/.config/niri/config.kdl, which
    # references the compositor binary, so a headless box ends up building niri
    # and its ~300 Rust crates for a file nothing will ever read. null means
    # "don't manage the file"; mkDefault so a host can still opt back in.
    (lib.mkIf (!cfg.enable) {
      home-manager.sharedModules = [
        { programs.niri.config = lib.mkDefault null; }
      ];
    })
    ];
  };
}
