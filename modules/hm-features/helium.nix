{ inputs, ... }: let
  extensions = import ../../myLib/browser-extensions.nix;
in {
  hmModules.features.helium = { config, lib, pkgs, ... }: let
    helium = inputs.helium-browser.packages.${pkgs.stdenv.hostPlatform.system}.default;

    # Vertical tabs (the Zen-style sidebar) are a profile pref with no enterprise policy
    # behind them, so the launcher writes it in before Helium starts. Helium swapped
    # Chromium's vertical_tabs.enabled for its own layout enum, helium.browser.layout
    # (HeliumLayoutType in chrome/browser/ui/helium/helium_layout_state_controller.h:
    # 0 classic, 1 compact, 2 vertical, 3 dynamic). On top of that, Helium's zen mode
    # so nothing takes vertical space: the sidebar stays pinned, and the toolbar is
    # hidden until the pointer reaches the top edge (or the omnibox takes focus), then
    # slides in over the page instead of pushing it down. Helium's own frame
    # (custom_chrome_frame) because zen mode fades its min/max/close out with the
    # toolbar; the system title bar would bring back a header bar on COSMIC.
    # Only on a cold start: a running Helium holds its prefs in memory and writes them
    # all back on exit, over anything written in the meantime. Collapsed state and width
    # stay the browser's.
    launcher = pkgs.writeShellApplication {
      name = "helium";
      runtimeInputs = [ pkgs.jq pkgs.coreutils ];
      text = ''
        dir="''${XDG_CONFIG_HOME:-$HOME/.config}/net.imput.helium"
        prefs="$dir/Default/Preferences"
        # SingletonLock points at "<host>-<pid>" while a Helium is up, and is left
        # dangling by a crash, so the pid decides.
        lock_pid=$(readlink "$dir/SingletonLock" 2>/dev/null || true)
        if [ -z "$lock_pid" ] || ! kill -0 "''${lock_pid##*-}" 2>/dev/null; then
          mkdir -p "$dir/Default"
          [ -s "$prefs" ] || echo '{}' > "$prefs"
          tmp=$(mktemp "$prefs.XXXXXX")
          jq -c '.helium.browser += {
              layout: 2,
              zen_mode: true,
              zen_mode_sidebar_pinned: true,
              zen_mode_top_chrome_pinned: false
            } | .browser.custom_chrome_frame = true' "$prefs" > "$tmp" && mv "$tmp" "$prefs"
        fi
        exec ${helium}/bin/helium "$@"
      '';
    };
  in {
    options.myHomeManager.helium.enable = lib.mkEnableOption "myHomeManager.helium";
    config = lib.mkIf config.myHomeManager.helium.enable {
      # The desktop entry runs `helium` off PATH, so shadowing the binary covers it.
      home.packages = [
        (pkgs.symlinkJoin {
          name = "helium-${helium.version}";
          paths = [ helium ];
          postBuild = ''
            rm $out/bin/helium
            ln -s ${lib.getExe launcher} $out/bin/helium
          '';
        })
      ];
    };
  };

  # Extensions are enterprise policy, which only lives under /etc: Helium reads the
  # stock /etc/chromium/policies (it's already where stylix's BrowserThemeColor
  # reaches it). That path is shared, so the dev bundle's chromium gets them too.
  flake.nixosModules."desktop.helium" = { config, lib, ... }: let
    heliumUser = lib.any
      (u: lib.attrByPath [ "myHomeManager" "helium" "enable" ] false u)
      (lib.attrValues config.home-manager.users);
  in {
    config = lib.mkIf heliumUser {
      programs.chromium = {
        enable = true;
        # Bare ids default to the Web Store's update URL, which Helium routes
        # through its own services proxy instead of Google.
        extensions = extensions.chromeWebStore;
      };
    };
  };
}
