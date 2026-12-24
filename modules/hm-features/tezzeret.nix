# Tezzeret (COSMIC's tiling on river), the user side: its config, with the same
# gaps, focus rules, mouse and shortcuts as modules/hm-features/cosmic.nix, plus
# what COSMIC does itself and river doesn't (output modes, wallpaper, volume
# keys, screenshots). The session is modules/desktop/tezzeret.nix.
{ inputs, ... }: {
  hmModules.features.tezzeret = { config, lib, pkgs, ... }: let
    cfg = config.myHomeManager;
    colors = config.lib.stylix.colors.withHashtag;
    inherit (inputs.tezzeret.packages.${pkgs.stdenv.hostPlatform.system}) tezzeret;

    msg = command: "spawn ${cfg.noctalia.cli} msg ${command}";
    pointer = cfg.cosmic.input.input_default.acceleration;
    keyboard = cfg.cosmic.input.xkb_config;

    settings = {
      gaps = { outer = 0; inner = 1; };
      focus_follows_pointer = true;
      pointer_follows_focus = true;
      theme = {
        accent = colors.base0D;
        background = colors.base00;
        foreground = colors.base05;
        font = config.stylix.fonts.sansSerif.name;
        active_hint = 1;
      };
      input = {
        acceleration = {
          profile = lib.toLower pointer.profile;
          inherit (pointer) speed;
        };
        repeat = {
          rate = keyboard.repeat_rate;
          delay = keyboard.repeat_delay;
        };
      };
      # On top of COSMIC's defaults, which tezzeret has built in.
      bindings = {
        "Super+y" = "";
        "Super+t" = "spawn ${lib.getExe pkgs.ghostty}";

        "Super+d" = msg "panel-toggle launcher";
        "Super+v" = msg "panel-toggle clipboard";
        "Super+period" = msg "panel-toggle launcher emoji";
        "Super+c" = msg "panel-toggle control-center";
        "Super+b" = msg "bar-toggle";
        "Super+Shift+b" = "spawn ${cfg.noctalia.barModeToggle}";
        "Super+Escape" = msg "session lock";
        "Super+F1" = msg "session lock";

        "Print" = msg "screenshot-region";
        "Super+Shift+space" = msg "media toggle";
        "XF86AudioPlay" = msg "media toggle";
        "XF86AudioNext" = msg "media next";
        "XF86AudioPrev" = msg "media previous";
        "XF86AudioRaiseVolume" = msg "volume-up";
        "XF86AudioLowerVolume" = msg "volume-down";
        "XF86AudioMute" = msg "volume-mute";
        "XF86AudioMicMute" = msg "mic-mute";
        "XF86MonBrightnessUp" = msg "brightness-up";
        "XF86MonBrightnessDown" = msg "brightness-down";
      } // lib.optionalAttrs cfg.monitor-kvm.enable {
        "Super+Shift+apostrophe" = "spawn ${cfg.monitor-kvm.toggle}";
      };
    };

    # A typo fails the build instead of the login.
    checked = pkgs.runCommand "tezzeret-config.toml" {
      raw = (pkgs.formats.toml { }).generate "tezzeret-config-raw.toml" settings;
    } ''
      ${lib.getExe tezzeret} --config $raw --check
      cp $raw $out
    '';
  in {
    options.myHomeManager.tezzeret.enable = lib.mkEnableOption "myHomeManager.tezzeret";

    config = lib.mkIf cfg.tezzeret.enable {
      myHomeManager.noctalia.enable = true;
      xdg.configFile."tezzeret/config.toml".source = checked;

      # home-manager points xdg-desktop-portal at this list instead of the
      # system's, so a portal missing here doesn't exist.
      xdg.portal = {
        enable = true;
        extraPortals = [ pkgs.xdg-desktop-portal-wlr pkgs.xdg-desktop-portal-gtk pkgs.gnome-keyring ];
        config.river = {
          default = [ "gtk" ];
          "org.freedesktop.impl.portal.ScreenCast" = [ "wlr" ];
          "org.freedesktop.impl.portal.Screenshot" = [ "wlr" ];
          "org.freedesktop.impl.portal.Secret" = [ "gnome-keyring" ];
        };
      };

      # River uses whatever mode the monitor prefers. kanshi sets ours, and
      # again when the monitor comes back from the KVM.
      services.kanshi = lib.mkIf (cfg.monitors != [ ]) {
        enable = true;
        systemdTarget = "tezzeret-session.target";
        settings = [
          {
            profile = {
              name = "monitors";
              outputs = map (m: {
                criteria = m.port;
                status = "enable";
                mode = "${toString m.res.width}x${toString m.res.height}"
                  + lib.optionalString (m.refresh_rate != null) "@${toString m.refresh_rate}Hz";
                position = "${toString m.pos.x},${toString m.pos.y}";
                transform = if m.transform == 0 then "normal" else toString m.transform;
              }) cfg.monitors;
            };
          }
        ];
      };

      systemd.user.services.tezzeret-wallpaper = {
        Unit = {
          Description = "Wallpaper for the Tezzeret session";
          PartOf = [ "tezzeret-session.target" ];
          After = [ "tezzeret-session.target" ];
        };
        Service = {
          ExecStart = "${lib.getExe pkgs.swaybg} -i ${config.stylix.image} -m fill";
          Restart = "on-failure";
        };
        Install.WantedBy = [ "tezzeret-session.target" ];
      };
    };
  };
}
