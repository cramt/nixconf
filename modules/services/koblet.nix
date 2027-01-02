{inputs, ...}: {
  flake.nixosModules."services.koblet" = {
    config,
    lib,
    pkgs,
    ...
  }: let
    cfg = config.myNixOS.services.koblet;
    system = pkgs.stdenv.hostPlatform.system;
    fenix = inputs.fenix.packages.${system};

    # A starting toolset for jobs, not a sandbox, aimed at embedded work.
    # Mirrors the development bundle where they overlap (fenix rust,
    # gcc-arm-embedded, chipsmith) so a job builds what the desktop builds.
    jobTools = with pkgs; [
      bashInteractive
      coreutils
      git
      # koblet probes for python3 >= 3.11 specifically.
      (python3.withPackages (ps: with ps; [pyserial intelhex]))
      gnumake
      cmake
      ninja
      pkg-config
      (lib.hiPrio gcc)
      usbutils
      file

      # Cortex-M: M0/M0+, M3, M4/M7 with and without FPU, M33.
      (fenix.combine ([
          fenix.stable.rustc
          fenix.stable.cargo
          fenix.stable.rustfmt
          fenix.stable.clippy
          fenix.stable.rust-src
          fenix.stable.llvm-tools
        ]
        ++ map (t: fenix.targets.${t}.stable.rust-std) [
          "thumbv6m-none-eabi"
          "thumbv7m-none-eabi"
          "thumbv7em-none-eabi"
          "thumbv7em-none-eabihf"
          "thumbv8m.main-none-eabihf"
        ]))
      cargo-binutils
      cargo-generate
      flip-link

      # C side: arm-none-eabi-{gcc,gdb,objcopy} + newlib.
      gcc-arm-embedded
      srecord

      # Flashing and debugging.
      probe-rs-tools
      stlink
      stm32flash
      dfu-util
      openocd
      openfpgaloader
      inputs.chipsmith.packages.${system}.default
      inputs.chipsmith.packages.${system}.chipsmith-vendor

      # Serial consoles.
      tio
      picocom
    ];
    configFile = "${cfg.stateDir}/.config/koblet/config.json";
    bin = "${cfg.stateDir}/bin/koblet";
    # Shown at enrollment as "plain boxes" until koblet can reach its own user
    # manager: it runs boxfsd as a `systemctl --user` unit, and a system
    # service doesn't inherit the address of that bus.
    run = pkgs.writeShellScript "koblet-run" ''
      export XDG_RUNTIME_DIR="/run/user/$(id -u)"
      # Lingering starts user@ in parallel with us at boot; koblet only probes
      # for it once, at startup.
      for _ in $(seq 30); do
        [ -S "$XDG_RUNTIME_DIR/bus" ] && break
        sleep 1
      done
      exec "${bin}" run
    '';
    # Only koblet-linux-x86_64 is published as of 2026-10-24; aarch64 404s.
    url = "${cfg.server}/runner/dist/koblet-linux-${pkgs.stdenv.hostPlatform.uname.processor}";

    # Kobl ships one rolling binary, so pinning it in the store would just mean
    # chasing a hash. Instead every start pulls the latest one, then koblet keeps
    # itself current from there. A failed fetch (network not up yet) falls back
    # to whatever we already have rather than keeping the runner down.
    prestart = pkgs.writeShellApplication {
      name = "koblet-prestart";
      runtimeInputs = with pkgs; [coreutils curl];
      text = ''
        mkdir -p "${cfg.stateDir}/bin"
        tmp=$(mktemp "${bin}.XXXXXX")
        trap 'rm -f "$tmp"' EXIT

        # Capped under the unit's 90s start timeout, which this runs inside:
        # a stalled fetch would otherwise get the whole start killed instead
        # of falling back. The 29 MB binary takes ~1s from luna.
        if curl --fail --silent --show-error --connect-timeout 10 --max-time 60 "${url}" -o "$tmp" \
          && expected=$(curl --fail --silent --show-error --connect-timeout 10 --max-time 15 "${url}.sha256") \
          && actual=$(sha256sum "$tmp") \
          && [ "''${actual%% *}" = "''${expected%% *}" ]; then
          chmod 0755 "$tmp"
          mv "$tmp" "${bin}"
        elif [ -x "${bin}" ]; then
          echo "koblet fetch failed, running the existing binary" >&2
        else
          echo "koblet fetch failed and nothing is installed yet" >&2
          exit 1
        fi

        # The code is one-time: it buys config.json, which is the real credential.
        if [ ! -e "${configFile}" ]; then
          "${bin}" enroll --server "${cfg.server}" \
            "$(cat ${config.myNixOS.secrets.koblEnrollCode.path})"
        fi
      '';
    };
  in {
    options.myNixOS.services.koblet = {
      enable = lib.mkEnableOption "myNixOS.services.koblet (Kobl host runner)";
      server = lib.mkOption {
        type = lib.types.str;
        default = "https://bearcove.kobl.it";
      };
      stateDir = lib.mkOption {
        type = lib.types.str;
        default = "/var/lib/koblet";
        description = "koblet's home: the self-updating binary, its credential, and whatever jobs leave behind.";
      };
      enrollCode = lib.mkOption {
        type = lib.types.str;
        default = "op://Homelab/Kobl/enrollCode";
        description = "1Password reference to a one-time code from Kobl → Settings → Hosts. Only read while the host is not enrolled yet.";
      };
    };

    config = lib.mkIf cfg.enable {
      # koblet is a generic glibc binary.
      programs.nix-ld.enable = true;

      myNixOS.secrets.koblEnrollCode = {
        reference = cfg.enrollCode;
        owner = "koblet";
        group = "koblet";
        mode = "0400";
        services = ["koblet"];
      };

      users.groups.koblet = {};
      users.groups.plugdev = {};
      users.users.koblet = {
        isSystemUser = true;
        group = "koblet";
        home = cfg.stateDir;
        # koblet reads the job environment from `$SHELL -l -i`, which nologin can't serve.
        shell = pkgs.bashInteractive;
        # Boxes: a user manager for boxfsd, and subuids for rootless podman.
        linger = true;
        autoSubUidGidRange = true;
        # The user's profile rather than the unit's path: koblet takes the job
        # environment from `$SHELL -l -i`, and boxfsd runs under the user
        # manager, and both see /etc/profiles/per-user/koblet but neither sees
        # the unit's PATH.
        packages = jobTools;
        # STM32 flashing: plugdev for the ST-Link / DFU USB devices (see the
        # 0483 rule in bundles/nixos-general.nix), dialout for the ST-Link's VCP.
        extraGroups = ["plugdev" "dialout"];
      };

      virtualisation.podman.enable = true;
      # boxfs mounts each box's root over FUSE, which needs the setuid fusermount3.
      programs.fuse = {
        enable = true;
        # So a box's own (subuid) users reach the files of the boxfs mount koblet owns.
        userAllowOther = true;
      };

      systemd.tmpfiles.rules = ["d ${cfg.stateDir} 0700 koblet koblet -"];

      systemd.services.koblet = {
        description = "Kobl host runner";
        wantedBy = ["multi-user.target"];
        wants = ["network-online.target"];
        after = ["network-online.target"];

        path = config.users.users.koblet.packages ++ [config.virtualisation.podman.package pkgs.fuse3 "/run/wrappers"];

        environment = {
          HOME = cfg.stateDir;
          XDG_CONFIG_HOME = "${cfg.stateDir}/.config";
          SHELL = lib.getExe pkgs.bashInteractive;
        };

        # koblet only checks whether this host can run boxes once, at startup.
        restartTriggers = [config.environment.etc."fuse.conf".text];

        unitConfig.RequiresMountsFor = [cfg.stateDir];

        serviceConfig = {
          User = "koblet";
          Group = "koblet";
          ExecStartPre = lib.getExe prestart;
          ExecStart = run;
          Restart = "always";
          RestartSec = 5;
          UMask = "0077";
        };
      };
    };
  };
}
