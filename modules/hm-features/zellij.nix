{ ... }: {
  hmModules.features.zellij = { config, lib, ... }: {
    options.myHomeManager.zellij.enable = lib.mkEnableOption "myHomeManager.zellij";
    config = lib.mkIf config.myHomeManager.zellij.enable {
      programs.zellij = {
        enable = true;
        settings = {
          show_startup_tips = false;
          pane_frames = false;
          session_serialization = false;
          pane_viewport_serialization = false;
        };
      };
    };
  };
}
