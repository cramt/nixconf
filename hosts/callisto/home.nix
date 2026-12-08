{...}: {
  home.username = "cramt";
  home.homeDirectory = "/home/cramt";

  myHomeManager.bundles.general.enable = true;
  # Toolchain and the claude CLI for the t3code agents.
  myHomeManager.bundles.development.enable = true;

  home.stateVersion = "27.05";
}
