{ inputs, ... }: let
  secrets = import ../../myLib/secrets.nix;
  # Per user: op-secrets renders one file per secret, and each user's copy has to be
  # theirs, since Hyperbox refuses a client file anyone else can read.
  googleEnvSecret = user: "hyperboxGoogleEnv-${user}";
  mcpKeySecret = user: "hyperboxMcpKey-${user}";
  # Where the headless setup GUI's stand-in xdg-open leaves the consent page URL for
  # hyperbox-remote-setup to pick up over ssh.
  setupUrlFile = ''"$XDG_RUNTIME_DIR/hyperbox-setup-url"'';
in {
  # The Nix build carries no Google OAuth client (upstream keeps its secret out of the
  # public flake, nix/package.nix), so Google sign-in and Calendar fail without one
  # until it's given its own: a "Desktop app" client in GCP project
  # lateral-booking-518310-e5, in Testing with alex.cramt@gmail.com as test user.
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
        home.packages = [hyperbox];
        home.file.".hyperbox/google.env".source =
          config.lib.file.mkOutOfStoreSymlink "${secrets.dir}/${googleEnvSecret config.home.username}";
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
            ExecStart = "${keyringStart}";
            Restart = "on-failure";
          };
          Install.WantedBy = ["default.target"];
        };
        systemd.user.services.hyperbox = {
          Unit = {
            Description = "Hyperbox, headless, for agents' MCP";
            Requires = ["hyperbox-keyring.service"];
            After = ["hyperbox-keyring.service"];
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
      // lib.mapAttrs' (user: u: lib.nameValuePair (mcpKeySecret user) {
        reference = u.myHomeManager.hyperbox.mcp.key;
        owner = user;
        mode = "0600";
      }) (hmUsers (h: (h.enable or false) && (h.mcp.enable or false)));
  };
}
