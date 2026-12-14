{ inputs, ... }: {
  hmModules.features.rusty-teams = { config, lib, pkgs, ... }: {
    options.myHomeManager.rusty-teams.enable = lib.mkEnableOption "myHomeManager.rusty-teams";
    config = lib.mkIf config.myHomeManager.rusty-teams.enable {
      home.packages = [ inputs.rusty-teams.packages.${pkgs.stdenv.hostPlatform.system}.default ];
    };
  };
}
