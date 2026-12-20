{ inputs, ... }: {
  hmModules.features.hyperbox = { config, lib, pkgs, ... }: {
    options.myHomeManager.hyperbox.enable = lib.mkEnableOption "myHomeManager.hyperbox";
    config = lib.mkIf config.myHomeManager.hyperbox.enable {
      home.packages = [ inputs.hyperbox.packages.${pkgs.stdenv.hostPlatform.system}.default ];
    };
  };
}
