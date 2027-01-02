# Tezzeret (COSMIC's tiling on river), the user side: its config (gaps, focus
# rules, mouse and shortcuts), plus what river leaves to someone else (output
# modes, wallpaper, volume keys, screenshots). The session, GDM's default, is
# modules/desktop/tezzeret.nix.
#
# The shell is tezzeret's own (shell/ in its repo, drawn with Amane), laid out
# like our noctalia (modules/hm-features/noctalia.nix), which niri keeps. It
# owns notifications here too.
{ inputs, ... }: {
  hmModules.features.tezzeret = { config, lib, pkgs, ... }: let
    cfg = config.myHomeManager;
    colors = config.lib.stylix.colors.withHashtag;
    inherit (inputs.tezzeret.packages.${pkgs.stdenv.hostPlatform.system}) tezzeret tezzeret-shell;

    msg = command: "spawn ${lib.getExe tezzeret-shell} msg ${command}";
    pointer = cfg.input.input_default.acceleration;
    keyboard = cfg.input.xkb_config;

    settings = {
      # Runs once tezzeret has bound river's globals. Before that river closes
      # the shell's and wallpaper's layer surfaces ("window manager did not
      # bind river_layer_shell_v1"), so the session's units wait for this.
      startup = [ "systemctl --user start --no-block tezzeret-session.target" ];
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

        # A tap of Super on its own, as on COSMIC.
        "Super" = msg "toggle launcher";
        "Super+d" = msg "toggle launcher";
        "Super+v" = msg "toggle clipboard";
        "Super+period" = msg "toggle emoji";
        "Super+c" = msg "toggle control";
        "Super+b" = msg "bar toggle";
        "Super+Shift+b" = msg "bar auto-hide";
        "Super+Escape" = msg "lock";
        "Super+F1" = msg "lock";

        "Print" = msg "screenshot";
        "Super+Shift+space" = msg "media toggle";
        "XF86AudioPlay" = msg "media toggle";
        "XF86AudioNext" = msg "media next";
        "XF86AudioPrev" = msg "media previous";
        "XF86AudioRaiseVolume" = msg "volume up";
        "XF86AudioLowerVolume" = msg "volume down";
        "XF86AudioMute" = msg "volume mute";
        "XF86AudioMicMute" = msg "microphone mute";
        "XF86MonBrightnessUp" = msg "brightness up";
        "XF86MonBrightnessDown" = msg "brightness down";
      } // lib.optionalAttrs cfg.monitor-kvm.enable {
        "Super+Shift+apostrophe" = "spawn ${cfg.monitor-kvm.toggle}";
      };
    };

    shell = {
      wallpaper = "${config.stylix.image}";
      # The same roles stylix gives these colours in noctalia.
      theme = {
        surface = colors.base00;
        raised = colors.base01;
        outline = colors.base02;
        text = colors.base05;
        muted = colors.base04;
        accent = colors.base0D;
        on_accent = colors.base00;
        font = config.stylix.fonts.sansSerif.name;
        icon_font = config.stylix.fonts.monospace.name;
        emoji_font = config.stylix.fonts.emoji.name;
        opacity = config.stylix.opacity.popups;
      };
      commands = {
        # Its session script cleans up once river is gone.
        logout = "${pkgs.procps}/bin/pkill -x -u $USER river";
        terminal = "${lib.getExe pkgs.ghostty} -e";
      };
    };

    # A typo fails the build instead of the login.
    checked = pkgs.runCommand "tezzeret-config.toml" {
      raw = (pkgs.formats.toml { }).generate "tezzeret-config-raw.toml" settings;
    } ''
      ${lib.getExe tezzeret} --config $raw --check
      cp $raw $out
    '';
    checkedShell = pkgs.runCommand "tezzeret-shell.toml" {
      raw = (pkgs.formats.toml { }).generate "tezzeret-shell-raw.toml" shell;
    } ''
      ${lib.getExe tezzeret-shell} --config $raw --check
      cp $raw $out
    '';
  in {
    options.myHomeManager.tezzeret.enable = lib.mkEnableOption "myHomeManager.tezzeret";

    config = lib.mkIf cfg.tezzeret.enable {
      home.packages = [ tezzeret-shell ];
      xdg.configFile."tezzeret/config.toml".source = checked;
      xdg.configFile."tezzeret/shell.toml".source = checkedShell;

      systemd.user.services.tezzeret-shell = {
        Unit = {
          Description = "Shell for the Tezzeret session";
          PartOf = [ "tezzeret-session.target" ];
          After = [ "tezzeret-session.target" ];
          # Apps only show a tray icon if something takes it when they start.
          Before = [ "xdg-desktop-autostart.target" ];
          X-Restart-Triggers = [ "${checkedShell}" ];
          # A GPU that's still gone fails the next starts too, and the default
          # five in 10s would leave the session with no shell until a relogin.
          StartLimitIntervalSec = 0;
        };
        Service = {
          ExecStart = lib.getExe tezzeret-shell;
          # Always: Amane leaves on a lost GPU, which it can't recover from.
          Restart = "always";
          # Quick the first time, then backing off; capped low because the
          # step count only resets on a manual start, so it creeps up over a
          # long session.
          RestartSec = 1;
          RestartSteps = 5;
          RestartMaxDelaySec = "10s";
          # Apps started from the launcher outlive it.
          KillMode = "process";
        };
        Install.WantedBy = [ "tezzeret-session.target" ];
      };
      # It's started for any graphical session, and two bars are one too many.
      systemd.user.services.noctalia = lib.mkIf cfg.noctalia.enable {
        Unit.ConditionEnvironment = "!XDG_CURRENT_DESKTOP=river";
      };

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
                inherit (m) scale;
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
