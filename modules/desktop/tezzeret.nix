# Tezzeret: COSMIC's tiling as a window manager for river (github:cramt/tezzeret),
# as a login session. This is the system side; keys, colours and the shell are in
# modules/hm-features/tezzeret.nix (myHomeManager.tezzeret).
#
# River is only the compositor: it starts one command and leaves the rest
# (systemd's targets, the environment, who arranges the windows) to it, so the
# session script below does what niri-session does for niri.
{ inputs, ... }: {
  flake.nixosModules."desktop.tezzeret" = { config, lib, pkgs, ... }: let
    cfg = config.myNixOS.tezzeret;
    # river's main branch, from tezzeret's own flake: the 0.6 development
    # version is the first that tells panels about workspaces. Tezzeret's
    # flake.nix says when it goes.
    inherit (inputs.tezzeret.packages.${pkgs.stdenv.hostPlatform.system}) tezzeret river;

    # Runs inside river, once WAYLAND_DISPLAY (and XWayland's DISPLAY) exist.
    init = pkgs.writeShellScript "tezzeret-init" ''
      ${pkgs.dbus}/bin/dbus-update-activation-environment --systemd WAYLAND_DISPLAY DISPLAY
      # tezzeret-session.target is started by tezzeret's own `startup`
      # (modules/hm-features/tezzeret.nix), not here: river closes every layer
      # surface made before the window manager binds river_layer_shell_v1, so
      # a shell that beats tezzeret to it loses its bar for good.
      # River and every window outlive the window manager, so if it ever
      # crashes, a new one picks them up. Leaving the session kills this too.
      until ${lib.getExe tezzeret}; do sleep 1; done
    '';

    session = pkgs.writeShellScript "tezzeret-session" ''
      # Again as a login shell, for the user's own environment.
      if [ "''${1:-}" != -l ]; then
        exec ${pkgs.bash}/bin/bash -c "exec -l '$SHELL' -c '$0 -l'"
      fi
      # The keyboard layout river falls back on.
      export XKB_DEFAULT_LAYOUT=${lib.escapeShellArg config.services.xserver.xkb.layout}
      export XKB_DEFAULT_VARIANT=${lib.escapeShellArg config.services.xserver.xkb.variant}
      systemctl --user reset-failed
      systemctl --user import-environment
      ${pkgs.dbus}/bin/dbus-update-activation-environment --all

      ${lib.getExe river} -c ${init}

      systemctl --user start --job-mode=replace-irreversibly tezzeret-shutdown.target
      systemctl --user unset-environment WAYLAND_DISPLAY DISPLAY XDG_SESSION_TYPE XDG_CURRENT_DESKTOP
    '';

    entry = pkgs.writeTextFile {
      name = "tezzeret-session";
      destination = "/share/wayland-sessions/tezzeret.desktop";
      # DesktopNames is what portals and noctalia go by, and both know river.
      text = ''
        [Desktop Entry]
        Name=Tezzeret
        Comment=COSMIC's tiling on river
        Exec=${session}
        Type=Application
        DesktopNames=river
      '';
      derivationArgs.passthru.providedSessions = [ "tezzeret" ];
    };
  in {
    options.myNixOS.tezzeret.enable = lib.mkEnableOption "myNixOS.tezzeret";

    config = lib.mkIf cfg.enable {
      services.displayManager.sessionPackages = [ entry ];
      # The daily session, preselected in GDM wherever tezzeret is installed.
      services.displayManager.defaultSession = lib.mkDefault "tezzeret";
      environment.systemPackages = [ tezzeret river ];

      systemd.user.targets = {
        tezzeret-session = {
          description = "Tezzeret session";
          bindsTo = [ "graphical-session.target" ];
          before = [ "graphical-session.target" "xdg-desktop-autostart.target" ];
          wants = [ "graphical-session-pre.target" "xdg-desktop-autostart.target" ];
          after = [ "graphical-session-pre.target" ];
        };
        tezzeret-shutdown = {
          description = "Shut the Tezzeret session down";
          conflicts = [ "graphical-session.target" "graphical-session-pre.target" "tezzeret-session.target" ];
          after = [ "graphical-session.target" "graphical-session-pre.target" "tezzeret-session.target" ];
          unitConfig = {
            DefaultDependencies = false;
            StopWhenUnneeded = true;
          };
        };
      };

      # niri brings its own.
      systemd.user.services.tezzeret-polkit-agent = {
        description = "Polkit agent for the Tezzeret session";
        wantedBy = [ "tezzeret-session.target" ];
        # Not graphical-session.target: that waits for tezzeret-session.target,
        # which waits for what it wants, and systemd breaks the loop by
        # dropping this.
        after = [ "tezzeret-session.target" ];
        partOf = [ "tezzeret-session.target" ];
        serviceConfig = {
          ExecStart = "${pkgs.kdePackages.polkit-kde-agent-1}/libexec/polkit-kde-authentication-agent-1";
          Restart = "on-failure";
        };
      };

      security.polkit.enable = true;
      services.gnome.gnome-keyring.enable = true;
      programs.dconf.enable = lib.mkDefault true;
      programs.xwayland.enable = lib.mkDefault true;

      # Screen sharing. Which portal answers what is in the home-manager half,
      # whose list of portals is the one that counts there.
      xdg.portal.wlr = {
        enable = true;
        settings.screencast = {
          chooser_type = "simple";
          chooser_cmd = "${lib.getExe pkgs.slurp} -f 'Monitor: %o' -or";
        };
      };
      # xdpw exits if it can't reach PipeWire, and ours is the system-wide
      # one, which a user unit can't order itself after. switch-to-configuration
      # does the user units between stopping and starting system units, so a
      # deploy that bumps pipewire has the portal's start job land while the
      # socket is gone, fail, and roll the whole deploy back. So the switch
      # leaves it alone, and its own Restart= waits out the outage instead of
      # burning the default 5 starts in half a second.
      systemd.user.services.xdg-desktop-portal-wlr = {
        restartIfChanged = false;
        serviceConfig.RestartSec = "2s";
        unitConfig = {
          StartLimitIntervalSec = 60;
          StartLimitBurst = 15;
        };
      };
    };
  };
}
