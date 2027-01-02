# Boxes nobody sits at should get themselves out of a wedged state instead of
# waiting for someone to walk over and hold the power button. Borrowed from
# T3OS. Left out on purpose: inotify and vm.max_map_count (NixOS's own
# sysctl.nix defaults are already at or above T3OS's), and NOFILE (systemd's
# 1024:524288 stands: node, rust and go raise their soft limit themselves, and
# luna's last 30 days of journal have no "Too many open files").
{...}: {
  flake.nixosModules."features.unattended" = {
    config,
    lib,
    ...
  }: let
    cfg = config.myNixOS.unattended;
    watchdogRule = ''
      SUBSYSTEM=="watchdog", DRIVERS=="${cfg.watchdog}", SYMLINK+="watchdog-unattended"
    '';
  in {
    options.myNixOS.unattended = {
      enable = lib.mkEnableOption "myNixOS.unattended";
      watchdog = lib.mkOption {
        type = lib.types.nullOr (lib.types.enum ["iTCO_wdt"]);
        default = null;
        description = ''
          Kernel driver of the hardware watchdog PID 1 pets. Set only after
          checking the host has one (`wdctl`, /sys/class/watchdog/*/identity).
        '';
      };
      neverSleep = lib.mkEnableOption "ignoring lid, idle and sleep keys, and refusing every sleep mode";
    };

    config = lib.mkIf cfg.enable (lib.mkMerge [
      {
        boot.kernel.sysctl = {
          # A panicked kernel otherwise sits there forever.
          "kernel.panic" = 10;
          # After an oops the kernel limps on with whatever locks the dead
          # task held, which on these boxes ends as a slow hang, not recovery.
          "kernel.panic_on_oops" = 1;
        };
      }

      (lib.mkIf (cfg.watchdog != null) {
        boot.kernelModules = [cfg.watchdog];
        # systemd picks /dev/watchdog0 by default, and which driver gets 0 is
        # probe order: on luna it's mei_wdt (Intel AMT), which is ALARMONLY and
        # never resets anything. A name by driver pins the one that reboots.
        services.udev.extraRules = watchdogRule;
        # A switch reloads udev rules but replays no events, so on a running
        # host the link (and with it PID 1's watchdog) only appeared at the next
        # reboot: luna and callisto had neither after the 2027-01-02 deploy.
        systemd.services.watchdog-unattended-link = {
          wantedBy = ["multi-user.target"];
          after = ["systemd-udevd.service"];
          restartTriggers = [watchdogRule];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${config.systemd.package}/bin/udevadm trigger --settle --subsystem-match=watchdog --action=add";
          };
        };
        systemd.settings.Manager = {
          # PID 1 reopens a missing device until udev makes the link, so no
          # ordering is needed.
          WatchdogDevice = "/dev/watchdog-unattended";
          # A hung PID 1 (or a hard lockup that takes it with it, luna on
          # 2026-12-28) resets the board after 30s. RebootWatchdogSec keeps
          # systemd's 10min: luna's /pool can take a while to unmount.
          RuntimeWatchdogSec = "30s";
        };
      })

      (lib.mkIf cfg.neverSleep {
        # A builder that sleeps is a builder that times out the pool's probes.
        # The power key still powers off: that one is a human's decision.
        services.logind.settings.Login = {
          HandleLidSwitch = "ignore";
          HandleLidSwitchExternalPower = "ignore";
          HandleLidSwitchDocked = "ignore";
          HandleSuspendKey = "ignore";
          HandleHibernateKey = "ignore";
          IdleAction = "ignore";
        };
        systemd.sleep.settings.Sleep = {
          AllowSuspend = "no";
          AllowHibernation = "no";
          AllowSuspendThenHibernate = "no";
          AllowHybridSleep = "no";
        };
      })
    ]);
  };
}
