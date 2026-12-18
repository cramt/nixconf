{ ... }: {
  hmModules.features.discord-phoenix = { config, lib, ... }: {
    options.myHomeManager.discord-phoenix.enable = lib.mkEnableOption "myHomeManager.discord-phoenix";
    config = lib.mkIf config.myHomeManager.discord-phoenix.enable {
      programs.nixcord = {
        enable = true;
        discord.phoenix = {
          enable = true;
          # Phoenix is still gated to Nitro early access; this applies
          # DiscordPhoenixPatcher's account-gate and build-expiry patches.
          # Drop once Phoenix is public for every account.
          patch.enable = true;
        };
      };
    };
  };
}
