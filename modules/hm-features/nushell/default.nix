{ ... }: {
  hmModules.features.nushell = { config, lib, pkgs, ... }: {
    options.myHomeManager.nushell.enable = lib.mkEnableOption "myHomeManager.nushell";
    config = lib.mkIf config.myHomeManager.nushell.enable {
      programs.nushell = {
        enable = true;
        configFile.source = ./config.nu;
        # Pinned to the behaviour we've always had (HM's new default of true
        # only applies from stateVersion 26.11), which also quiets its warning.
        loadSessionVariables = false;
      };
    };
  };
}
