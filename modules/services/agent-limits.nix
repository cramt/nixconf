# Memory caps for T3 Code's agents, so agent load can't take down the host
# running them (luna's 2026-12-29 hang: agent builds ate RAM until nothing
# could be killed).
#
# The t3code fork already runs every agent session in its own transient
# scope, t3code-<agent>-<id>.scope, under
# app.slice/app-t3code.slice/app-t3code-agents.slice/app-t3code-agents-<hash>.slice
# (apps/server/src/process/agentScope.ts), with OOMPolicy=stop so a kernel
# OOM inside one ends that session and the thread reports it. It also sets
# MemoryHigh/MemoryMax on app-t3code-agents.slice at runtime with
# `set-property` on every server start, sized as RAM minus 4-6 GB, which
# leaves no room for the build pool and, without swap, no MemoryHigh at all.
# Those runtime values beat a declared drop-in until the next daemon-reload,
# so our caps go one level up on app-t3code.slice, which the fork gives no
# memory limits: a parent's limit binds every child whatever the child says.
# The server itself (t3code.service) stays outside the cap, in the reserve.
{...}: {
  flake.nixosModules."services.agent-limits" = {
    config,
    lib,
    hostDir,
    buildPool,
    ...
  }: let
    cfg = config.myNixOS.services.agent-limits;
    user = config.services.t3code.user;
    mib = n: "${toString n}M";
    physMiB =
      lib.foldl' (acc: r: acc + r.range / 1048576) 0
      (lib.filter (r: r.type == "phys_mem")
        (lib.concatMap (m: m.resources) (config.hardware.facter.report.hardware.memory or [])));
    buildJobs = (buildPool.${baseNameOf hostDir} or {maxJobs = 0;}).maxJobs;
    agentsMax = cfg.ramMiB - cfg.reserve.systemMiB - buildJobs * cfg.reserve.perBuildJobMiB;
  in {
    options.myNixOS.services.agent-limits = {
      enable = lib.mkEnableOption "myNixOS.services.agent-limits";
      ramMiB = lib.mkOption {
        type = lib.types.ints.positive;
        default = physMiB;
        defaultText = "installed RAM from the facter report";
        description = "Installed RAM the caps are carved from.";
      };
      reserve = {
        systemMiB = lib.mkOption {
          type = lib.types.ints.unsigned;
          # callisto, measured 2027-01-02: hestia peaks at 1.75G, the t3code
          # server 0.6G, everything else in system.slice under 0.15G each, and
          # the kernel keeps 0.5G of the 16G out of MemTotal.
          default = 3072;
          description = "Kept for everything that isn't an agent or a pool build: sshd, tailscaled, the t3code server, the host's services, the kernel.";
        };
        perBuildJobMiB = lib.mkOption {
          type = lib.types.ints.unsigned;
          # callisto's nix-daemon peaked at 4.9G on its 2 pool slots
          # (2027-01-02); C++/Rust links routinely take 2-4G each.
          default = 3072;
          description = "Kept per build-pool slot (host.nix `builder.maxJobs`), so peers' builds aren't starved by agents.";
        };
      };
      perSession = {
        memoryMax = lib.mkOption {
          type = lib.types.ints.positive;
          # T3OS's 6G per agent space, but never so close to the group cap
          # that one session can crowd out every other.
          default = lib.min 6144 (agentsMax * 3 / 4);
          description = "MemoryMax (MiB) of each agent session's scope.";
        };
        memorySwapMax = lib.mkOption {
          type = lib.types.ints.unsigned;
          default = 1024;
          description = "MemorySwapMax (MiB) of each agent session's scope.";
        };
      };
    };

    config = lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = config.services.t3code.enable;
          message = "myNixOS.services.agent-limits caps T3 Code's agents; enable myNixOS.services.t3code too.";
        }
        {
          # 4G is about what one agent plus a modest cargo build needs.
          assertion = agentsMax >= 4096;
          message = "myNixOS.services.agent-limits: ${toString cfg.ramMiB}M RAM minus reserves leaves agents ${toString agentsMax}M; lower the reserves or the host's builder.maxJobs.";
        }
      ];

      # Without swap there's nothing to reclaim anon memory into, so MemoryHigh
      # stalls agents instead of leading to a kill, and oomd's pressure signal
      # is degraded (luna logged "No swap; memory pressure usage will be
      # degraded" until it got zram). Same setup as luna.
      zramSwap = {
        enable = lib.mkDefault true;
        memoryPercent = lib.mkDefault 50;
      };

      systemd.user.units = {
        "app-t3code.slice" = {
          overrideStrategy = "asDropin";
          # MemoryHigh at 90% throttles a runaway into memory pressure, and
          # oomd then kills the agent scope reclaiming hardest (measured on
          # saturn: a `tail /dev/zero` past MemoryHigh was killed 22s in, at
          # 82% pressure, nothing else in the slice touched). 50%/20s acts
          # before luna's 80%/30s on user.slice and the root slice, so an
          # agent goes before anything else in the user session does.
          # MemoryMax is the backstop when growth outruns oomd: the kernel
          # OOM-kills inside the slice, where the fork sets oom_score_adj 800.
          # Swap is capped so agents can't fill zram and squeeze everything
          # else's swap out.
          text = ''
            [Slice]
            MemoryHigh=${mib (agentsMax * 9 / 10)}
            MemoryMax=${mib agentsMax}
            MemorySwapMax=${mib (agentsMax / 4)}
            ManagedOOMMemoryPressure=kill
            ManagedOOMMemoryPressureLimit=50%
            ManagedOOMMemoryPressureDurationSec=20s
          '';
        };
        # Every scope the fork starts is t3code-<agent>-<id>.scope, and
        # systemd applies a prefix drop-in to transient units too (checked on
        # saturn: a probe-.scope.d MemoryMax=768M killed its scope at
        # exactly 768M+256M swap, Result=oom-kill).
        "t3code-.scope" = {
          overrideStrategy = "asDropin";
          text = ''
            [Scope]
            MemoryMax=${mib cfg.perSession.memoryMax}
            MemorySwapMax=${mib cfg.perSession.memorySwapMax}
          '';
        };
      };

      # When systemd-oomd.socket restarts (any deploy that bumps systemd),
      # user managers drop their registration and don't re-send it until a
      # ManagedOOM property changes: on luna 2027-01-02, oomctl showed no
      # user cgroups after the 01:18 deploy, though the slices said kill.
      # Reproduced on saturn; re-setting the same value re-registers the
      # whole user manager. The leading `-` covers a user manager that isn't
      # up yet, and one that starts later registers by itself.
      systemd.services.systemd-oomd.serviceConfig.ExecStartPost = [
        "-${config.systemd.package}/bin/systemctl --user --machine=${user}@ set-property --runtime app-t3code.slice ManagedOOMMemoryPressure=kill"
      ];
    };
  };
}
