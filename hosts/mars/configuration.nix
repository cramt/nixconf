{
  inputs,
  config,
  pkgs,
  lib,
  ...
}: {
  imports = [
    # Include the results of the hardware scan.
    ./hardware-configuration.nix
  ];

  # Bootloader.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  security.polkit.enable = true;

  # Stock (vanilla mainline) kernel, not zen or another patch set: zen's patches
  # panicked every boot on 7.3.4-zen1 (a duplicated worker->task deref in
  # workqueue.c, https://github.com/zen-kernel/zen-kernel/issues/425) and took
  # down every zen host at once. Vanilla is what upstream and Hydra test, and
  # zen bought nothing we ever measured. _latest rather than the LTS default so
  # the fleet stays on one kernel line (ganymede needs >= 7.3 for its hid driver).
  boot.kernelPackages = pkgs.linuxPackages_latest;
  # scx_rustland, the old services.scx default, went to scx's experimental
  # tree (sched-ext/scx 49e40c3538) and out of nixpkgs' scx-loader; bpfland is
  # its author's production BPF take on the same interactive-first policy.
  services.scx-loader = {
    enable = true;
    config.default_sched = "scx_bpfland";
  };
  boot.extraModprobeConfig = ''
    options usbhid mousepoll=2
  '';

  networking.firewall.allowedTCPPorts = [3600];

  myNixOS.secrets.zammadHttpToken = {
    reference = "op://Homelab/Zammad/httpToken";
    mode = "0640";
    group = (import ../../myLib/secrets.nix).group;
  };

  # The M365 work account (email, password, TOTP seed) for the outlook skill's
  # `outlook-browser login`. Same 1Password item luna's Copilot proxy reads.
  myNixOS.secrets.m365Account = {
    reference = "op://Homelab/M365Copilot/secretsJson";
    mode = "0640";
    group = (import ../../myLib/secrets.nix).group;
  };

  myNixOS = {
    gnupg.enable = true;
    onepassword.enable = true;
    t3code-remotes.enable = true;
    docker.enable = true;
    bluetooth.enable = true;
    intel-gpu.enable = true;
    bundles.general.enable = true;
    bundles.general.stylixAsset = ../../media/artemis2_1.jpg;
    bundles.graphical.enable = true;
    niri.enable = true;
    bundles.users.enable = true;
    # `tri` for the day job: mars builds at home and the build pool helps,
    # but a laptop that roams stays out of the pool itself (no `builder` in
    # a host.nix), so nobody else's builds land here.
    tri.enable = true;
    steam = {
      enable = true;
      frame.enable = true;
    };

    services = {
      sshd.enable = true;
      # T3 Code server, linked with the rest of the fleet (myLib/t3code-fleet.nix).
      # Like saturn: the desktop app shares ~/.t3 with its own server off, and
      # reaches this one as a saved connection (t3code-remotes).
      t3code.enable = true;
      # Work's tailnet beside the fleet one; mars is the only host on it.
      work-tailnet = {
        enable = true;
        authKeyReference = "op://Homelab/WorkTailnet/authKey";
        sshHosts = ["mirrodin" "zendikar" "ravnica" "api-staging" "api-sandbox" "api-production"];
      };
      caddy = {
        enable = false;
        domain = "localhost";
        staticFileVolumes = {};
        cacheVolume = "/tmp/b";
      };
      servatrice.enable = false;
    };
  };

  networking.networkmanager.enable = true;
  myNixOS.local-dns.enable = true;
  # Its own hestia daemons (~0.9 GB RSS each at peak) so the cache survives
  # luna being off. aarch64 too: binfmt builds for it here.
  myNixOS.services.hestia-cache.source = {
    x86_64-linux = "local";
    aarch64-linux = "local";
  };

  myNixOS.services.network-probes.enable = true;
  # NetworkManager pulls ModemManager in by default; there is no modem here.
  networking.modemmanager.enable = false;

  # Enable the X11 windowing system.
  services.xserver.enable = true;

  services.displayManager.gdm.enable = true;
  services.desktopManager.cosmic.enable = true;

  # Configure keymap in X11
  services.xserver = {
    xkb = {
      variant = "nodeadkeys";
      layout = "dk";
    };
  };

  # Configure console keymap
  console.keyMap = "dk-latin1";

  boot.binfmt.emulatedSystems = ["aarch64-linux"];
  nix.settings = let
    caches = ["https://cache.nixos.org/" "http://192.168.0.103:5000/" "http://192.168.0.107:5000/"];
  in {
    # this doesnt work when the hosts arent available https://github.com/NixOS/nix/issues/6901
    # should only be using this strategy on the server
    #trusted-substituters = caches;
    #substituters = caches;
    experimental-features = ["nix-command" "flakes"];
    extra-platforms = config.boot.binfmt.emulatedSystems;
  };
  environment.systemPackages = [
  ];

  system.stateVersion = "26.05";
}
