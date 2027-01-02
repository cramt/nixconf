{
  inputs,
  config,
  pkgs,
  lib,
  ...
}: let
  t3UserdataSsd = "/home/cramt/.local/state/t3code-userdata";
  homeCachesOnPool = [".gradle" ".cargo" ".local/share/pnpm" ".cache/pnpm"];
in {
  imports = [
    inputs.disko.nixosModules.default
    (import ./disko.nix {device = "/dev/disk/by-id/ata-Samsung_SSD_850_EVO_250GB_S2R4NB0J105220R";})
  ];

  # Kernel modules, microcode, firmware and DHCP come from the report
  # (`just facter luna` to retake it).
  hardware.facter.reportPath = ./facter.json;
  # "powersave" pins every core at 800 MHz: luna's i7-4770K has no HWP, so
  # intel_pstate runs passive and powersave is the generic min-clock governor.
  # That's ~3x slower builds, and deliberate: luna's cooler can't hold load.
  # On schedutil (Dec 9-28) it hit the 100C Tjmax every day, and the btrfs
  # write-time corruptions, rustc/LLVM segfaults and the Dec 28 hard lockup
  # all landed at 97-100C. The 3 GHz cap below wasn't enough in real use
  # (still 97C peaks, 14% of the time >=90C). See docs/luna-overheating.md.
  # Back to schedutil only once the cooler is fixed (clean/repaste/fan) AND
  # an hour+ rebuild loop on schedutil stays under ~80C.
  powerManagement.cpuFreqGovernor = "powersave";
  # Inert under powersave; kept so flipping back to schedutil isn't uncapped.
  powerManagement.cpufreq.max = 3000000;

  boot = {
    loader.systemd-boot.enable = true;
    loader.efi.canTouchEfiVariables = true;
    # luna corrupted /pool three times in Dec 2026 (btrfs write-time tree
    # checker: data ref root 256 -> 0, a single cleared bit) and segfaulted
    # rustc/LLVM on every core. Non-ECC DDR3 can't tell us it flipped, so keep
    # a full memory test one reboot away.
    loader.systemd-boot.memtest86.enable = true;
  };

  # MCEs (CPU cache/bus errors) land in rasdaemon's database instead of
  # scrolling out of the kernel log. The B85/Haswell desktop has no EDAC for
  # its non-ECC DIMMs, so DRAM bit flips still won't show here.
  hardware.rasdaemon.enable = true;

  # The primary server, and the Dec 28 hard lockup sat dead for half an hour
  # (11:39 to 12:08) until a power cycle. No neverSleep: a tower with nothing that would suspend it.
  myNixOS.unattended = {
    enable = true;
    watchdog = "iTCO_wdt";
  };

  # luna hung on 2026-12-29 17:07 with MemAvailable at 1 GB and load 37 (agent
  # builds: one `tri build` alone held 7.4 GB), journal cut off mid-line, no
  # oops: with no swap at all the kernel thrashes page cache instead of
  # killing anything. zram gives it room to breathe, and oomd kills the
  # hungriest cgroup (an agent's or a build's, not a service's) once memory
  # pressure stays high, before the box locks up.
  zramSwap = {
    enable = true;
    memoryPercent = 50;
  };
  systemd.oomd = {
    enableUserSlices = true;
    enableRootSlice = true;
  };
  systemd.services.nix-daemon.serviceConfig.ManagedOOMMemoryPressure = "kill";

  security.polkit.enable = true;

  # T3 Code checks out git worktrees under ~/.t3, each carrying a multi-GB Rust
  # `target/` (one Windows cross-compile target alone hit 67G) — that filled
  # luna's 228G root. Relocate the bytes to /pool (5.3T) with a bind mount, NOT
  # a symlink: Claude Code keys its session transcripts (~/.claude/projects/<enc>)
  # by the *realpath* of the agent's cwd, and a symlink would resolve ~/.t3 →
  # /pool, changing that key and orphaning every existing agent's history. A bind
  # mount is transparent to realpath, so ~/.t3 stays canonical while the data
  # lives on /pool/t3code.
  fileSystems."/home/cramt/.t3" = {
    device = "/pool/t3code";
    fsType = "none";
    options = ["bind"];
    depends = ["/pool"];
  };

  # ...but the server's database stays on the SSD. On /pool (a 7200rpm HDD,
  # btrfs CoW, shared with cargo builds) statev2.sqlite saw 25s average / 148s
  # worst thread-snapshot reads under ~50% IO pressure, so phones sat on
  # "Syncing messages" and gave up before the read finished. Mounted only once
  # the migration copied the DB in: activating over a live server would split
  # its writes from what the next start reads, and mounting an empty dir would
  # boot a blank install. Migration: `t3code-userdata-to-ssd`.
  # Package caches that only need bulk, not latency, live on /pool like
  # ~/.t3. They were ~13G of the SSD that /nix/store has to share. pnpm's
  # store also has to sit on the same filesystem as the projects (in
  # /pool/dev) to hardlink into node_modules instead of copying. Each mounts
  # only once its copy exists (`luna-home-caches-to-pool`), since mounting an
  # empty dir over a full one hides it.
  systemd.mounts = map (dir: {
    what = "/pool/home-caches/${dir}";
    where = "/home/cramt/${dir}";
    type = "none";
    options = "bind";
    after = ["pool.mount"];
    requires = ["pool.mount"];
    wantedBy = ["local-fs.target"];
    unitConfig.ConditionPathExists = "/pool/home-caches/${dir}/.migrated";
  }) homeCachesOnPool ++ [
    {
      what = t3UserdataSsd;
      where = "/home/cramt/.t3/userdata";
      type = "none";
      options = "bind";
      requires = ["home-cramt-.t3.mount"];
      after = ["home-cramt-.t3.mount"];
      wantedBy = ["local-fs.target"];
      unitConfig.ConditionPathExists = "${t3UserdataSsd}/statev2.sqlite";
    }
  ];
  environment.systemPackages = [
    pkgs.ghostty.terminfo
    # Copies each of homeCachesOnPool to /pool/home-caches and marks it, so
    # its bind mount starts. Run once as root, then `systemctl start local-fs.target`.
    (pkgs.writeShellApplication {
      name = "luna-home-caches-to-pool";
      runtimeInputs = [pkgs.rsync pkgs.coreutils];
      text = ''
        for dir in ${lib.escapeShellArgs homeCachesOnPool}; do
          src=/home/cramt/$dir dst=/pool/home-caches/$dir
          [ -e "$dst/.migrated" ] && continue
          mkdir -p "$dst" "$src"
          rsync -aHX --delete "$src/" "$dst/"
          # The SSD copy would sit hidden under the mount, still taking space.
          find "$src" -mindepth 1 -delete
          chown cramt:users "$dst"
          touch "$dst/.migrated"
        done
      '';
    })
    (pkgs.writeShellApplication {
      name = "t3code-userdata-to-ssd";
      runtimeInputs = [pkgs.coreutils pkgs.rsync pkgs.util-linux pkgs.systemd];
      text = ''
        # Run it outside t3code's cgroup, or stopping the server kills it:
        #   sudo systemd-run --unit=t3code-userdata-migrate -p Type=oneshot t3code-userdata-to-ssd
        [ "$(id -u)" = 0 ] || { echo "run as root (see comment in nixconf)" >&2; exit 1; }
        src=/home/cramt/.t3/userdata dst=${t3UserdataSsd}
        if mountpoint -q "$src"; then echo "already on the SSD"; exit 0; fi
        systemctl --user -M cramt@ stop t3code
        # Copy beside, then rename: the mount's condition file only appears once complete.
        rsync -aHAX --delete --info=progress2 "$src/" "$dst.partial/"
        rm -rf "$dst"
        mv "$dst.partial" "$dst"
        systemctl start home-cramt-.t3-userdata.mount
        mountpoint -q "$src"
        systemctl --user -M cramt@ start t3code
        echo "done; the HDD copy stays under /pool/t3code/userdata until you delete it"
      '';
    })
  ];

  # Stock (vanilla mainline) kernel, not zen or another patch set: zen's patches
  # panicked every boot on 7.3.4-zen1 (a duplicated worker->task deref in
  # workqueue.c, https://github.com/zen-kernel/zen-kernel/issues/425) and took
  # down every zen host at once. Vanilla is what upstream and Hydra test, and
  # zen bought nothing we ever measured. _latest rather than the LTS default so
  # the fleet stays on one kernel line (ganymede needs >= 7.3 for its hid driver).
  boot.kernelPackages = pkgs.linuxPackages_latest;

  programs.hyprland = {
    enable = false;
    withUWSM = false;
  };

  myNixOS = {
    # Agents act as the bot by default; cramt is there for anything that has to
    # be done as Alex (`gh auth switch`, or pinned in T3 Code's settings).
    gh-accounts = {
      enable = true;
      active = {
        login = "solemn-simulacrum";
        tokenReference = "op://Homelab/GitHub/solemnSimulacrumToken";
      };
      others.cramt = "op://Homelab/GitHub/cramtToken";
    };
    services.m365-copilot-proxy = {
      enable = true;
      # pi on M365 with image gen, as a T3 provider any thread can delegate to.
      pi.user = "cramt";
    };
    gnupg.enable = true;
    nvidia.enable = true;
    docker = {
      enable = true;
      httpPort = 2375;
    };
    bundles.general.enable = true;
    bundles.general.stylixAsset = ../../media/artemis2_1.jpg;
    bundles.users.enable = true;

    services = {
      # progress-engine's insight batches on spare Claude quota, as a T3 Code task.
      insight-driver.enable = true;
      # Merges upstream T3 Code into the fork whenever upstream moves.
      t3code-fork-sync.enable = true;
      # T3 Code server: offload coding-agent work to luna from the mars/saturn
      # desktop app. Runs as cramt so agents get git/ssh + the agent CLIs
      # (dev bundle). Alex's tailnet machines are signed in by tailnet
      # identity (myLib/t3code-fleet.nix); anything else pairs from Settings.
      t3code = {
        enable = true;
        user = "cramt";
        subdomain = "t3";
        # <port>.t3.<domain> for "open in system browser" on a preview.
        portsSubdomain = "t3";
        # Headless: no 1Password agent here, so agents need the key on disk.
        onDiskSshKey.enable = true;
        # Agents can `just deploy luna` (the Justfile moves the run out of
        # the t3code unit, which the activation may restart).
        selfDeploy.enable = true;
        # Multiplayer sender names, and the server car mode's phone talks to.
        fork = true;
      };
      # Agents capped below what the media stack and the pool need. Measured
      # 2027-01-02: system.slice holds ~2.5G anon steady without nix-daemon,
      # the t3code server peaks at 1.9G, and whisper/hestia/grafana at ~1G
      # each (bazarr's 9.2G memory.peak is mostly page cache, 0.45G anon).
      agent-limits = {
        enable = true;
        reserve.systemMiB = 8192;
      };
      nixarr.enable = true;
      # Kobl host runner. Home on /pool: jobs clone repos and build in there.
      koblet = {
        enable = true;
        stateDir = "/pool/koblet";
      };
      # Passkey portal for the owner-only vhosts (caddy serviceMap forward-auth).
      authelia = {
        enable = true;
        # Plaintext lives in op://Homelab/Authelia/password; only needed to
        # enroll a passkey on a new device.
        user.hashedPassword = "$argon2id$v=19$m=65536,t=3,p=4$fT170oQb3iDhmNYoqCpTZA$80k++XmJ8d5NRibh16c7CZXOwTHnemn3IZDIoFj2SS0";
      };
      recyclarr.enable = true;
      # Fleet metrics land here: luna is the always-on host, and the agents
      # push to it over the tailnet.
      metrics.server = {
        enable = true;
        # 200GB of TSDB has no business on the 228G root SSD, and /pool is
        # where every other data-heavy service on this box already lives.
        dataDir = "/pool/prometheus";
        dataDirDepends = ["/pool"];
      };
      # Fleet traces, read through grafana; their span metrics go into the
      # prometheus above. Same disk reasoning as the TSDB.
      otel.tempo = {
        enable = true;
        dataDir = "/pool/tempo";
      };
      metrics.textfiles.insight-driver = "${config.myNixOS.services.insight-driver.stateDir}/metrics.prom";
      # Dashboards over the above at grafana.<domain>, behind the passkey.
      grafana.enable = true;
      # Prometheus alerts as Discord DMs from yelliv.
      alerts.enable = true;
      caddy = {
        enable = true;
        cacheVolume = "/pool/configs/caddy-cache";
        staticFileVolumes = {};
      };
      # cramt's Claude pool at cliproxy.<domain>: panel behind the passkey, /v1
      # behind the shared API key. Every host's `claude` points here.
      cli-proxy-api.enable = true;
      # Speech-to-text on the 1660: Bazarr's fallback when no provider has
      # subtitles that match a dub.
      whisper.subtitles.enable = true;
      # Text-to-speech on the same card: T3 Code's spoken replies and calls.
      kokoro.enable = true;
      postgres = {
        dataDir = "/pool/pgsql";
      };
      terraform_remote_backend.enable = true;
      servatrice.enable = true;
      sshd.enable = true;
    };
  };

  networking.networkmanager.enable = true;
  myNixOS.ingress-shaping.enable = true;
  myNixOS.local-dns.enable = true;
  myNixOS.services.network-probes.enable = true;

  networking.interfaces.enp3s0.wakeOnLan = {
    policy = ["magic"];
    enable = true;
  };

  programs.nix-ld.enable = true;

  # Configure keymap in X11
  # The T3 Code server's own settings (myNixOS.services.t3code above is the
  # fleet wiring: port, vhost, secrets).
  services.t3code = {
    # Device panel + agent access, tools from the store. No Android SDK
    # here, so its sources are remote ones: SSH device hosts, EAS, Simlock.
    devices = {
      enable = true;
      simlock.enable = true;
    };
    # codex ships enabled in t3code, but there's no codex CLI to run.
    providers.codex = false;
    # Dictation for every client paired to luna, on the 1660 over Vulkan
    # (about 2s per 11s of speech, against 9s on the CPU). Pinned from the
    # store so a fresh ~/.t3 doesn't sit on a 700 MB download first.
    speech.model = "handy-computer/parakeet-unified-en-0.6b-gguf";
    # M365 Copilot's GPT and Claude models, through Claude Code against
    # the cli-proxy-api pool, which routes the m365/ prefix to the proxy.
    # [1m] is the proxy's real window (its /v1/models says 1M); Claude
    # Code strips it before the request, and without it assumes 200k for
    # a model it doesn't know and compacts there.
    customModels.claudeAgent =
      map (model: {
        slug = "m365/${model}[1m]";
        name = "${model} (M365)";
      })
      config.myNixOS.services.m365-copilot-proxy.models;
  };

  services.xserver = {
    xkb = {
      variant = "nodeadkeys";
      layout = "dk";
    };
  };

  # Configure console keymap
  console.keyMap = "dk-latin1";

  # `just on=luna deploy` builds the whole fleet here, eros's aarch64 bits included.
  boot.binfmt.emulatedSystems = ["aarch64-linux"];

  nix.settings = let
    caches = ["https://cache.nixos.org/" "http://192.168.0.107:5000/" "http://192.168.0.106:5000/"];
  in {
    # this doesnt work when the hosts arent available https://github.com/NixOS/nix/issues/6901
    # should only be using this strategy on the server
    # trusted-substituters = caches;
    # substituters = caches;
    experimental-features = ["nix-command" "flakes"];
    extra-platforms = config.boot.binfmt.emulatedSystems;
    # Build scratch off the 228G root: defenestrate's Windows ISO build alone
    # needs ~25G, and a failed one leaves / full for everything else.
    build-dir = "/pool/nix-build";
  };
  # Otherwise a late /pool mount sends builds to the bare mountpoint on /.
  systemd.services.nix-daemon.unitConfig.RequiresMountsFor = ["/pool"];

  # Some programs need SUID wrappers, can be configured further or are
  # started in user sessions.
  # programs.mtr.enable = true;
  # programs.gnupg.agent = {
  #   enable = true;
  #   enableSSHSupport = true;
  # };

  # The btrfs migration left /pool, /pool/media/.state and .state/nixarr owned
  # by cramt while the service directories beneath them are root- or
  # service-owned. systemd-tmpfiles refuses to descend such a transition and
  # skips the rule while still exiting 0, so every nixarr rule under those
  # paths was silently ignored. Services predating the migration kept working
  # only because their directories already existed. nixarr documents this: a
  # stateDir whose parents are not root-owned is unsupported.
  #
  # `z` rather than `Z` -- adjust these three directories alone, never
  # recursing through the ~4TB of media beneath them.
  systemd.tmpfiles.rules = [
    "z /pool 0755 root root - -"
    "z /pool/media/.state 0755 root root - -"
    "z /pool/media/.state/nixarr 0755 root root - -"
    # Vivado (via gitlab:doronbehar/nix-xilinx) is tens of GB; keep it off root.
    "d /pool/Xilinx 0755 cramt users - -"
    "d /pool/nix-build 0755 root root - -"
  ];

  # /tmp is on the 228G root SSD that also holds /nix/store, and agent
  # sessions leave cargo target dirs there (42G on 2026-12-12, most of it
  # untouched for days). With the root that full, the daemon's min-free GC
  # fired in the middle of a build and wedged it. systemd's own tmp.conf ages
  # /tmp at 10 days and luna rarely reboots; for the same path tmpfiles takes
  # the file that sorts first, so this one wins. Age counts each file's last
  # access, so a session's scratch in use is kept.
  systemd.tmpfiles.settings."00-luna-tmp"."/tmp".q = {
    mode = "1777";
    user = "root";
    group = "root";
    age = "3d";
  };
  # Claude Code's per-session scratch (/tmp/claude-1000/<project>/<session>)
  # is dead once its session ends, but the unattended runner's batches each
  # leave a 1-8G cargo target there, ~7G a day (26G on 2026-12-21). The /tmp
  # rule above ages by the newest of atime, mtime and ctime, so any agent
  # grepping through old scratch resets its clock. A path with its own line is
  # skipped by /tmp's sweep, so this one ages these by mtime alone, at a day:
  # batch sessions last hours, and a long interactive one only loses scratch
  # it hasn't written to since yesterday.
  systemd.tmpfiles.settings."00-luna-tmp"."/tmp/claude-1000".e = {
    age = "m:1d";
  };

  # List services that you want to enable:

  # Enable the OpenSSH daemon.
  # services.openssh.enable = true;

  # Open ports in the firewall.
  networking.firewall.allowedTCPPorts = [8080]; # tmp

  # luna's root is a 250G SSD that holds the store, docker and a 2G+ t3code
  # sqlite; journald's default (10% of the fs) let it reach 3.9G while the
  # disk sat at 98%.
  services.journald.settings.Journal.SystemMaxUse = "1G";
  # The same SSD (a Samsung 850 EVO, 85% full) takes every substituted
  # path, and GC frees gigabytes at a time. Untrimmed, the drive cleans up
  # under the next writes: a fleet update (9 GiB unpacked) took ~350 s at
  # 34-88 ms per write, and 57-68 s with a trim first (triskaidekaphile
  # bench update-8 against update-9, 2026-12-11; the first trim released
  # 43 GiB a weekly timer had left). ext4 skips block groups trimmed since,
  # so an hourly run only touches what was freed in the hour.
  services.fstrim.interval = "hourly";
  # networking.firewall.allowedUDPPorts = [ ... ];
  # Or disable the firewall altogether.
  # networking.firewall.enable = false;

  # lg-b4-re first-boot (docs/first-boot.md Phase 1): slopbro/dangbro root the
  # TV over LAN by having it pull an HTTP payload back from this host. Default
  # inbound-deny was silently dropping those requests. LAN-only exposure, no
  # auth on that port while it's listening, but nothing listens on it outside
  # a rooting session. Remove once the B4 is rooted for good.
  # This value determines the NixOS release from which the default
  # settings for stateful data, like file locations and database versions
  # on your system were taken. It‘s perfectly fine and recommended to leave
  # this value at the release version of the first install of this system.
  # Before changing this value read the documentation for this option
  # (e.g. man configuration.nix or on https://nixos.org/nixos/options.html).
  system.stateVersion = "26.05"; # Did you read the comment?
}
