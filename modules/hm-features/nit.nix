{...}: {
  hmModules.features.nit = {
    config,
    lib,
    pkgs,
    ...
  }: let
    cfg = config.myHomeManager.nit;
  in {
    options.myHomeManager.nit.enable = lib.mkEnableOption "myHomeManager.nit";

    config = lib.mkIf cfg.enable {
      home.packages = [pkgs.nit];

      # nit has no global layer besides this file (a repo's .nit.toml only
      # overrides per repository), so owning it is the only declarative route.
      # The cost: nit's own Settings page and shortcuts sheet can't save; change
      # things here instead.
      xdg.configFile."nit/config.toml".source = (pkgs.formats.toml {}).generate "nit-config.toml" {
        diff.layout = "unified";
        # Action ids are from nit's web/modules/commands/actions.tsx. j/k move a
        # line instead of a file, so files go to h/l, which nothing binds.
        keys = {
          line-down = ["j"];
          line-up = ["k"];
          next-file = ["l"];
          prev-file = ["h"];
        };
      };
    };
  };
}
