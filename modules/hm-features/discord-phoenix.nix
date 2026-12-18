{ inputs, ... }: {
  hmModules.features.discord-phoenix = { config, lib, pkgs, ... }: let
    # stylix's own Discord theme parts (what its vencord/nixcord targets
    # write), reused here: its nixcord target only themes Electron mods, not
    # Sunbird. Sunbird reads the custom properties and drops component rules.
    common = "${inputs.stylix}/modules/discord/common";
    stylixTheme = pkgs.writeText "stylix.theme.css" (
      import "${common}/theme-header.nix"
      + import "${common}/font-theme.nix" config.stylix.fonts
      + import "${common}/color-theme.nix" config.lib.stylix.colors
    );
  in {
    options.myHomeManager.discord-phoenix.enable = lib.mkEnableOption "myHomeManager.discord-phoenix";
    config = lib.mkIf config.myHomeManager.discord-phoenix.enable {
      programs.nixcord = {
        enable = true;
        discord.phoenix = {
          enable = true;
          # Sunbird also gets past Phoenix's Nitro early-access gate, which is
          # why there's no patch.enable here (nixcord ignores it under a mod).
          clientMod = "sunbird";
          sunbird.themes.stylix = stylixTheme;
        };
        config.plugins.sunbird.desktop-themes = {
          enable = true;
          theme = "file:stylix.theme.css";
        };
      };
    };
  };
}
