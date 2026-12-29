{
  config,
  inputs,
  pkgs,
  ...
}: {
  # An old Clevo laptop (i7-6700HQ, 16G) whose only job is the build pool.
  imports = [
    inputs.disko.nixosModules.default
    (import ./disko.nix {device = "/dev/disk/by-id/ata-Samsung_SSD_860_EVO_1TB_S3YBNB0K827304P";})
  ];

  # Kernel modules, microcode, firmware come from the report
  # (`just facter callisto` to retake it).
  hardware.facter.reportPath = ./facter.json;

  boot = {
    loader.systemd-boot.enable = true;
    loader.systemd-boot.configurationLimit = 10;
    loader.efi.canTouchEfiVariables = true;
    kernelPackages = pkgs.linuxPackages_latest;
    # Skylake: the default Retbleed mitigation is IBRS, the expensive one,
    # and it drags Spectre v2 onto IBRS too. Configure scripts, most of a
    # typical nixpkgs build, are fork/exec-bound, which is where kernel
    # entry costs show (Phoronix: the IBRS default at 89% of retbleed=off,
    # https://www.phoronix.com/review/xeon-skylake-retbleed/4). Off, on a
    # machine that only builds; Spectre v2 keeps retpolines. `retbleed=stuff`
    # is the mitigated middle ground if this ever runs anything else.
    kernelParams = ["retbleed=off" "spectre_v2=retpoline"];
  };

  # It sits on a desk next to Alex, so quiet beats fast. Package power and
  # temperature under 8 threads of `yes`, measured live on 2026-12-10:
  #   balance_performance + turbo (the default)  36 W  81 °C  3.1 GHz
  #   turbo off (either balance_* EPP)           22 W  68 °C  2.6 GHz
  #   EPP "power"                                 5 W  53 °C  0.9 GHz
  # Turbo off costs 16% clock for 39% less heat. EPP "power" pins every core
  # at 900 MHz under load, luna's old trap (hosts/luna/configuration.nix).
  # balance_power changes nothing at full load but ramps up less eagerly for
  # short bursts. The governor is intel_pstate's own powersave (HWP), the
  # kernel default here.
  systemd.tmpfiles.rules = [
    "w /sys/devices/system/cpu/intel_pstate/no_turbo - - - - 1"
    "w /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference - - - - balance_power"
  ];

  # Plugged in for good, so hold the battery at 70-80% instead of 100%. The
  # Clevo EC (W65_W67RB) has a "flexicharger" that mainline doesn't expose;
  # tuxedo-drivers' clevo_wmi adds it to BAT0 as charge_control_*_threshold
  # (start 40-95, end 60-100, in fixed steps). The EC silently ignores any
  # write that would put start above end, so start goes before and after end
  # (that order works from any starting pair), and a readback fails the unit
  # if it still didn't take.
  hardware.tuxedo-drivers.enable = true;
  boot.kernelModules = ["clevo_wmi"];
  systemd.services.battery-charge-limit = {
    wantedBy = ["multi-user.target"];
    after = ["systemd-modules-load.service"];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      bat=/sys/class/power_supply/BAT0
      echo 70 > $bat/charge_control_start_threshold
      echo 80 > $bat/charge_control_end_threshold
      echo 70 > $bat/charge_control_start_threshold
      echo Custom > $bat/charge_type
      got="$(cat $bat/charge_control_start_threshold) $(cat $bat/charge_control_end_threshold) $(cat $bat/charge_type)"
      [ "$got" = "70 80 Custom" ] || { echo "EC kept '$got', not '70 80 Custom'" >&2; exit 1; }
    '';
  };

  myNixOS = {
    nvidia = {
      enable = true;
      # GeForce 940M (GM108M, Maxwell). NVIDIA dropped Maxwell/Pascal/Volta
      # after the 580 branch, and `stable` builds fine but can't bind the
      # card. Optimus with i915 driving the panel. Nothing renders here, so no
      # PRIME config, same as ganymede.
      package = config.boot.kernelPackages.nvidiaPackages.legacy_580;
    };
    bundles.general.stylixAsset = ../../media/artemis2_1.jpg;
    bundles.general.enable = true;
    bundles.users.enable = true;
    services = {
      sshd.enable = true;
      # A T3 Code server in the fleet (myLib/t3code-fleet.nix), sharing the
      # cores with the build pool.
      t3code = {
        enable = true;
        # Nobody is ever logged in to 1Password here.
        onDiskSshKey.enable = true;
      };
    };
  };

  # codex ships enabled in t3code, but there's no codex CLI to run.
  services.t3code.providers.codex = false;

  # A builder that sleeps is a builder that times out the pool's probes.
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

  # Its own hestia daemon (~0.9 GB RSS at peak) so the cache survives luna
  # being off. x86_64 only: no binfmt here, so it never substitutes aarch64.
  myNixOS.services.hestia-cache.source.x86_64-linux = "local";

  # PSK from 1Password via op-secrets, which needs the network for its first
  # fetch: a fresh install comes up on ethernet once.
  myNixOS.wifi = {
    enable = true;
    networks = import ../../myLib/wifi.nix;
  };

  services.xserver.xkb = {
    variant = "nodeadkeys";
    layout = "dk";
  };
  console.keyMap = "dk-latin1";

  environment.systemPackages = [pkgs.ghostty.terminfo];

  system.stateVersion = "27.05";
}
