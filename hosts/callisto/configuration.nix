{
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

  myNixOS = {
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
