# SSH — NixOS agent config + HM client with 1Password
{ ... }:
let
  site = import ../../myLib/site.nix;
  # Discovered like modules/flake/phones.nix does.
  phoneNames = let dir = builtins.readDir ../../phones;
  in builtins.filter (n: dir.${n} == "directory") (builtins.attrNames dir);
in {
  flake.nixosModules."features.ssh" = { config, lib, ... }: let
    users = config.myNixOS.home-users;
    keys = import ../../myLib/keys.nix;
    # Private keys on disk for every user, from 1Password through op-secrets,
    # for what the 1Password agent can't do. Each is a file attachment, not a
    # field: op strips a field's trailing newline and OpenSSH then won't load
    # the key.
    onDiskKeys = {
      # The post-quantum key: the agent can't hold ML-DSA keys. Host * pins it
      # (below), so it's what ssh logs in with everywhere but github.com.
      id_mldsa44_ed25519 = {
        secret = "pqSshKey";
        reference = "op://Homelab/SSH Key - PQ/id_mldsa44_ed25519";
        public = keys.pq;
      };
      # github.com's only key (the hm side below), so every host, headless
      # ones included, pushes with the same one without the agent.
      id_github = {
        secret = "githubSshKey";
        reference = "op://Homelab/SSH Key - GitHub/id_github";
        public = keys.github;
      };
    };
    secretName = user: key: "${key.secret}-${user}";
  in {
    options.myNixOS.ssh.enable = lib.mkEnableOption "myNixOS.ssh";
    config = lib.mkIf config.myNixOS.ssh.enable (lib.mkMerge [
      {programs.ssh.startAgent = false;}
      (lib.mkIf config.myNixOS.bundles.users.enable {
        myNixOS.secrets = lib.listToAttrs (lib.concatLists (lib.mapAttrsToList (user: _:
          map (key:
            lib.nameValuePair (secretName user key) {
              inherit (key) reference;
              owner = user;
              mode = "0600";
            })
          (lib.attrValues onDiskKeys))
        users));
        home-manager.users = lib.mapAttrs (user: _: hm: {
          home.file = lib.concatMapAttrs (file: key: {
            ".ssh/${file}".source =
              hm.config.lib.file.mkOutOfStoreSymlink config.myNixOS.secrets.${secretName user key}.path;
            ".ssh/${file}.pub".text = key.public + "\n";
          })
          onDiskKeys;
          # IdentitiesOnly, or the 1Password agent's key goes first and GitHub
          # takes whichever key it sees first.
          programs.ssh.settings."github.com" = {
            IdentityFile = "~/.ssh/id_github";
            IdentitiesOnly = true;
          };
          # The PQ key and nothing else: otherwise gpg-agent's ssh key and any
          # stray ~/.ssh/id_* go first, and the agent's refusal to sign without
          # a pinentry shows up as "signing failed" on every login.
          programs.ssh.settings."*" = {
            IdentityFile = "~/.ssh/id_mldsa44_ed25519";
            IdentitiesOnly = true;
          };
        })
        users;
      })
    ]);
  };

  hmModules.features.ssh = { config, lib, pkgs, ... }:
  let
    sshTargets = {
      luna = "-t cramt@luna.${site.tailnet_domain} -A";
      remote_luna = "-t cramt@${site.ip} -p 2269 -A";
    };
    sshTargetPackages = builtins.mapAttrs (name: value: pkgs.writeScriptBin "ssh_${name}" "ssh ${value}") sshTargets;
    sshTargetDesktops =
      builtins.mapAttrs
      (name: value:
        pkgs.makeDesktopItem {
          name = "ssh-${name}";
          desktopName = "ssh ${name}";
          exec = "${pkgs.ghostty}/bin/ghostty -e ${pkgs.zsh}/bin/zsh -c ${value}/bin/ssh_${name}";
        })
      sshTargetPackages;
  in {
    options.myHomeManager.ssh = {
      enable = lib.mkEnableOption "myHomeManager.ssh";
      desktopEntries = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Install a launcher per ssh target that opens it in ghostty. Pointless
          on a headless host, and it makes ghostty part of the closure.
        '';
      };
      use1Password = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Whether to run the 1Password desktop app and its agent (writes the
          1Password agent.toml and autostarts the app), which git's
          op-ssh-sign signs commits through. ssh itself never uses the agent:
          it logs in with the on-disk PQ key (the nixos side above). Disable
          on headless hosts where 1Password is not installed.
        '';
      };
    };
    config = lib.mkIf config.myHomeManager.ssh.enable (lib.mkMerge [
      {
        programs.ssh = {
          enable = true;
          enableDefaultConfig = false;
          settings = {
            "*" = {
              ControlPath = "~/.ssh/control-%C";
            };
            # Named Host aliases so plain `ssh luna` etc. resolve.
            "luna" = {
              HostName = "luna.${site.tailnet_domain}";
              User = "cramt";
              ForwardAgent = true;
            };
            # Same box over WAN (matches the remote_luna helper: public IP, port 2269).
            "luna-remote" = {
              HostName = site.ip;
              Port = 2269;
              User = "cramt";
              ForwardAgent = true;
            };
          }
          # Phones only have root (Arcanix's sshd, no home users), so plain
          # `ssh phobos` would otherwise try cramt and get publickey-denied.
          // lib.genAttrs phoneNames (name: {
            HostName = "${name}.${site.tailnet_domain}";
            User = "root";
          });
        };
        home.packages =
          builtins.attrValues sshTargetPackages
          ++ lib.optionals config.myHomeManager.ssh.desktopEntries (builtins.attrValues sshTargetDesktops);
      }
      (lib.mkIf config.myHomeManager.ssh.use1Password {
        xdg.configFile."1Password/ssh/agent.toml" = {
          text = ''
            [[ssh-keys]]
            item = "SSH Key - Personal"
          '';
        };

        # A unit, not an XDG autostart entry: 1Password exits on its own when
        # inotify sees its store dir change, and nix-optimise's hardlinking
        # (which catches up right after boot) counts. A one-shot autostart then
        # left the agent dead and every ssh, deploy probes included, keyless.
        # The system profile path, so a switch that bumps 1Password restarts
        # onto the new build instead of the stale one.
        systemd.user.services.onepassword = {
          Unit = {
            Description = "1Password (desktop app and SSH agent)";
            PartOf = ["graphical-session.target"];
            After = ["graphical-session.target"];
            # Five quick exits (a burst of store changes) would otherwise
            # hit the default start limit and leave ssh keyless until a relogin.
            StartLimitIntervalSec = 0;
          };
          Service = {
            ExecStart = "/run/current-system/sw/bin/1password --silent";
            Restart = "always";
            RestartSec = 2;
            RestartSteps = 5;
            RestartMaxDelaySec = "30s";
          };
          Install.WantedBy = ["graphical-session.target"];
        };

        # On poweroff/reboot the session scope (the compositor) stops before
        # user@.service, so onepassword.service's stop always comes too late:
        # 1Password loses its Wayland socket first, exits 1 without its own
        # shutdown path, and the next start pops "1Password quit unexpectedly".
        # No unit ordering can get ahead of the scope, so hold a logind delay
        # lock and SIGTERM it (a clean exit 0) on PrepareForShutdown instead.
        systemd.user.services.onepassword-quit-before-shutdown = let
          watch = pkgs.writeShellApplication {
            name = "onepassword-quit-before-shutdown";
            runtimeInputs = [pkgs.bash pkgs.glib.bin pkgs.systemd pkgs.gnugrep];
            text = ''
              # A coproc, not a pipeline: a pipeline would also wait on gdbus,
              # which only notices grep is gone on its next signal.
              wait_for() {
                coproc MON { exec gdbus monitor --system --dest org.freedesktop.login1 --object-path /org/freedesktop/login1; }
                local pid=$MON_PID
                grep -q -m1 -F "PrepareForShutdown ($1" <&"''${MON[0]}"
                kill "$pid" 2>/dev/null || true
              }
              export -f wait_for
              while true; do
                systemd-inhibit --what=shutdown --mode=delay --who=1Password \
                  --why="Quit 1Password before the compositor goes" \
                  bash -c 'wait_for true && systemctl --user stop onepassword.service'
                # Lock released, shutdown proceeds. Only a cancelled one gets here.
                wait_for false
                systemctl --user start onepassword.service
              done
            '';
          };
        in {
          Unit = {
            Description = "Stop 1Password cleanly before shutdown tears down the session";
            PartOf = ["graphical-session.target"];
            After = ["graphical-session.target"];
          };
          Service = {
            ExecStart = lib.getExe watch;
            Restart = "on-failure";
          };
          Install.WantedBy = ["graphical-session.target"];
        };
      })
    ]);
  };
}
