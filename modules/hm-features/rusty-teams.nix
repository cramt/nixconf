{ inputs, ... }: {
  hmModules.features.rusty-teams = { config, lib, pkgs, ... }: let
    upstream = inputs.rusty-teams.packages.${pkgs.stdenv.hostPlatform.system}.default;
    # With FONTCONFIG_FILE unset, rusty-teams writes its own fonts.conf from just
    # $XDG_DATA_DIRS/*/fonts (crates/app-base/src/linux_fonts.rs) to hide a COLRv1
    # Noto Color Emoji. NixOS's system fonts only exist through /etc/fonts/conf.d,
    # so that list has no UI font and GPUI panics on '.SystemUIFont' at startup.
    # A set FONTCONFIG_FILE skips the rewrite. nixpkgs' emoji font is CBDT, so
    # there's no blank-emoji problem for it to avoid here.
    # No upstream issue yet. Remove once linux_fonts.rs includes the system fonts.conf.
    teams = pkgs.symlinkJoin {
      name = "rusty-teams-${upstream.version or "wrapped"}";
      paths = [ upstream ];
      nativeBuildInputs = [ pkgs.makeWrapper ];
      postBuild = ''
        wrapProgram $out/bin/teams --set-default FONTCONFIG_FILE /etc/fonts/fonts.conf
      '';
    };
  in {
    options.myHomeManager.rusty-teams.enable = lib.mkEnableOption "myHomeManager.rusty-teams";
    config = lib.mkIf config.myHomeManager.rusty-teams.enable {
      home.packages = [ teams ];
    };
  };
}
