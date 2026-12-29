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
    nit = pkgs.symlinkJoin {
      name = "nit-with-servers-${pkgs.nit.version}";
      paths = [pkgs.nit];
      nativeBuildInputs = [pkgs.makeWrapper];
      postBuild = ''
        wrapProgram $out/bin/nit --suffix PATH : ${lib.makeBinPath (with pkgs; [
          typescript-language-server
          rust-analyzer
        ])}
      '';
      inherit (pkgs.nit) meta;
    };

    settings = {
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

    # nit writes config.toml itself: Settings, and which language servers are on,
    # kept per checkout as [repo."<path>"] language-servers. So the file stays
    # nit's and these settings are merged over it on every switch, tomlkit
    # keeping nit's comments and order. A table merges key by key; anything else
    # (arrays included) is replaced.
    merge = pkgs.writers.writePython3 "nit-config-merge" {
      libraries = [pkgs.python3Packages.tomlkit];
    } ''
      import json
      import os
      import sys

      import tomlkit

      path, declared = sys.argv[1], json.loads(sys.argv[2])
      # A symlink here is a previous generation's read-only copy: take its
      # content, write a real file in its place.
      try:
          with open(path) as f:
              doc = tomlkit.parse(f.read())
      except FileNotFoundError:
          doc = tomlkit.document()


      def merge(into, new):
          for k, v in new.items():
              if isinstance(v, dict) and isinstance(into.get(k), dict):
                  merge(into[k], v)
              else:
                  into[k] = v


      merge(doc, declared)
      os.makedirs(os.path.dirname(path), exist_ok=True)
      tmp = path + ".tmp"
      with open(tmp, "w") as f:
          f.write(tomlkit.dumps(doc))
      if os.path.islink(path):
          os.unlink(path)
      os.replace(tmp, path)
    '';
  in {
    options.myHomeManager.nit.enable = lib.mkEnableOption "myHomeManager.nit";

    config = lib.mkIf cfg.enable {
      home.packages = [nit];

      home.activation.nitConfig = lib.hm.dag.entryAfter ["linkGeneration"] ''
        run ${merge} ${lib.escapeShellArg "${config.xdg.configHome}/nit/config.toml"} \
          ${lib.escapeShellArg (builtins.toJSON settings)}
      '';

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
      # `nit service install` wrote these same two files before this unit
      # existed, and home-manager refuses to clobber them, which fails the
      # whole switch.
      xdg.configFile."systemd/user/nit.service".force = true;
      xdg.configFile."systemd/user/default.target.wants/nit.service".force = true;
    };
  };
}
