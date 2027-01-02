{ inputs, ... }: let
  secrets = import ../../myLib/secrets.nix;
  # Per user: op-secrets renders one file per secret, and each user's copy has to be
  # theirs, since Hyperbox refuses a client file anyone else can read.
  googleEnvSecret = user: "hyperboxGoogleEnv-${user}";
  mcpKeySecret = user: "hyperboxMcpKey-${user}";
  keyringSecret = user: "hyperboxKeyring-${user}";
  # The keyring's Hyperbox secrets as JSON, {"<account id>": {"<kind>": "<secret>"}}.
  keyringItem = { vault = "Homelab"; item = "Hyperbox keyring"; field = "keyring"; };
  # Where the headless setup GUI's stand-in xdg-open leaves the consent page URL for
  # hyperbox-remote-setup to pick up over ssh.
  setupUrlFile = ''"$XDG_RUNTIME_DIR/hyperbox-setup-url"'';
in {
  # The Nix build carries no Google OAuth client (upstream keeps its secret out of the
  # public flake, nix/package.nix), so Google sign-in and Calendar fail without one
  # until it's given its own: a "Desktop app" client in GCP project
  # lateral-booking-518310-e5, published unverified ("In production" since 2026-12-20: in
  # Testing, Google expires refresh tokens after 7 days). Branding points at cramt.dk.
  # Hyperbox reads it from ~/.hyperbox/google.env (KEY=VALUE lines, mode 600, symlinks
  # followed), which is the 1Password field verbatim.
  hmModules.features.hyperbox = { config, lib, pkgs, ... }: let
    cfg = config.myHomeManager.hyperbox;
    hyperbox = inputs.hyperbox.packages.${pkgs.stdenv.hostPlatform.system}.default;
    hyperboxBin = "${hyperbox}/bin/hyperbox";

    # Hyperbox's MCP server lives inside the running app; `hyperbox mcp` only relays
    # stdio to its agents.sock (and starts it in the background if needed). Keys are
    # made in Settings › AI and stored only as a hash, so the key itself has to come
    # from 1Password. It's still an argument, so it shows in /proc/<pid>/cmdline while
    # the relay runs: upstream has no --key-file or env var. Drop the $(cat) for one
    # once daedlock/hyperbox grows it.
    mcpCommand = pkgs.writeShellScript "hyperbox-mcp" ''
      exec ${hyperboxBin} mcp --key "$(cat ${secrets.dir}/${mcpKeySecret config.home.username})"
    '';

    # gnome-keyring's --unlock creates and opens the login keyring with the password
    # on stdin, and won't with an empty one. The password sits on the same disk as the
    # keyring, so it protects nothing; it only exists because --unlock wants one.
    keyringPasswordFile = "${config.xdg.stateHome}/hyperbox/keyring-password";
    keyringStart = pkgs.writeShellScript "hyperbox-keyring" ''
      set -eu
      f=${keyringPasswordFile}
      if [ ! -s "$f" ]; then
        install -d -m 700 "$(dirname "$f")"
        (umask 077; ${pkgs.openssl}/bin/openssl rand -hex 32 > "$f")
      fi
      exec ${pkgs.gnome-keyring}/bin/gnome-keyring-daemon --foreground --components=secrets --unlock < "$f"
    '';

    # The keyring secrets (IMAP/SMTP app password, Calendar refresh token) are the
    # part of a profile that changes when someone signs in again, so 1Password holds
    # them and every host writes them into its keyring, 1Password winning. The rest of
    # a profile (the accounts and agent rows in its sqlite files) is set up once:
    # writing it from Nix would mean writing Hyperbox's own schema, which it migrates.
    # Hyperbox loads credentials before every connect, so a reseed needs no restart.
    keyringFile = "${secrets.dir}/${keyringSecret config.home.username}";
    secretTool = "${pkgs.libsecret}/bin/secret-tool";
    keyringSeed = pkgs.writeShellApplication {
      name = "hyperbox-keyring-seed";
      runtimeInputs = [pkgs.jq];
      text = ''
        f=${keyringFile}
        jq -r 'to_entries[] | .key as $a | .value | keys[] | [$a, .] | @tsv' "$f" |
          while IFS=$'\t' read -r account kind; do
            # Same attributes as hyperbox-auth's SecretService, so this replaces its item.
            jq -j --arg a "$account" --arg k "$kind" '.[$a][$k]' "$f" |
              ${secretTool} store --label="Hyperbox account $account: $kind" \
                xdg:schema org.hyperbox.Account application hyperbox account "$account" kind "$kind"
          done
      '';
    };
    # After signing in again, the new secrets go up from the host that signed in.
    # op-secrets only renders at boot and deploy, so the hosts named get theirs now.
    secretsPush = pkgs.writeShellApplication {
      name = "hyperbox-secrets-push";
      # No _1password-cli here: the desktop app only talks to the setgid wrapper
      # programs._1password installs (/run/wrappers/bin/op), so it's whichever op is
      # on PATH.
      runtimeInputs = with pkgs; [jq gawk coreutils openssh];
      text = ''
        # The person's op, never op-secrets' read-only service account.
        unset OP_SERVICE_ACCOUNT_TOKEN
        # search prints the attributes only on stderr (libsecret 0.21), so it only
        # names the items here; lookup gives each secret alone on stdout.
        # Secrets only ever go through pipes, never argv. A pair is printed as soon as
        # it's whole: whether the [/N] item headers reach stderr too varies.
        json=$(while IFS=$'\t' read -r account kind; do
          ${secretTool} lookup application hyperbox account "$account" kind "$kind" </dev/null |
            jq -R -s -c --arg a "$account" --arg k "$kind" '{a: $a, k: $k, v: .}'
        done < <(${secretTool} search --all application hyperbox 2>&1 >/dev/null | awk '
          /^attribute\.account = / { a = substr($0, 21) }
          /^attribute\.kind = / { k = substr($0, 18) }
          a != "" && k != "" { print a "\t" k; a = k = "" }' | sort -u) |
          jq -s 'reduce .[] as $s ({}; .[$s.a][$s.k] = $s.v)')
        [ "$json" != "{}" ] || { echo "hyperbox-secrets-push: no Hyperbox secrets in this keyring" >&2; exit 1; }

        vault=${keyringItem.vault} item="${keyringItem.item}" field=${keyringItem.field}
        if op item get "$item" --vault "$vault" --format json >/dev/null 2>&1; then
          op item get "$item" --vault "$vault" --format json |
            jq --arg f "$field" --rawfile v <(printf '%s' "$json") '(.fields[] | select(.label == $f) | .value) = $v' |
            op item edit "$item" --vault "$vault" >/dev/null
        else
          jq -n --arg t "$item" --arg f "$field" --rawfile v <(printf '%s' "$json") \
            '{title: $t, category: "API_CREDENTIAL", fields: [{id: $f, label: $f, type: "CONCEALED", value: $v}]}' |
            op item create --vault "$vault" - >/dev/null
        fi
        echo "pushed $(jq -r '[.[] | keys[]] | join(", ")' <<<"$json") to op://$vault/$item"

        for host in "$@"; do
          ssh "root@$host" systemctl restart op-secrets.service && echo "$host: op-secrets re-rendered"
        done
      '';
    };

    # Signing in and making agent keys need the GUI, which a headless host only shows
    # over waypipe. The consent page has to open on the desktop end: with no portal and
    # no browser here, Qt's openUrlExternally falls back to xdg-open, so this one hands
    # the URL to hyperbox-remote-setup instead.
    setupXdgOpen = pkgs.writeShellScriptBin "xdg-open" ''
      printf '%s\n' "$1" > ${setupUrlFile}
    '';
    setupGui = pkgs.writeShellScriptBin "hyperbox-setup-gui" ''
      set -u
      rm -f ${setupUrlFile}
      # One Hyperbox per profile: a second start would hand off to the offscreen one.
      systemctl --user stop hyperbox.service
      trap 'kill "$gui" 2>/dev/null; wait "$gui"; systemctl --user start hyperbox.service' EXIT HUP INT TERM
      env -u QT_QPA_PLATFORM PATH=${setupXdgOpen}/bin:$PATH ${hyperboxBin} &
      gui=$!
      wait "$gui"
    '';

    remoteSetup = pkgs.writeShellApplication {
      name = "hyperbox-remote-setup";
      runtimeInputs = with pkgs; [openssh waypipe xdg-utils coreutils gnugrep];
      text = ''
        host=''${1:?usage: hyperbox-remote-setup <headless host>}
        tunnels=()
        cleanup() { kill "''${gui:-}" "''${tunnels[@]}" 2>/dev/null || true; }
        trap cleanup EXIT

        waypipe ssh "$host" hyperbox-setup-gui &
        gui=$!
        echo "Hyperbox on $host is opening here. Quit it from its menu when done; $host's service restarts then."

        # Each sign-in listens on a fresh random port on $host's loopback, which the
        # consent page redirects this browser to, so forward that port per sign-in.
        while kill -0 "$gui" 2>/dev/null; do
          url=$(ssh "$host" 'f=${setupUrlFile}; cat "$f" 2>/dev/null && rm -f "$f"' || true)
          if [ -n "$url" ]; then
            port=$(grep -oiE 'redirect_uri=http(%3A|:)(%2F|/){2}127\.0\.0\.1(%3A|:)[0-9]+' <<<"$url" | grep -oE '[0-9]+$' || true)
            if [ -n "$port" ]; then
              ssh -N -o ExitOnForwardFailure=yes -L "$port:127.0.0.1:$port" "$host" &
              tunnels+=($!)
              echo "forwarding sign-in port $port to $host"
            fi
            xdg-open "$url"
          fi
          sleep 2
        done
      '';
    };
  in {
    options.myHomeManager.hyperbox = {
      enable = lib.mkEnableOption "myHomeManager.hyperbox";
      headless.enable = lib.mkEnableOption ''
        Hyperbox running offscreen as a user service, with a gnome-keyring of its own,
        for a host nobody sits at. Sign in and make agent keys from a desktop with
        `hyperbox-remote-setup <host>`
      '';
      mcp.enable = lib.mkEnableOption "Hyperbox's MCP server in Claude Code";
      mcp.key = lib.mkOption {
        type = lib.types.str;
        # luna runs a copy of saturn's profile (its agents.sqlite included), so the
        # two share this key. A host with a profile of its own needs its own.
        default = "op://Homelab/Hyperbox MCP/credential";
        description = "1Password reference to the agent key, made in Settings › AI of the profile this host runs.";
      };
    };
    config = lib.mkIf cfg.enable (lib.mkMerge [
      {
        home.packages = [hyperbox secretsPush];
        home.file.".hyperbox/google.env".source =
          config.lib.file.mkOutOfStoreSymlink "${secrets.dir}/${googleEnvSecret config.home.username}";

        # At login, and whenever op-secrets renders a new value.
        systemd.user.services.hyperbox-keyring-seed = {
          Unit = {
            Description = "Hyperbox's keyring secrets from 1Password";
            ConditionFileNotEmpty = keyringFile;
          } // lib.optionalAttrs cfg.headless.enable {
            Requires = ["hyperbox-keyring.service"];
            After = ["hyperbox-keyring.service"];
          };
          Service = {
            Type = "oneshot";
            ExecStart = lib.getExe keyringSeed;
            # A desktop's keyring comes up with the session, maybe after this.
            Restart = "on-failure";
            RestartSec = 10;
          };
          Install.WantedBy = ["default.target"];
        };
        systemd.user.paths.hyperbox-keyring-seed = {
          Path.PathChanged = keyringFile;
          Install.WantedBy = ["default.target"];
        };
      }
      (lib.mkIf (!cfg.headless.enable) {
        home.packages = [remoteSetup];
      })
      (lib.mkIf cfg.headless.enable {
        # waypipe for the remote end of hyperbox-remote-setup.
        home.packages = [setupGui pkgs.waypipe];
        systemd.user.services.hyperbox-keyring = {
          Unit.Description = "Secret Service keyring for headless Hyperbox";
          Service = {
            # Ready once it owns the Secret Service name, not when it forks: the seed
            # ordered After= this otherwise races the claim and secret-tool fails with
            # "The name is not activatable" (nothing on the session bus activates it).
            Type = "dbus";
            BusName = "org.freedesktop.secrets";
            ExecStart = "${keyringStart}";
            Restart = "on-failure";
          };
          Install.WantedBy = ["default.target"];
        };
        systemd.user.services.hyperbox = {
          Unit = {
            Description = "Hyperbox, headless, for agents' MCP";
            Requires = ["hyperbox-keyring.service"];
            Wants = ["hyperbox-keyring-seed.service"];
            After = ["hyperbox-keyring.service" "hyperbox-keyring-seed.service"];
          };
          Service = {
            ExecStart = "${hyperboxBin} --background";
            Environment = ["QT_QPA_PLATFORM=offscreen"];
            Restart = "on-failure";
          };
          Install.WantedBy = ["default.target"];
        };
      })
      (lib.mkIf cfg.mcp.enable {
        myHomeManager.claude-code.mcpServers.hyperbox = {
          command = "${mcpCommand}";
          args = [];
        };
      })
    ]);
  };

  flake.nixosModules."desktop.hyperbox" = { config, lib, ... }: let
    hmUsers = pred: lib.filterAttrs (_: u: pred (u.myHomeManager.hyperbox or {})) config.home-manager.users;
    perUser = name: reference: users: lib.mapAttrs' (user: _: lib.nameValuePair (name user) {
      inherit reference;
      owner = user;
      mode = "0600";
    }) users;
  in {
    config.myNixOS.secrets =
      perUser googleEnvSecret "op://Homelab/Hyperbox Google OAuth/googleEnv"
        (hmUsers (h: h.enable or false))
      // perUser keyringSecret "op://${keyringItem.vault}/${keyringItem.item}/${keyringItem.field}"
        (hmUsers (h: h.enable or false))
      // lib.mapAttrs' (user: u: lib.nameValuePair (mcpKeySecret user) {
        reference = u.myHomeManager.hyperbox.mcp.key;
        owner = user;
        mode = "0600";
      }) (hmUsers (h: (h.enable or false) && (h.mcp.enable or false)));
  };
}
