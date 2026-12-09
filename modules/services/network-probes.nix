# Continuous latency, loss and DNS probes from inside the house, so "the
# network is fucky" (intermittent, 2026-12-07) becomes a graph with a
# timestamp instead of a vibe. Pairs with the qdisc collector that
# ingress-shaping turns on: a spike here lines up against which host was
# filling the line at that moment.
#
# smokeping_prober pings every second and keeps a histogram, so a 300 ms burst
# between two 60s scrapes still lands in a bucket. A plain blackbox ping probe
# would sample once per scrape and miss it.
{ ... }: let
  site = import ../../myLib/site.nix;
in {
  flake.nixosModules."services.network-probes" = { config, lib, pkgs, ... }:
  let
    cfg = config.myNixOS.services.network-probes;
    ports = config.port-selector.ports;

    # Short TTL (60s), so a fair share of probes miss every cache on the way and
    # measure the upstream path, which is what stalled on 2026-11-29. A
    # long-TTL name would only ever measure dnsmasq's cache.
    dnsQuery = "o-o.myaddr.l.google.com";

    resolvers =
      {
        # What every app on the host actually asks (resolv.conf).
        magicdns = "100.100.100.100";
        fritzbox = site.lan_gateway;
        # Bypasses the FritzBox's forwarder. On 2026-12-09 every resolver above
        # timed out for 12 minutes while ping 8.8.8.8 stayed clean; all of them
        # chain to the FritzBox, so without this one there's no telling its
        # forwarder apart from the ISP's DNS (86.48.60.10) behind it.
        cloudflare = "1.1.1.1";
      }
      // lib.optionalAttrs config.myNixOS.local-dns.enable {
        dnsmasq = "127.0.0.1";
      };

    blackboxConfig = (pkgs.formats.yaml {}).generate "blackbox.yml" {
      modules.dns = {
        prober = "dns";
        timeout = "5s";
        dns = {
          query_name = dnsQuery;
          query_type = "TXT";
          transport_protocol = "udp";
          preferred_ip_protocol = "ip4";
          valid_rcodes = ["NOERROR"];
        };
      };
    };
  in {
    options.myNixOS.services.network-probes = {
      enable = lib.mkEnableOption "smokeping and DNS probes of the home line";
      pingTargets = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        # Addresses, not names: smokeping_prober resolves once at startup, and
        # a DNS hiccup then would leave a target dead until restart. Two
        # unrelated anycast networks, so one provider's bad day doesn't read
        # as the line's.
        #
        # luna's LAN address is the control: the blackouts of 2026-12-07 hit
        # the FritzBox and the internet from saturn and luna in the same
        # second. If a LAN peer still answers while the gateway doesn't, the
        # FritzBox itself is stalling; if it drops too, it's the switch/cabling.
        default =
          [
            site.lan_gateway
            "1.1.1.1"
            "9.9.9.9"
            "2606:4700:4700::1111"
          ]
          ++ lib.optional (config.networking.hostName != "luna") site.luna_internal_address;
        description = "Hosts smokeping_prober pings every second.";
      };
    };

    config = lib.mkIf cfg.enable {
      assertions = [{
        assertion = config.myNixOS.services.metrics.exporter.enable;
        message = "myNixOS.services.network-probes reports through myNixOS.services.metrics.exporter";
      }];

      port-selector.auto-assign = ["smokeping_prober" "blackbox_exporter"];

      services.prometheus.exporters.smokeping = {
        enable = true;
        listenAddress = "127.0.0.1";
        port = ports.smokeping_prober;
        hosts = cfg.pingTargets;
      };
      # smokeping_prober's pingers exit for good on their first send error, but
      # the process stays up. Started before the link at saturn's boot on
      # 2026-12-09, it got "network is unreachable" for every target and served
      # zero pings for 7 hours while reporting up=1.
      systemd.services.prometheus-smokeping-exporter = {
        wants = ["network-online.target"];
        after = ["network-online.target"];
      };

      services.prometheus.exporters.blackbox = {
        enable = true;
        listenAddress = "127.0.0.1";
        port = ports.blackbox_exporter;
        configFile = blackboxConfig;
      };

      myNixOS.services.metrics.localJobs =
        {smokeping.port = ports.smokeping_prober;}
        // lib.mapAttrs' (name: server:
          lib.nameValuePair "dns-${name}" {
            port = ports.blackbox_exporter;
            path = "/probe";
            extraConfig = {
              params = {
                module = ["dns"];
                target = [server];
              };
              # One query a minute is too sparse to catch a stall that lasts
              # seconds; four is still nothing to the resolvers.
              scrape_interval = "15s";
            };
          })
        resolvers;
    };
  };
}
