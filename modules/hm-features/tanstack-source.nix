{...}: {
  hmModules.features.tanstack-source = {
    config,
    lib,
    pkgs,
    ...
  }: let
    src = pkgs.tanstack-source;
  in {
    options.myHomeManager.tanstack-source = {
      enable = lib.mkEnableOption "TanStack Source CLI (src)";
      agentListen = lib.mkEnableOption "the runner that lets paired browsers start agents on this computer (pair once with `src agent listen`)";
    };

    config = lib.mkIf config.myHomeManager.tanstack-source.enable {
      home.packages = [src];

      # What `src auth setup-git` would write into ~/.gitconfig, except that
      # writes the node and script store paths of whichever src ran it, which
      # go stale on the next bump. The leading "" drops inherited helpers for
      # this host, as setup-git does.
      programs.git.settings.credential."https://source.tanstack.com".helper = [
        ""
        "!${lib.getExe src} auth git-credential"
      ];

      # `src agent setup` (run once by hand: it's a per-person choice about
      # transcript uploads) writes hooks and the link handler with this
      # build's store paths baked in. --refresh rewrites only what setup added
      # before and asks before anything new, which is what /install does on
      # every upgrade. No-op until setup has run.
      home.activation.tanstack-source-refresh = lib.hm.dag.entryAfter ["writeBoundary" "claude-settings"] ''
        if [ -d "$HOME/.agents/skills/source" ]; then
          run ${lib.getExe src} agent setup --refresh </dev/null \
            || echo "tanstack-source: src agent setup --refresh failed" >&2
        fi
      '';
    
      # The unit `src agent listen --install` writes, minus its hand-written
      # copy in ~/.config that bakes in the store paths of the src that ran it.
      # It starts the agents (T3 Code, Claude Code) by name, so it needs the
      # user's profile on PATH, plus bwrap and socat for its sandbox.
      systemd.user.services.tanstack-source-agent-listen = lib.mkIf config.myHomeManager.tanstack-source.agentListen {
        Unit = {
          Description = "TanStack Source: src agent listen";
          After = ["network-online.target"];
        };
        Service = {
          ExecStart = "${lib.getExe src} agent listen --hostname source.tanstack.com";
          Environment = [
            "PATH=${lib.makeBinPath [pkgs.bubblewrap pkgs.socat]}:/run/wrappers/bin:/etc/profiles/per-user/${config.home.username}/bin:/run/current-system/sw/bin"
            "SRC_AGENT_LISTEN_SERVICE=1"
          ];
          # Agents it started outlive a restart of the listener.
          KillMode = "process";
          Restart = "on-failure";
          RestartSec = 60;
        };
        Install.WantedBy = ["default.target"];
      };
    };
  };
}
