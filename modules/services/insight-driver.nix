# progress-engine's insight batches, run unattended on whatever Claude pool
# quota would otherwise go to waste.
#
# A batch is a T3 Code scheduled task: one thread that follows progress-engine's
# insight-batch or chancellor-batch skill (`products`), each product in its own
# clone and T3 project so the two run side by side, and every run shows up in
# T3 Code with its transcript. The insight skill calls its driver's
# subcommands for everything a script can decide
# (crates/vivisurgeons-insight/driver/README.md); the chancellor skill gates
# on the replay milestone.
#
# *When* a batch runs is T3 Code's own call: the tasks are on the fork's
# quota schedule (cramt/t3code FORK.md, "Quota-gated tasks"). Every 5 minutes
# the server starts a batch only when its project has no live thread (a batch
# runs for hours; a second would write into the same checkout; any background
# work counts, awaited or not, and nothing starts in the 10 minutes after a
# server restart, while interrupted batches resume), its last three
# didn't all die at once, its disks have minFreeGiB free, and the pool is under
# pace. "Under pace" is per window, not in total: an account's 7-day surplus is
# what's left minus the share of the window still to run, so idle nights bank
# surplus and the batches spend only that, never what a busy week of
# hand-driven work needs. The account judged is the one cli-proxy-api's
# reset-first routing spends next (soonest 7-day reset with any left), since
# usage it leaves at its reset is lost. One batch measured 2026-10-13 cost
# ~0.06 of a 7-day window and ~0.4 of a 5-hour one, which is what the defaults
# leave room for. At most one quota task starts per check, so the next decision
# reads quota that counts it. Insight's driver stopped for a human needs no
# check here: the skill's `start` exits at once, and three quick exits hold
# the task for 3h. For a stop, read escalations.md in the state dir, then
# clear it with the driver's `resume` subcommand.
#
# What's left here: insight-driver-clone clones each runner checkout that is
# missing, before t3code-declare registers it as a project (batches push to
# main when their gates pass; there is no branch to merge), and a 5-minute
# timer wakes a batch whose turn died on a transient error and rebuilds
# <stateDir>/metrics.prom (insight_driver_*) from the driver's files, for the
# Insight driver dashboard; luna links it into node_exporter with
# metrics.textfiles.
{...}: {
  flake.nixosModules."services.insight-driver" = {
    config,
    lib,
    pkgs,
    ...
  }: let
    cfg = config.myNixOS.services.insight-driver;
    t3 = lib.getExe' config.services.t3code.package "t3";
    dir = lib.escapeShellArg cfg.stateDir;

    # metrics.prom, rebuilt whole from the driver's own files, so no producer
    # has to edit another's lines.
    renderMetrics = pkgs.writeShellApplication {
      name = "insight-driver-metrics";
      runtimeInputs = [pkgs.jq pkgs.coreutils];
      text = ''
        json() { if [ -s "$1" ]; then cat "$1"; else echo null; fi; }
        # Files, not arguments: metrics.jsonl grows every batch, and one
        # argument may not exceed 128KiB (E2BIG).
        jq -nr \
          --slurpfile driver <(json ${dir}/state.json) \
          --slurpfile lines <(cat ${dir}/metrics.jsonl 2>/dev/null || true) '
          $driver[0] as $driver |
          ($lines | map(select(.batch))) as $batches |
          def ts: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
          def metric($name; $type; $help; $samples):
            if ($samples | length) == 0 then empty else
              "# HELP insight_driver_\($name) \($help)",
              "# TYPE insight_driver_\($name) \($type)",
              ($samples[] | "insight_driver_\($name)\(.[0]) \(.[1])")
            end;
          def gauge($name; $help; $v):
            if $v == null then empty else metric($name; "gauge"; $help; [["", $v]]) end;
          ($batches | last) as $last |
          gauge("running"; "1 while a batch is in flight."; if $driver.inFlight then 1 else 0 end),
          gauge("stopped"; "1 while the driver waits for a human."; if $driver.stopped then 1 else 0 end),
          gauge("consecutive_failures"; "Failed or empty batches in a row; 2 stops the driver."; $driver.consecutiveFailures),
          metric("batches_total"; "counter"; "Batches recorded, by outcome.";
            [$batches | group_by(.outcome)[] | ["{outcome=\"\(.[0].outcome)\"}", length]]),
          if $last == null then empty else
            gauge("last_batch"; "Number of the latest recorded batch."; $last.batch),
            gauge("last_batch_duration_seconds"; "Wall clock of the latest batch.";
              ($last.endedAt | ts) - ($last.startedAt | ts)),
            gauge("last_batch_commits"; "Commits in the latest batch."; $last.commits),
            metric("last_batch_abilities_gained"; "gauge"; "Abilities the latest batch made parse.";
              [["{scope=\"all\"}", $last.overall.abilities.gained],
               ["{scope=\"milestone\",milestone=\"\($last.milestone.name)\"}", $last.milestone.abilities.gained]]),
            metric("milestone_abilities"; "gauge"; "Abilities parsed in the current milestone after the latest batch.";
              [["{milestone=\"\($last.milestone.name)\"}", $last.milestone.abilities.after]])
          end
        ' > ${dir}/metrics.prom.tmp
        mv ${dir}/metrics.prom.tmp ${dir}/metrics.prom
      '';
    };

    # Each product's clone, which is also its T3 Code project.
    checkouts = {
      insight = cfg.checkout;
      chancellor = cfg.chancellorCheckout;
    };

    quota = {
      inherit (cfg) minFreeGiB;
      minWeeklySurplus = cfg.minSlack;
      minSessionLeft = cfg.minFiveHour;
    };

    clone = pkgs.writeShellApplication {
      name = "insight-driver-clone";
      runtimeInputs = [pkgs.git pkgs.openssh];
      text = lib.concatMapStrings (c: ''
        [ -e ${lib.escapeShellArg c}/.git ] || git clone -q ${lib.escapeShellArg cfg.remote} ${lib.escapeShellArg c}
      '') (lib.attrValues checkouts) + ''
        mkdir -p ${lib.escapeShellArg cfg.chancellorStateDir}/batches
      '';
    };

    # Wakes a product's newest thread when its turn died on a transient API
    # or network error. Such a batch (c23 on 2026-11-25, DNS EAI_AGAIN
    # mid-write) leaves its work uncommitted in the clone, and a fresh batch
    # would adopt that tree without knowing what it was; waking the dead
    # thread keeps its context. Only the newest top-level thread, only a
    # transient error, at most 3 wakes (counted from the wake messages already
    # in the thread, not runCount: every background-task wake is a run, and a
    # healthy batch reaches 14-30), within 6h. The error is the show's
    # top-level `error` (b98 on 2026-12-11 died on SQLITE_BUSY there, with an
    # ordinary last message, and lay dead two hours). T3 Code has no such retry
    # of its own. The thread lists also feed metrics.prom.
    #
    # Every `t3 thread` call opens statev2.sqlite itself, server or not: it
    # mints its MCP session as a row there, and builds that storage layer
    # (migrations "as owner" included) before it checks for a live server. So
    # it never runs while t3code.service is down. On 2026-12-11 the listing
    # retries kept rewriting -wal/-shm during t3code-userdata-to-ssd's
    # stop-and-copy, failed its rsync twice (exit 24), and kept the server
    # down ~45 min. Drop the gate once `t3 thread` checks for the server before
    # it opens the DB.
    wake = pkgs.writeShellApplication {
      name = "insight-driver-wake";
      runtimeInputs = [pkgs.jq pkgs.coreutils pkgs.systemd renderMetrics];
      text = ''
        # Called on its own before each t3, never inside $(...) or a pipe,
        # where exit would only leave the subshell.
        server_up() {
          systemctl --user is-active --quiet t3code.service && return
          echo "t3code.service is not active; leaving its DB alone" >&2
          exit 0
        }
        for checkout in ${lib.escapeShellArgs (map (p: checkouts.${p}) cfg.products)}; do
          # The listing fails now and then and passes a moment later (31 of 72
          # ticks on 2026-12-11, with the DB on /pool's HDD at ~50% IO pressure
          # and the server logging "database is locked"), so try three times
          # before waiting for the next tick. With --json the CLI logs to
          # stdout, so a failed try's stdout is its error.
          threads=""
          for _ in 1 2 3; do
            server_up
            if out=$(${t3} thread list --base-dir ${lib.escapeShellArg config.services.t3code.dataDir} \
                 --project "$checkout" --json); then
              threads=$out
              break
            fi
            printf '%s\n' "$out" | tail -n 5 >&2
            sleep 10
          done
          [ -n "$threads" ] || { echo "thread list failed for $checkout" >&2; continue; }
          live=$(jq -r '[.[] | select(.parentThreadId == null)
            | select((.status | IN("preparing", "queued", "starting", "running", "waiting"))
                     or (.pendingBackgroundTasks | length) > 0)] | length' <<<"$threads")
          [ "$live" = 0 ] || continue
          dead=$(jq -r --argjson now "$(date +%s)" '
            [.[] | select(.parentThreadId == null)] | sort_by(.createdAt) | last // empty
            | select(.status == "failed"
                     and $now - (.updatedAt | sub("\\.[0-9]+Z$"; "Z") | fromdate) < 21600)
            | .threadId' <<<"$threads")
          [ -n "$dead" ] || continue
          server_up
          if ${t3} thread show --base-dir ${lib.escapeShellArg config.services.t3code.dataDir} \
               "$dead" --messages 1000 --json \
             | jq -e '([.messages[] | select(.role == "user" and (.text | startswith("Your turn died on a transient")))] | length) < 3
                      and ((.error // "") + " " + (.messages[-1].text // "")
                           | test("Can.t reach the API server|EAI_AGAIN|ECONNRESET|ETIMEDOUT|socket hang up|overloaded_error|API Error: 5[0-9][0-9]|SQLITE_BUSY"))' >/dev/null; then
            server_up
            ${t3} thread send --base-dir ${lib.escapeShellArg config.services.t3code.dataDir} "$dead" \
              "Your turn died on a transient API or network error; it's back. Your work is as you left it in the tree. Carry on from where you were." >/dev/null \
              && echo "woke $dead in $checkout"
          fi
        done
        insight-driver-metrics || echo "insight-driver-metrics failed" >&2
      '';
    };
  in {
    options.myNixOS.services.insight-driver = {
      enable = lib.mkEnableOption "myNixOS.services.insight-driver";
      remote = lib.mkOption {
        type = lib.types.str;
        default = "git@github.com:cramt/progress-engine.git";
        description = "Where the runner clones progress-engine from and pushes its batches to (main).";
      };
      checkout = lib.mkOption {
        type = lib.types.str;
        default = "/pool/dev/progress-engine-insight";
        description = ''
          The runner's clone for Insight batches, on main, and its T3 Code
          project. A clone, not a worktree of the human's checkout: a worktree
          can't have main checked out twice.
        '';
      };
      stateDir = lib.mkOption {
        type = lib.types.str;
        default = "/pool/dev/progress-engine-insight-state";
        description = "The driver's --state-dir. On /pool because every batch keeps ~50MB of snapshots and transcripts.";
      };
      products = lib.mkOption {
        type = lib.types.nonEmptyListOf (lib.types.enum ["insight" "chancellor"]);
        default = ["insight" "chancellor"];
        description = ''
          What the runner works on, each in its own clone at the same time:
          Insight's grammar (the insight-batch skill) and Chancellor's replay
          milestone (the chancellor-batch skill). A product left out has its
          task declared disabled.
        '';
      };
      chancellorCheckout = lib.mkOption {
        type = lib.types.str;
        default = "/pool/dev/progress-engine-chancellor";
        description = "The runner's clone for Chancellor batches, on main, and its T3 Code project, so a Chancellor batch runs beside an Insight one.";
      };
      chancellorStateDir = lib.mkOption {
        type = lib.types.str;
        default = "/pool/dev/progress-engine-chancellor-state";
        description = "The chancellor batches' state dir: batches/<n>/ baselines and the handoff.";
      };
      minFreeGiB = lib.mkOption {
        type = lib.types.ints.positive;
        default = 5;
        description = "Free space, in GiB, a batch needs on /tmp, the T3 data dir and its clone before one starts.";
      };
      minSlack = lib.mkOption {
        type = lib.types.float;
        default = 0.1;
        description = "7-day surplus over even pace of the account the proxy spends next (soonest reset), in account-weeks, needed to start a batch.";
      };
      minFiveHour = lib.mkOption {
        type = lib.types.float;
        default = 0.5;
        description = "5-hour share the account spent next must have left, so a batch doesn't stall mid-writer.";
      };
    };

    config = lib.mkIf cfg.enable {
      services.t3code = {
        projects.progress-engine-insight.workspaceRoot = cfg.checkout;
        projects.progress-engine-chancellor.workspaceRoot = cfg.chancellorCheckout;
        scheduledTasks.insight = {
          title = "insight batch";
          project = cfg.checkout;
          enabled = lib.elem "insight" cfg.products;
          schedule.quota = quota // {cooldownMinutes = 120;};
          model.model = "claude-opus-5-5";
          prompt = ''
            Run one insight batch with the insight-batch skill, state dir
            ${cfg.stateDir}.
          '';
        };
        scheduledTasks.chancellor = {
          title = "chancellor batch";
          project = cfg.chancellorCheckout;
          enabled = lib.elem "chancellor" cfg.products;
          schedule.quota = quota // {cooldownMinutes = 120;};
          model.model = "claude-opus-5-5";
          prompt = ''
            Run one chancellor batch with the chancellor-batch skill, state dir
            ${cfg.chancellorStateDir}.
          '';
        };
        # Reviews what the batches pushed, so it spends the same spare quota
        # as they do. A quota task otherwise starts at every check that
        # passes, and the overseer has nothing new to review more often than
        # every few hours (it ran three times in its first two hours).
        scheduledTasks.runner-overseer = {
          title = "runner overseer";
          project = "/pool/dev/progress-engine";
          enabled = cfg.products != [];
          schedule.quota = quota // {cooldownMinutes = 6 * 60;};
          model.model = "claude-opus-5-5";
          workspace.worktree = {
            baseRef = "origin/main";
            startFromOrigin = true;
          };
          prompt = ''
            Check in on the runner, following the runner-overseer skill. Read
            the latest entries of ${cfg.stateDir}/overseer.md first; if it
            lists a review backlog, work it before anything else.
          '';
        };
      };

      systemd.user.services.insight-driver-clone = {
        description = "Clone each runner checkout that is missing";
        before = ["t3code-declare.service"];
        wantedBy = ["t3code-declare.service"];
        unitConfig.ConditionUser = config.services.t3code.user;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe clone;
        };
      };

      systemd.user.services.insight-driver-wake = {
        description = "Wake an insight batch that died on a transient error, and render its metrics";
        # Stopping the server stops a run mid-retry too, so nothing touches
        # the DB between the stop and whatever the stop was for.
        partOf = ["t3code.service"];
        after = ["t3code.service"];
        unitConfig.ConditionUser = config.services.t3code.user;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe wake;
        };
      };
      systemd.user.timers.insight-driver-wake = {
        description = "Wake dead insight batches and render their metrics";
        wantedBy = ["timers.target"];
        unitConfig.ConditionUser = config.services.t3code.user;
        timerConfig = {
          OnCalendar = "*:0/5";
          RandomizedDelaySec = "30s";
        };
      };
    };
  };
}
