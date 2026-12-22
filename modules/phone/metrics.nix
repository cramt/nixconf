# Fleet metrics on a phone, the way hosts do them (modules/services/metrics.nix):
# node_exporter on loopback, and prometheus in agent mode scraping it and
# remote_writing to luna's push endpoint over the tailnet, labelled
# instance=<hostName>. Push, like the hosts, since a phone is never somewhere a
# scrape could reach it.
#
# prometheus is NixOS's own module, one Arcanix has tried (nix/nixos.nix).
# node_exporter is a plain unit: NixOS's exporters module reads options of a
# dozen other services (postfix, hardware.rtl-sdr, ...) that Arcanix hasn't
# got. Its default collectors only (cpu, memory, filesystems, network, thermal
# zones); systemd and logind have nothing to read on Android. The battery comes
# from phone-battery-metrics instead, through the textfile collector.
#
# Pushed on Wi-Fi only. Scraping goes on everywhere: on mobile data a firewall
# rule refuses prometheus' connections to the push port, the agent keeps what
# it couldn't send in its WAL (up to 3 days here, not its default 4 hours) and
# sends it all once the phone is on Wi-Fi again. Through the Tailscale app's
# VPN either way: the rule matches prometheus' uid, not an interface. The push
# URL's name resolves through MagicDNS (android.dns.vpnFirst, tailscale-app.nix).
{ ... }:
let
  site = import ../../myLib/site.nix;
  # modules/services/metrics.nix's pushPort, on server.host.
  push = "https://luna.${site.tailnet_domain}:9443/api/v1/write";
  nodePort = 9100;
  textfiles = "/run/phone-metrics";
in
{
  arcanixModules.metrics = { config, lib, pkgs, ... }: {
    systemd.services.prometheus-node-exporter = {
      description = "Prometheus node exporter";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = lib.concatStringsSep " " [
          (lib.getExe pkgs.prometheus-node-exporter)
          "--web.listen-address=127.0.0.1:${toString nodePort}"
          # MediaTek's mtk-* supplies have files even root can't read
          # (mtk-battery/coulomb_int_gap). procfs reads every supply before
          # --collector.powersupply.ignored-supplies filters, so one such file
          # fails the whole collector; phone-battery-metrics stands in.
          "--no-collector.powersupplyclass"
          "--collector.textfile.directory=${textfiles}"
          # Its stats/trans_table is bigger than procfs will read ("file too
          # large"), so it fails every scrape.
          "--no-collector.cpufreq"
        ];
        Restart = "always";
        RestartSec = 10;
      };
    };

    # The battery, from Android's own supply (/sys/class/power_supply/battery),
    # every minute, in base units: temp is in tenths of a °C, voltage_now in
    # mV, current_now in mA and the charges in µAh on this phone (MediaTek).
    systemd.services.phone-battery-metrics = {
      description = "Battery metrics for node_exporter's textfile collector";
      wantedBy = [ "multi-user.target" ];
      before = [ "prometheus-node-exporter.service" ];
      path = [ pkgs.gawk ];
      serviceConfig = {
        Restart = "always";
        RestartSec = 10;
      };
      script = ''
        mkdir -p ${textfiles}
        b=/sys/class/power_supply/battery
        v() { cat "$b/$1" 2> /dev/null || echo NaN; }
        while :; do
          case "$(v status)" in Charging | Full) charging=1 ;; *) charging=0 ;; esac
          {
            echo "# HELP phone_battery_capacity_ratio Battery level, 0 to 1."
            echo "phone_battery_capacity_ratio $(awk "BEGIN { print $(v capacity) / 100 }")"
            echo "phone_battery_charging $charging"
            echo "phone_battery_plugged $(cat /sys/class/power_supply/usb/online 2> /dev/null || echo 0)"
            echo "phone_battery_temperature_celsius $(awk "BEGIN { print $(v temp) / 10 }")"
            echo "phone_battery_voltage_volts $(awk "BEGIN { print $(v voltage_now) / 1000 }")"
            echo "phone_battery_current_amperes $(awk "BEGIN { print $(v current_now) / 1000 }")"
            echo "phone_battery_charge_ampere_hours $(awk "BEGIN { print $(v charge_counter) / 1000000 }")"
            echo "phone_battery_charge_full_ampere_hours $(awk "BEGIN { print $(v charge_full) / 1000000 }")"
            echo "phone_battery_cycles $(v cycle_count)"
          } > ${textfiles}/battery.prom.tmp
          mv ${textfiles}/battery.prom.tmp ${textfiles}/battery.prom
          sleep 60
        done
      '';
    };

    services.prometheus = {
      enable = true;
      enableAgentMode = true;
      port = 9090;
      listenAddress = "127.0.0.1";
      globalConfig.scrape_interval = "60s";
      scrapeConfigs = [
        {
          job_name = "node";
          static_configs = [
            {
              targets = [ "127.0.0.1:${toString nodePort}" ];
              labels.instance = config.networking.hostName;
            }
          ];
        }
      ];
      remoteWrite = [ { url = push; } ];
      extraFlags = [ "--storage.agent.retention.max-time=3d" ];
    };

    # Every 30s: is Android's default network Wi-Fi (under the VPN)? If not,
    # prometheus' pushes are refused, else let through. Its stop takes the rule
    # away, so the unit leaving the config leaves no block behind.
    systemd.services.metrics-wifi-only = {
      description = "Push metrics on Wi-Fi only";
      wantedBy = [ "multi-user.target" ];
      after = [ "prometheus.service" ];
      serviceConfig = {
        Restart = "always";
        RestartSec = 10;
      };
      preStop = ''
        uid=$(id -u prometheus)
        for t in iptables ip6tables; do
          while /system/bin/$t -w -D OUTPUT -m owner --uid-owner "$uid" -p tcp --dport 9443 -j REJECT 2> /dev/null; do :; done
        done
      '';
      script = ''
        uid=$(id -u prometheus)
        rule() { /system/bin/$1 -w "$2" OUTPUT -m owner --uid-owner "$uid" -p tcp --dport 9443 -j REJECT 2> /dev/null; }
        wifi() {
          # grep without -q, which would close the pipe early (dumpsys complains).
          state=$(dumpsys connectivity)
          def=$(printf '%s\n' "$state" | sed -n 's/^Active default network: //p')
          [ -n "$def" ] && printf '%s\n' "$state" | grep "NetworkAgentInfo{network{$def} .*ni{WIFI " > /dev/null
        }
        last=
        while :; do
          if wifi; then now=wifi; else now=mobile; fi
          for t in iptables ip6tables; do
            if [ "$now" = wifi ]; then while rule "$t" -D; do :; done
            else rule "$t" -C || rule "$t" -I; fi
          done
          [ "$now" = "$last" ] || echo "on $now: metrics $([ "$now" = wifi ] && echo pushed || echo held back)"
          last=$now
          sleep 30
        done
      '';
    };
  };
}
