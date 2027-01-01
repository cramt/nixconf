# NixOS general bundle — locale, stylix, nix helpers, udev
{ inputs, ... }: {
  flake.nixosModules."bundles.general" = { config, lib, pkgs, ... }:
  let
    cfg = config.myNixOS.bundles.general;
    stylixImage =
      if lib.hasSuffix ".mp4" cfg.stylixAsset
      then let
        stylixAssetFirstFrame = pkgs.runCommand "stylix_asset_first_frame" {} ''
          mkdir -p $out
          ${pkgs.ffmpeg}/bin/ffmpeg -i ${cfg.stylixAsset} -vf "select=eq(n\,0)" $out/output-%03d.png
          mv $out/output-*.png $out/output.png
        '';
      in "${stylixAssetFirstFrame}/output.png"
      else cfg.stylixAsset;
  in {
    options.myNixOS.bundles.general = {
      enable = lib.mkEnableOption "myNixOS.bundles.general";
      stylixAsset = lib.mkOption {
        type = lib.types.path;
      };
    };
    config = lib.mkIf cfg.enable {
      # Every host reports metrics; "which of these do I never use" is only
      # answerable if the sample covers the whole fleet. mkDefault so a host
      # can still opt out.
      myNixOS.services.metrics.exporter.enable = lib.mkDefault true;

      security.pam.services.hyprlock = {};

      # The gnome-keyring login keyring is encrypted with the login password,
      # and pam_gnome_keyring re-encrypts it whenever that password changes --
      # but only if it gets to run. NixOS builds the passwd stack as
      # `password sufficient pam_unix.so`, and `sufficient` short-circuits the
      # rest of the stack on success, so pam_gnome_keyring never fires. Every
      # `passwd` therefore silently orphans the keyring, and gnome-keyring
      # prompts "Unlock Login Keyring" forever after. Demote pam_unix to a
      # control that keeps walking the stack on success so the keyring module
      # behind it gets its turn.
      # Upstream: https://github.com/NixOS/nixpkgs/issues/227043
      # Remove when nixpkgs stops using `sufficient` for the password stack.
      security.pam.services.passwd = lib.mkIf config.services.gnome.gnome-keyring.enable {
        enableGnomeKeyring = true;
        rules.password.unix.control = lib.mkForce "[success=ok default=die]";
      };

      nix.nixPath = ["nixpkgs=${inputs.nixpkgs}"];

      time.timeZone = "Europe/Copenhagen";

      i18n.defaultLocale = "en_GB.UTF-8";

      i18n.extraLocaleSettings = {
        LC_ADDRESS = "da_DK.UTF-8";
        LC_IDENTIFICATION = "da_DK.UTF-8";
        LC_MEASUREMENT = "da_DK.UTF-8";
        LC_MONETARY = "da_DK.UTF-8";
        LC_NAME = "da_DK.UTF-8";
        LC_NUMERIC = "da_DK.UTF-8";
        LC_PAPER = "da_DK.UTF-8";
        LC_TELEPHONE = "da_DK.UTF-8";
        LC_TIME = "en_GB.UTF-8";
      };

      programs.nh = {
        enable = true;
        flake = "/home/cramt/nixconf";
      };

      environment.sessionVariables = {};
      # No adb on cross-built hosts (venus): android-tools' Rust part
      # (adbmdns) links its cargo build scripts with the target gcc, which
      # rejects -m64, and a headless FPGA board never talks to a phone.
      # Nothing upstream yet; add it back once nixpkgs' android-tools cross-builds.
      environment.systemPackages =
        [pkgs.comma]
        ++ lib.optional (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) pkgs.android-tools;
      # trippy needs cap_net_raw for ICMP; this option installs a setcap wrapper
      programs.trippy.enable = true;
      services.upower.enable = true;

      services.udev = {
        extraRules = ''
          ENV{ID_VENDOR_ID}=="6969", ENV{ID_MODEL_ID}=="b00b", MODE="7777"
          SUBSYSTEM=="usb", ATTRS{idVendor}=="2e8a", ATTRS{idProduct}=="0003", MODE="0666"
          ACTION=="add|change", SUBSYSTEM=="usb|tty|hidraw", ATTRS{idVendor}=="16c0", ATTRS{idProduct}=="27dd", MODE="0666", GROUP="plugdev", TAG+="uaccess"
          # Altera USB-Blaster (DE2 onboard), so openFPGALoader can flash without root.
          # uaccess alone only reaches a seated desktop session; plugdev covers
          # headless use over ssh / from agents.
          SUBSYSTEM=="usb", ATTRS{idVendor}=="09fb", ATTRS{idProduct}=="6001", MODE="0660", GROUP="plugdev", TAG+="uaccess"
          # Altera USB-Blaster III: 6022 the standalone cable, 6026 the DE25-Nano's
          # onboard one (an FT4232H, enumerating as "TERASIC DE25-Nano"), for
          # agilex5-re's tools/board/run.sh.
          SUBSYSTEM=="usb", ATTRS{idVendor}=="09fb", ATTRS{idProduct}=="6022|6026", MODE="0660", GROUP="plugdev", TAG+="uaccess"
          # The bench webcam (FULL HD 1080P Webcam, Realtek 0bda:58b0) watching the
          # FPGA boards' LEDs: plugdev like the JTAG cables, so agents and ssh
          # sessions can grab frames without the video group.
          SUBSYSTEM=="video4linux", ATTRS{idVendor}=="0bda", ATTRS{idProduct}=="58b0", MODE="0660", GROUP="plugdev", TAG+="uaccess"
          # Digilent FT2232 JTAG+UART (Zybo PROG UART), for chipsmith/openFPGALoader.
          SUBSYSTEM=="usb", ATTRS{idVendor}=="0403", ATTRS{idProduct}=="6010", MODE="0660", GROUP="plugdev", TAG+="uaccess"
          # Anything from ST: ST-Link probes and the STM32 ROM DFU bootloader. probe-rs-rules
          # below cover the ST-Links with uaccess only, which a headless user never gets.
          SUBSYSTEM=="usb", ATTRS{idVendor}=="0483", MODE="0660", GROUP="plugdev", TAG+="uaccess"
          # Any phone's adb (ff4201) or fastboot (ff4203) interface, matched by class since
          # vendor IDs change between modes, for phones/ (rooting, arcanix-rebuild over adb).
          SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ENV{ID_USB_INTERFACES}=="*:ff4201:*|*:ff4203:*", MODE="0660", GROUP="plugdev", TAG+="uaccess"
        '';
        # Plain rules files, so the build platform's copy is the right one; the
        # flake has no outputs for cross targets like venus's armv7l.
        packages = [inputs.probe-rs-rules.packages.${pkgs.stdenv.buildPlatform.system}.default];
      };

      stylix = {
        # Stylix master against nixos-unstable, so the version mismatch it
        # warns about is the setup, not drift.
        enableReleaseChecks = false;
        polarity = "dark";
        image = stylixImage;
        opacity = {
          terminal = 0.8;
          applications = 0.8;
          desktop = 0.5;
          popups = 0.8;
        };
        cursor = {
          package = pkgs.bibata-cursors;
          name = "Bibata-Modern-Ice";
          size = 32;
        };
        fonts = {
          monospace = {
            # The nerd-fonts build, not pkgs.iosevka: only this one actually
            # ships the "Iosevka Nerd Font" family named just below — plain
            # iosevka registers as "Iosevka", so the name never resolved to
            # the package it was paired with. It's also a prebuilt release
            # zip rather than a source build, which takes nodejs_26 out of
            # every x86 host's closure. That node is patched in
            # overlays/default.nix to skip a sandbox-failing test, making it
            # uncached everywhere, so each host compiled it from source —
            # ~35min, and enough TMPDIR scratch to blow the CI runner's root
            # filesystem and kill the mars job outright.
            package = pkgs.nerd-fonts.iosevka;
            name = "Iosevka Nerd Font";
          };
          sansSerif = {
            package = pkgs.inter.out;
            name = "Open Sans";
          };
          serif = {
            package = pkgs.inter.out;
            name = "Open Sans";
          };
        };
      };

      myNixOS.ssh.enable = true;

      systemd.services.nix-daemon.serviceConfig = {
        Nice = 19;
        IOSchedulingClass = "idle";
      };

      nix.optimise.automatic = true;
    };
  };
}
