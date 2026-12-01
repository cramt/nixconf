# T3 Code desktop app: saved connections to our own servers, so a desktop comes
# up already paired with luna instead of someone pairing it by hand on every
# machine.
#
# The app has no config file, env var or deep link for this. Its connection
# list lives in ~/.t3/userdata/connection-catalog.json, encrypted with Electron
# safeStorage, which on Linux is Chromium's os_crypt "v11": AES-128-CBC, key =
# PBKDF2-SHA1(password from the keyring item for the app's productName, salt
# "saltysalt", 1 iteration), IV of 16 spaces. The productName is read off the
# package rather than written here: 0.1 renamed "T3 Code (Alpha)" to "T3 Code
# (Beta)", which got the app a fresh keyring item and left it unable to read a
# catalog we kept encrypting under the old one. A user unit at login decrypts it,
# upserts each declared server and re-encrypts, so everything else in there
# (learned LAN routes, servers added by hand) stays UI-owned.
#
# Every fleet server (myLib/t3code-fleet.nix) is declared, each by its
# tailnet URL, except luna, which keeps t3.<domain> so it works off the tailnet
# too. Environment ids are read off each server's /.well-known/t3/environment
# at sync time. The sync runs at login and again from the app's launcher, right
# before the app starts, which is the one moment it's sure not to be running:
# a server that was offline at login gets its connection on the next launch.
# Servers tailscale reports offline are skipped without waiting on a timeout.
#
# The stored credential is an ordinary bearer session, minted at sync time
# over the tailnet: this host is one of the fleet's trusted clients there
# (myLib/t3code-fleet.nix), so the server hands it a pairing code with no
# credential, which is exchanged for the token. A token that still works is
# kept, so sessions don't pile up in the server's Sharing & access. Off the
# tailnet, or with the server down, the old entry stays as it was.
#
# On a host that also runs the background server (myNixOS.services.t3code),
# the app runs with its own built-in server off (localEnvironmentEnabled, in
# <appHome>/userdata/desktop-settings.json) and uses the background server as
# a saved connection. Both share ~/.t3, which is safe because only a running
# built-in server takes the home's lock, and the shared environment-id is how
# the app knows that connection is "this computer". Upstream has no way to make
# an outside server the app's primary, so the primary-only bits are gone
# there: the folder picker, dropping folders on the composer, and loopback
# previews (they go through the server's preview tunnel instead). The threads
# from when the app had its own server on these hosts are in ~/.t3-desktop.
#
# `networkAccess` flips the app's own "Network access" and "Tailscale HTTPS"
# switches. They live in <appHome>/userdata/desktop-settings.json, which the
# managed policy can't lock, so the same login unit merges them in. The app's
# server then runs `tailscale serve` itself, which needs the user as
# tailscale operator.
{ ... }: {
  flake.nixosModules."desktop.t3code-remotes" = { config, lib, pkgs, ... }:
  let
    cfg = config.myNixOS.t3code-remotes;
    localServer = config.myNixOS.services.t3code;
    sharesHome = localServer.enable && localServer.user == cfg.user;
    appHome = "/home/${cfg.user}/.t3";
    # Merged into the app's desktop-settings.json, which the managed policy
    # can't lock.
    desktopSettings =
      lib.optionalAttrs sharesHome {localEnvironmentEnabled = false;}
      // lib.optionalAttrs cfg.networkAccess.enable {
        serverExposureMode = "network-accessible";
        tailscaleServeEnabled = true;
        tailscaleServePort = cfg.networkAccess.servePort;
      };
    tailnetDomain = (import ../../myLib/site.nix).tailnet_domain;
    fleet = import ../../myLib/t3code-fleet.nix;
    self = config.networking.hostName;
    catalogEntries = lib.mapAttrsToList (name: r: {
      inherit (r) environmentId label;
      node = name;
      url = lib.removeSuffix "/" r.url;
      tailnetUrl = lib.removeSuffix "/" r.tailnetUrl;
    }) cfg.servers
    # The server mints its environment id on first start, so it's read off
    # disk at sync time rather than declared.
    ++ lib.optional sharesHome {
      label = config.networking.hostName;
      node = config.networking.hostName;
      url = "http://127.0.0.1:${toString config.port-selector.ports.t3code}";
      environmentIdFile = "/home/${localServer.user}/.t3/userdata/environment-id";
      tailnetUrl = "https://${config.networking.hostName}.${tailnetDomain}";
    };
    entriesFile = (pkgs.formats.json {}).generate "t3code-remotes.json" catalogEntries;
    sync = pkgs.writeShellApplication {
      name = "t3code-remotes-sync";
      runtimeInputs = [pkgs.coreutils pkgs.curl pkgs.jq pkgs.openssl pkgs.libsecret pkgs.procps config.services.tailscale.package];
      text = ''
        app=$(jq -r .productName ${pkgs.t3code-desktop}/libexec/t3code/apps/desktop/package.json)
        dir="${appHome}/userdata"
        catalog="$dir/connection-catalog.json"

        # The app holds the catalog in memory and writes it back, so an edit
        # made under a running app would be lost. Next login picks it up.
        if pgrep -u "$(id -u)" -f 't3code-.*-desktop/' >/dev/null; then
          echo "T3 Code is running, leaving its catalog alone"
          exit 0
        fi

        # The app creates this item on first launch. Creating it here instead
        # lets a fresh machine get its servers before the app ever ran.
        if ! pw=$(secret-tool lookup application "$app") || [ -z "$pw" ]; then
          openssl rand -base64 16 | tr -d '\n' \
            | secret-tool store --label "Chromium Safe Storage" \
                xdg:schema chrome_libsecret_os_crypt_password_v2 application "$app"
          pw=$(secret-tool lookup application "$app")
        fi
        derive_key() {
          openssl kdf -keylen 16 -kdfopt digest:SHA1 -kdfopt pass:"$1" \
            -kdfopt salt:saltysalt -kdfopt iter:1 PBKDF2 | tr -d :
        }
        key=$(derive_key "$pw")
        iv=20202020202020202020202020202020
        decrypt() {
          jq -r .encryptedCatalog "$catalog" | base64 -d | tail -c +4 \
            | openssl enc -d -aes-128-cbc -K "$1" -iv "$iv" 2>/dev/null \
            | jq -c . 2>/dev/null
        }

        current='{"schemaVersion":1,"targets":[],"profiles":[],"credentials":[],"remoteDpopTokens":[],"disabledEnvironmentIds":[]}'
        if [ -s "$catalog" ]; then
          if decrypted=$(decrypt "$key"); then
            current=$decrypted
          # A catalog from before the app was renamed is under the old
          # name's key; re-encrypting it below carries its learned routes
          # and hand-added servers over. Drop this branch once saturn and
          # mars have each logged in on the Beta build.
          elif old=$(secret-tool lookup application "T3 Code (Alpha)") \
              && decrypted=$(decrypt "$(derive_key "$old")"); then
            current=$decrypted
          else
            echo "$catalog is under a key we don't have; starting it over"
          fi
        fi

        # The token already in the catalog if the server still takes it, else a
        # fresh one minted through tailnet trust, else nothing. Tokens travel
        # through files and stdin, never a command line.
        token_for() {
          local e=$1 connection url tailnetUrl old code
          connection=$(jq -r .connectionId <<<"$e")
          url=$(jq -r .url <<<"$e")
          tailnetUrl=$(jq -r .tailnetUrl <<<"$e")
          old=$(jq -r --arg c "$connection" \
            '(.credentials // [])[] | select(.connectionId == $c) | .credential.token // empty' <<<"$current")
          if [ -n "$old" ] && printf 'header = "Authorization: Bearer %s"\n' "$old" \
              | curl -sf --max-time 10 -K - "$url/api/auth/session" | jq -e .authenticated >/dev/null; then
            printf '%s' "$old"
            return
          fi
          code=$(curl -sf --max-time 10 -H 'content-type: application/json' \
              -d '{"label":"${config.networking.hostName} desktop app"}' \
              "$tailnetUrl/api/auth/pairing-token" | jq -r '.credential // empty') || true
          if [ -z "$code" ]; then
            printf '%s' "$old"
            return
          fi
          printf 'subject_token=%s' "$code" | curl -sf --max-time 10 \
            --data-urlencode grant_type=urn:ietf:params:oauth:grant-type:token-exchange \
            --data-urlencode subject_token_type=urn:t3:params:oauth:token-type:environment-bootstrap \
            --data-urlencode requested_token_type=urn:ietf:params:oauth:token-type:access_token \
            --data-urlencode "client_label=${config.networking.hostName} desktop app" \
            --data-urlencode client_device_type=desktop \
            --data @- "$tailnetUrl/oauth/token" | jq -r '.access_token // empty' || printf '%s' "$old"
        }

        # Tailnet nodes that are up right now, so an offline server costs no
        # timeout. Empty (tailscaled down) means everything is tried.
        online=$(tailscale status --json 2>/dev/null \
          | jq -c '[.Peer[]? | select(.Online) | .HostName]' 2>/dev/null || echo null)

        # The loop's stdout is the entry list jq -s collects; anything said goes to stderr.
        entries=$(jq -c '.[]' ${entriesFile} | while read -r e; do
          label=$(jq -r .label <<<"$e")
          node=$(jq -r .node <<<"$e")
          if [ "$node" != ${lib.escapeShellArg self} ] \
              && ! jq -e --arg n "$node" '. == null or any(.[]; . == $n)' <<<"$online" >/dev/null; then
            echo "$label is offline; leaving it as it was" >&2
            continue
          fi
          id=$(jq -r '.environmentId // empty' <<<"$e")
          if [ -z "$id" ] && [ "$(jq -r '.environmentIdFile // empty' <<<"$e")" = "" ]; then
            id=$(curl -sf --connect-timeout 3 --max-time 10 \
              "$(jq -r .tailnetUrl <<<"$e")/.well-known/t3/environment" | jq -r '.environmentId // empty') || true
            if [ -z "$id" ]; then
              echo "$label didn't say its environment id; leaving it as it was" >&2
              continue
            fi
          fi
          if [ -z "$id" ]; then
            idFile=$(jq -r .environmentIdFile <<<"$e")
            if [ ! -s "$idFile" ]; then
              echo "$idFile missing, the server hasn't started yet; skipping $(jq -r .label <<<"$e")" >&2
              continue
            fi
            id=$(tr -d '[:space:]' < "$idFile")
          fi
          e=$(jq -c --arg id "$id" '. + {environmentId: $id, connectionId: "bearer:\($id):\(.url)"}' <<<"$e")
          token=$(token_for "$e")
          if [ -z "$token" ]; then
            echo "no token for $(jq -r .label <<<"$e"): off the tailnet, or not trusted there; leaving it as it was" >&2
            continue
          fi
          printf '%s' "$token" | jq -Rsc --argjson e "$e" '$e + {token: .}'
        done | jq -s .)

        updated=$(jq -c --argjson entries "$entries" '
          ($entries | map(.connectionId)) as $ids
          | .targets |= (map(select(.connectionId as $c | $ids | index($c) | not)) + ($entries | map({
              _tag: "BearerConnectionTarget", environmentId, label, connectionId})))
          | .profiles |= (map(select(.connectionId as $c | $ids | index($c) | not)) + ($entries | map({
              _tag: "BearerConnectionProfile", connectionId, environmentId, label,
              httpBaseUrl: "\(.url)/", wsBaseUrl: "\(.url | sub("^http"; "ws"))/"})))
          | .credentials |= (map(select(.connectionId as $c | $ids | index($c) | not)) + ($entries | map({
              connectionId, credential: {_tag: "BearerConnectionCredential", token}})))
        ' <<<"$current")

        install -d -m700 "$dir"
        umask 077
        encrypted=$( { printf v11; printf '%s' "$updated" \
          | openssl enc -aes-128-cbc -K "$key" -iv "$iv"; } | base64 -w0)
        jq -n --arg c "$encrypted" '{version: 1, encryptedCatalog: $c}' > "$catalog.new"
        mv "$catalog.new" "$catalog"
        ${lib.optionalString (desktopSettings != {}) ''

          settings="$dir/desktop-settings.json"
          [ -s "$settings" ] || echo '{}' > "$settings"
          jq --argjson patch ${lib.escapeShellArg (builtins.toJSON desktopSettings)} '. + $patch' \
            "$settings" > "$settings.new"
          mv "$settings.new" "$settings"
        ''}
      '';
    };
  in {
    options.myNixOS.t3code-remotes = {
      enable = lib.mkEnableOption "myNixOS.t3code-remotes";
      user = lib.mkOption {
        type = lib.types.str;
        default = "cramt";
        description = "Desktop user whose T3 Code app gets the connections.";
      };
      networkAccess = {
        enable = lib.mkEnableOption ''
          the app's own server on the network: bound on every interface (only
          the trusted LAN and tailnet get past the firewall) and published
          over Tailscale Serve as https://<host>.<tailnet>:<servePort>
        '';
        servePort = lib.mkOption {
          type = lib.types.port;
          # 443 on the tailnet name is tailnet-https's caddy wherever the
          # fleet server runs, and the app leaves Serve off on a taken port.
          default = 8443;
        };
      };
      servers = lib.mkOption {
        type = lib.types.attrsOf (lib.types.submodule ({ name, ... }: {
          options = {
            label = lib.mkOption {
              type = lib.types.str;
              default = name;
            };
            url = lib.mkOption {
              type = lib.types.str;
              example = "https://t3.cramt.dk";
            };
            environmentId = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = ''
                The server's ~/.t3/userdata/environment-id; null reads it off
                the server at sync time. The app keys connections by it, so a
                wrong one shows as a second, never-connecting server.
              '';
            };
            tailnetUrl = lib.mkOption {
              type = lib.types.str;
              default = "https://${name}.${tailnetDomain}";
              description = "Where a session is minted, through the server's tailnet trust.";
            };
          };
        }));
        # Every fleet server but this host, whose own server sharesHome adds.
        # luna stays on its public vhost: that's the connection id desktops
        # already hold for it, and it works off the tailnet.
        default = lib.mapAttrs (name: _: {
          url = if name == fleet.hub then "https://t3.cramt.dk" else fleet.url name;
        }) (lib.filterAttrs (name: _: name != self) fleet.servers);
      };
    };

    config = lib.mkIf cfg.enable {
      assertions = [{
        assertion = cfg.networkAccess.enable -> !sharesHome;
        message = "myNixOS.t3code-remotes.networkAccess exposes the app's own server, which is off on a host running myNixOS.services.t3code; that server is already on the tailnet.";
      }];

      # The app runs its own server out of appHome, which reads the same policy.
      # With the background server it's the server's own home, already listed.
      services.t3code.policy = {
        enable = true;
        homes = lib.optional (!sharesHome) { path = appHome; inherit (cfg) user; };
      };

      services.tailscale.extraSetFlags = lib.mkIf cfg.networkAccess.enable ["--operator=${cfg.user}"];

      home-manager.users.${cfg.user} = { ... }: {
        # Last (1400), so it wraps whichever desktop app the earlier overlays
        # settled on: upstream's, or myNixOS.services.t3code.fork's (1200).
        nixpkgs.overlays = lib.mkOrder 1400 [(final: prev: {
          t3code-desktop = prev.symlinkJoin {
            inherit (prev.t3code-desktop) name meta;
            paths = [prev.t3code-desktop];
            nativeBuildInputs = [final.makeWrapper];
            # The sync first, while the app is sure not to be running; a
            # failed sync never keeps the app from starting.
            postBuild = "wrapProgram $out/bin/t3code-desktop --run ${lib.escapeShellArg "${sync}/bin/t3code-remotes-sync || true"}";
          };
        })];
        systemd.user.services.t3code-remotes = {
          Unit = {
            Description = "Add our T3 Code servers to the desktop app's connections";
            # The keyring has to be unlocked, which the login session does.
            After = ["graphical-session.target"];
            PartOf = ["graphical-session.target"];
          };
          Install.WantedBy = ["graphical-session.target"];
          Service = {
            Type = "oneshot";
            ExecStart = "${sync}/bin/t3code-remotes-sync";
          };
        };
      };
    };
  };
}
