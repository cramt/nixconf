# Tailscale's Android app beside fleet.nix's root tailscaled, which is userspace
# only: the way into the phone, never a route out for its apps. The app owns
# Android's VPN slot, so apps (T3 Code) reach the tailnet through it. It joins
# as its own node, <hostName>-vpn, tagged like the rest of the fleet.
#
# Nothing to tap: the APK comes from my-nixpkgs through android.packages, and a unit
# enrolls it the way an MDM would. It mints a one-off preauthorized auth key with
# the fleet's OAuth client (the app's AuthKey policy takes no tags, so the client
# secret itself won't do), writes it into the app's managed restrictions
# (/data/system/users/0/res_<package>.xml, what RestrictionsManager reads), and
# grants the VPN consent dialog's appop, then tells the app to connect. It
# enrolls once per install of the app, and only counts it once the VPN is up:
# reinstalling it, changing its tags, deleting the stamp, or a VPN that won't come up enrolls again.
{ ... }:
{
  arcanixModules.tailscaleApp = { config, lib, pkgs, ... }:
    let
      cfg = config.myArcanix.tailscaleApp;
      app = pkgs.tailscale-android;
      package = app.packageName;
      state = "/var/lib/tailscale-app";
      restrictions = "/data/system/users/0/res_${package}.xml";
    in
    {
      options.myArcanix.tailscaleApp = {
        enable = lib.mkEnableOption "Tailscale's Android app, enrolled in the fleet tailnet" // { default = true; };
        hostname = lib.mkOption {
          type = lib.types.str;
          default = "${config.networking.hostName}-vpn";
          description = "The app's node name; the phone's own name is the root tailscaled's.";
        };
        tags = lib.mkOption {
          type = lib.types.nonEmptyListOf (lib.types.strMatching "tag:[A-Za-z0-9][A-Za-z0-9-]*");
          default = [ "tag:fleet" ];
          description = "ACL tags the app's node joins with. Changing them enrolls it again.";
        };
      };

      config = lib.mkIf cfg.enable (let
        # A node's tags are fixed by the key it joined with, so the stamp covers
        # them: new tags mean a fresh key and a fresh join.
        tagsJson = builtins.toJSON cfg.tags;
        stamp = "$installed ${lib.concatStringsSep "," cfg.tags}";
      in {
        android.packages = [ { id = package; apk = app; } ];

        # Android starts and keeps the tunnel itself, from boot on. Without it the
        # app sits in the background with the screen off, where Android 15+ cuts
        # its network (blocked=APP_BACKGROUND) before it ever opens the VPN.
        # ConnectivityService reads these at boot, so a first switch needs one.
        android.settings.network = {
          alwaysOnVpn = package;
          vpnLockdown = false;
        };
        # Always-on covers every uid root included (ip rule: uidrange 0-… lookup
        # tun), so the services' names go to MagicDNS first: tailnet names
        # (luna's push endpoint, its cache) resolve for Go programs too.
        android.dns.vpnFirst = true;
        # Out of battery optimisation, so Doze never takes the tunnel's network.
        android.apps.${package}.battery = "unrestricted";
        myArcanix.secrets.tailscaleNodeKey.services = [ "tailscale-app-enroll" ];

        systemd.services.tailscale-app-enroll = {
          description = "Enroll Tailscale's app in the fleet tailnet";
          # It starts the app, which Android keeps out of reach until the first unlock.
          wantedBy = [ "android-unlocked.target" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            StateDirectory = "tailscale-app";
          };
          path = with pkgs; [ curl jq ];
          environment.SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
          script = ''
            installed=$(dumpsys package ${package} | sed -n 's/^ *firstInstallTime=//p' | head -1)
            [ -n "$installed" ] || { echo "${package} is not installed" >&2; exit 1; }
            # The app's login state is encrypted, so "its VPN is up" is the only
            # proof it joined. A written key alone proves nothing: the app sits in
            # NeedsLogin until something asks it to connect, and the key dies an
            # hour after minting, after which tapping Log in silently does nothing.
            vpn_up() { dumpsys connectivity 2>/dev/null | grep -q 'VPN:${package}'; }
            connect() {
              # Starting the VPN service sets WantRunning, which logs in with the
              # policy's AuthKey from NeedsLogin, like tapping Log in. Not the
              # CONNECT_VPN broadcast: its worker refuses until the app has been
              # Running once (ableToStartVPN). Root clears BIND_VPN_SERVICE.
              am start-foreground-service -n ${package}/.IPNService -a com.tailscale.ipn.START_VPN > /dev/null
              for _ in $(seq 30); do vpn_up && return 0; sleep 1; done
              return 1
            }

            if [ "$(cat ${state}/enrolled 2>/dev/null)" = "${stamp}" ]; then
              vpn_up && { echo "enrolled, VPN up"; exit 0; }
              connect && { echo "enrolled, VPN reconnected"; exit 0; }
              # Logged out, or a key that was never redeemed: enroll afresh.
              echo "enrolled but the VPN won't come up: enrolling again"
              rm ${state}/enrolled
            fi

            # The API takes the client secret alone; client_id is ignored.
            token=$(curl -fsS --retry 5 --retry-all-errors https://api.tailscale.com/api/v2/oauth/token -d client_id=fleet \
              --data-urlencode "client_secret=$(cat ${config.myArcanix.secrets.tailscaleNodeKey.path})" \
              | jq -er .access_token)
            key=$(curl -fsS --retry 5 --retry-all-errors -H "Authorization: Bearer $token" https://api.tailscale.com/api/v2/tailnet/-/keys \
              -d '{"capabilities":{"devices":{"create":{"reusable":false,"ephemeral":false,"preauthorized":true,"tags":${tagsJson}}}},"expirySeconds":3600,"description":"${cfg.hostname} app enrollment"}' \
              | jq -er .key)

            # A logged-in app ignores a new AuthKey and stays the node it was, old
            # tags and all, so a re-enrollment starts from a logged-out app.
            # Harmless on a fresh install, which has nothing to clear.
            pm clear ${package} > /dev/null

            cat > ${restrictions} <<EOF
            <?xml version='1.0' encoding='utf-8' standalone='yes' ?>
            <restrictions>
            <entry key="AuthKey" type="s">$key</entry>
            <entry key="Hostname" type="s">${cfg.hostname}</entry>
            <entry key="ForceEnabled" type="b">true</entry>
            <entry key="OnboardingFlow" type="s">hide</entry>
            </restrictions>
            EOF
            # Android's system user, by number: Arcanix's /etc/passwd doesn't name it.
            chown 1000:1000 ${restrictions}
            chmod 600 ${restrictions}
            # Android's toybox: Nix's coreutils is built without SELinux.
            /system/bin/chcon u:object_r:system_data_file:s0 ${restrictions}

            # The "connection request" dialog Android shows before an app's first VPN.
            appops set ${package} ACTIVATE_VPN allow
            # The app reads its policies at start.
            am force-stop ${package}
            am start -n ${package}/.MainActivity > /dev/null

            # Stamped only once it has joined, so a failed login is retried on the
            # next run with a fresh key instead of being recorded as done.
            connect || { echo "${package} didn't bring its VPN up with the new key" >&2; exit 1; }
            echo "${stamp}" > ${state}/enrolled
            echo "enrolled as ${cfg.hostname}"
          '';
        };
      });
    };
}
