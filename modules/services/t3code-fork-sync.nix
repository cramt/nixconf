# Keeps the T3 Code fork (cramt/t3code) merged with upstream (pingdotgg/t3code):
# a T3 Code task on the fork's upstream schedule (FORK.md, "Upstream-triggered
# tasks"), which runs for the newest upstream head origin/main lacks, at most
# once per cooldownHours. Each run merges in a fresh worktree and pushes main;
# my-nixpkgs' updater picks the new rev up from there, so nothing here builds
# or deploys.
{...}: {
  flake.nixosModules."services.t3code-fork-sync" = {
    config,
    lib,
    pkgs,
    ...
  }: let
    cfg = config.myNixOS.services.t3code-fork-sync;
    dir = lib.escapeShellArg cfg.checkout;

    # The global git config signs in as the bot, which can't push to the
    # fork; the checkout's own sshCommand uses the user's GitHub key instead,
    # for the server's fetches and the run's push alike.
    clone = pkgs.writeShellApplication {
      name = "t3code-fork-clone";
      runtimeInputs = [pkgs.git pkgs.openssh];
      text = ''
        [ -e ${dir}/.git ] || git -c core.sshCommand=ssh clone -q git@github.com:cramt/t3code.git ${dir}
        git -C ${dir} config core.sshCommand ssh
        git -C ${dir} remote get-url upstream >/dev/null 2>&1 \
          || git -C ${dir} remote add upstream git@github.com:pingdotgg/t3code.git
      '';
    };
  in {
    options.myNixOS.services.t3code-fork-sync = {
      enable = lib.mkEnableOption "the T3 Code fork's upstream sync task";
      checkout = lib.mkOption {
        type = lib.types.str;
        default = "/pool/dev/t3code-fork";
        description = "The fork's clone and T3 Code project, with origin (the fork) and upstream remotes.";
      };
      checkMinutes = lib.mkOption {
        type = lib.types.ints.positive;
        default = 60;
        description = "How often the server fetches upstream and decides.";
      };
      cooldownHours = lib.mkOption {
        type = lib.types.ints.positive;
        # Upstream lands commits all day, so the hourly check alone fired nine
        # runs in 24h (2026-12-03/04), each a full merge, check and Android
        # rebuild downstream. One a day keeps the fork close enough.
        default = 24;
        description = "Minimum time from one sync's start to the next.";
      };
    };

    config = lib.mkIf cfg.enable {
      services.t3code = {
        projects.t3code-fork.workspaceRoot = cfg.checkout;
        scheduledTasks.fork-sync = {
          title = "fork upstream sync";
          project = cfg.checkout;
          schedule.upstream = {
            inherit (cfg) checkMinutes;
            cooldownMinutes = cfg.cooldownHours * 60;
            upstream = "upstream/main";
            base = "origin/main";
          };
          model.model = "claude-opus-5-5";
          workspace.worktree = {
            baseRef = "origin/main";
            startFromOrigin = true;
          };
          prompt = ''
            upstream/main has commits the fork's main lacks. Merge them,
            following FORK.md's "Syncing upstream" section, in this worktree.

            - Run the repo's commands through `nix develop --command`, with
              NODE_ENV unset: this server's environment sets it to
              production, which breaks React's test `act`.
            - Never commit pnpm-lock.yaml's `@pnpm/exe` hunk; check
              `git diff --cached pnpm-lock.yaml` before every commit.
            - When the checks pass, `git push origin HEAD:main`. If main moved
              meanwhile, merge origin/main and check again. my-nixpkgs'
              updater follows main by itself; don't touch it.
            - If a conflict can't be settled from FORK.md's feature
              descriptions, or a check fails in a way that needs a design
              call, push nothing and send one `dm-me "<message>"`: what
              upstream changed, what's blocking, and where the worktree is.
          '';
        };
      };

      systemd.user.services.t3code-fork-clone = {
        description = "Clone the T3 Code fork and add its upstream remote";
        before = ["t3code-declare.service"];
        wantedBy = ["t3code-declare.service"];
        unitConfig.ConditionUser = config.services.t3code.user;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe clone;
        };
      };
    };
  };
}
