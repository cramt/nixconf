{...}: {
  hmModules.features.nit = {
    config,
    lib,
    pkgs,
    ...
  }: let
    cfg = config.myHomeManager.nit;

    # nit finds its built-in language servers on PATH (crates/nit-lsp/src/adapters.rs),
    # and ours live only inside the editors' wrappers, so nit gets its own.
    # Suffixed: a project's own server on PATH still wins.
    servers = with pkgs; [
      basedpyright
      typescript-language-server
      rust-analyzer
      clang-tools
      gopls
      zls
    ];
    nit = pkgs.symlinkJoin {
      name = "nit-with-servers-${pkgs.nit.version}";
      paths = [pkgs.nit];
      nativeBuildInputs = [pkgs.makeWrapper];
      postBuild = ''
        wrapProgram $out/bin/nit --suffix PATH : ${lib.makeBinPath servers}
      '';
      inherit (pkgs.nit) meta;
    };
  in {
    options.myHomeManager.nit.enable = lib.mkEnableOption "myHomeManager.nit";

    config = lib.mkIf cfg.enable {
      home.packages = [nit];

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
        # nit has no Nix server of its own; nil, as helix and zed use.
        language-servers.nix = {
          command = [(lib.getExe pkgs.nil)];
          extensions.nix = "nix";
        };
      };

      # What `nit service install` writes, minus its pinned store path (which GC
      # would pull out from under it) and with the servers' PATH. The CLI hands
      # reviews to this daemon, so its PATH is what language servers come from.
      systemd.user.services.nit = {
        Unit.Description = "nit, keyboard-first code review";
        Service = {
          ExecStart = "${lib.getExe nit} daemon --service";
          Environment = [
            "PATH=/run/wrappers/bin:${config.home.profileDirectory}/bin:/etc/profiles/per-user/${config.home.username}/bin:/run/current-system/sw/bin"
            "XDG_CONFIG_HOME=${config.xdg.configHome}"
          ];
          # `nit logs` reads this file.
          StandardOutput = "append:${config.xdg.dataHome}/nit/nit.log";
          StandardError = "append:${config.xdg.dataHome}/nit/nit.log";
        };
        Install.WantedBy = ["default.target"];
      };
    };
  };
}
