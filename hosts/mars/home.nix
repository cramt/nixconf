{
  config,
  pkgs,
  ...
}: {
  home.username = "cramt";
  home.homeDirectory = "/home/cramt";

  myHomeManager = {
    hyprland.enable = false;
    niri.enable = true;
    tezzeret.enable = true;
    bundles.general.enable = true;
    bundles.graphical.enable = true;
    # The Philips 49M2C8900 is shared between mars and saturn.
    monitor-kvm.enable = true;
    bundles.development.enable = true;
    delta.enable = true;
    bundles.work.enable = true;
    bundles.gaming.enable = true;
    # Work mailbox skill; mars is the host that renders the m365Account secret.
    claude-code.outlook.enable = true;

    helium.enable = true;
    rusty-teams.enable = true;
    hyperbox.enable = true;
    helix.enable = true;
    nit.enable = true;
    blueman.enable = true;
    firefox.profiles = {
      cramt = {
        extensions = with pkgs.nur.repos.rycee.firefox-addons; [
          dashlane
          ublock-origin
          sponsorblock
          vimium
          refined-github
        ];

        search.force = true;

        isDefault = false;

        id = 0;

        settings = {
          "browser.disableResetPrompt" = true;
          "browser.download.panel.shown" = true;
          "browser.newtabpage.activity-stream.showSponsoredTopSites" = false;
          "browser.shell.checkDefaultBrowser" = false;
          "browser.shell.defaultBrowserCheckCount" = 1;
          "browser.uiCustomization.state" = ''{"placements":{"widget-overflow-fixed-list":[],"nav-bar":["back-button","forward-button","stop-reload-button","home-button","urlbar-container","downloads-button","library-button","ublock0_raymondhill_net-browser-action","_testpilot-containers-browser-action"],"toolbar-menubar":["menubar-items"],"TabsToolbar":["tabbrowser-tabs","new-tab-button","alltabs-button"],"PersonalToolbar":["import-button","personal-bookmarks"]},"seen":["save-to-pocket-button","developer-button","ublock0_raymondhill_net-browser-action","_testpilot-containers-browser-action"],"dirtyAreaCache":["nav-bar","PersonalToolbar","toolbar-menubar","TabsToolbar","widget-overflow-fixed-list"],"currentVersion":18,"newElementCount":4}'';
          "dom.security.https_only_mode" = true;
          "identity.fxaccounts.enabled" = false;
          "privacy.trackingprotection.enabled" = true;
          "signon.rememberSignons" = false;
        };
      };
      work = {
        extensions = with pkgs.nur.repos.rycee.firefox-addons; [
          dashlane
          ublock-origin
          sponsorblock
          vimium
          refined-github
        ];

        search.force = true;

        isDefault = true;

        id = 1;

        settings = {
          "browser.disableResetPrompt" = true;
          "browser.download.panel.shown" = true;
          "browser.newtabpage.activity-stream.showSponsoredTopSites" = false;
          "browser.shell.checkDefaultBrowser" = false;
          "browser.shell.defaultBrowserCheckCount" = 1;
          "browser.uiCustomization.state" = ''{"placements":{"widget-overflow-fixed-list":[],"nav-bar":["back-button","forward-button","stop-reload-button","home-button","urlbar-container","downloads-button","library-button","ublock0_raymondhill_net-browser-action","_testpilot-containers-browser-action"],"toolbar-menubar":["menubar-items"],"TabsToolbar":["tabbrowser-tabs","new-tab-button","alltabs-button"],"PersonalToolbar":["import-button","personal-bookmarks"]},"seen":["save-to-pocket-button","developer-button","ublock0_raymondhill_net-browser-action","_testpilot-containers-browser-action"],"dirtyAreaCache":["nav-bar","PersonalToolbar","toolbar-menubar","TabsToolbar","widget-overflow-fixed-list"],"currentVersion":18,"newElementCount":4}'';
          "dom.security.https_only_mode" = true;
          "identity.fxaccounts.enabled" = false;
          "privacy.trackingprotection.enabled" = true;
          "signon.rememberSignons" = false;
        };
      };
    };
    monitors = [
      {
        port = "eDP-1";
        name = "BOE 0x094C";
        pos = {
          x = 0;
          y = 0;
        };
        res = {
          width = 1920;
          height = 1200;
        };
        transform = 0;
        workspace = 1;
      }
      {
        name = "Philips Consumer Electronics Company 49M2C8900 AU42447000108";
        port = "DP-3";
        pos = {
          x = 1920;
          y = 0;
        };
        res = {
          width = 5120;
          height = 1440;
        };
        workspace = 2;
        transform = 0;
      }
      {
        name = "Samsung Electric Company S34J55x H4LT901725";
        port = "HDMI-A-1";
        pos = {
          x = -3440;
          y = -900;
        };
        res = {
          width = 3440;
          height = 1440;
        };
        transform = 0;
        workspace = 2;
      }
      {
        name = "Samsung Electric Company LS27A80 HNMT900266";
        port = "DP-6";
        pos = {
          x = -4880;
          y = -1500;
        };
        res = {
          width = 2560;
          height = 1440;
        };
        transform = 90;
        workspace = 3;
      }
    ];

    waybar.monitors = ["eDP-1"];
  };

  home.packages = [
    (import ../../scripts/keep_awake.nix {inherit pkgs;})
  ];

  home.stateVersion = "26.05";
}
