# Shapes what arrives from the internet to just under the line rate, so the
# queue builds here (where cake drops fairly) instead of in the ISP's bloated
# downstream buffer. Unshaped, a full line (2.1 Gbit) takes WAN RTT from 14 to
# 70-100 ms (2026-12-07). Before that, a deploy's 16 parallel substitutions
# took it to 140 ms, the FritzBox's DNS forwarder timed
# out for the whole house and narinfo lookups failed (`just deploy saturn`,
# 2026-11-29).
#
# Only frames whose source MAC is the default gateway's are redirected through
# the ifb, so LAN transfers (closure copies, NAS reads, direct tailnet peers)
# keep the full link. The FritzBox routes v4 and v6 from the same MAC.
{ ... }: let
  site = import ../../myLib/site.nix;
in {
  flake.nixosModules."networking.ingress-shaping" = { config, lib, pkgs, ... }:
  let
    cfg = config.myNixOS.ingress-shaping;
    script = pkgs.writeShellApplication {
      name = "ingress-shaping";
      runtimeInputs = [ pkgs.iproute2 pkgs.iputils pkgs.gawk ];
      text = ''
        iface=$1 action=$2
        # Physical NICs only: tailscale0, ifbs, bridges and veths have no device.
        [ -e "/sys/class/net/$iface/device" ] || exit 0
        ifb="ifb-$iface"; ifb=''${ifb:0:15}

        teardown() {
          tc qdisc del dev "$iface" ingress 2>/dev/null || true
          ip link del "$ifb" 2>/dev/null || true
        }

        case $action in
          up|dhcp4-change)
            gw=$(ip -4 route show default dev "$iface" | awk '{print $3; exit}')
            [ -n "$gw" ] || exit 0
            ping -c1 -W1 -I "$iface" "$gw" >/dev/null 2>&1 || true
            mac=$(ip neigh show "$gw" dev "$iface" | awk '$2 == "lladdr" {print $3; exit}')
            [ -n "$mac" ] || { echo "no neighbour entry for $gw on $iface, not shaping"; exit 0; }

            teardown
            ip link add "$ifb" type ifb
            ip link set "$ifb" up
            tc qdisc add dev "$ifb" root cake bandwidth ${toString cfg.mbit}mbit ingress
            tc qdisc add dev "$iface" handle ffff: ingress
            tc filter add dev "$iface" parent ffff: protocol all prio 1 \
              flower src_mac "$mac" action mirred egress redirect dev "$ifb"
            echo "shaping $iface ingress from $mac to ${toString cfg.mbit} Mbit via $ifb"
            ;;
          down) teardown ;;
        esac
      '';
    };
  in {
    options.myNixOS.ingress-shaping = {
      enable = lib.mkEnableOption "cake shaping of internet ingress below the line rate";
      mbit = lib.mkOption {
        type = lib.types.ints.positive;
        # cake's ingress mode wants headroom under the line rate to own the queue.
        default = site.wan_downlink_mbit * 9 / 10;
        description = "Rate cake shapes gateway traffic to.";
      };
    };

    config = lib.mkIf cfg.enable {
      assertions = [{
        assertion = config.networking.networkmanager.enable;
        message = "myNixOS.ingress-shaping hooks NetworkManager's dispatcher";
      }];
      # Loading ifb would otherwise create ifb0/ifb1 nobody uses.
      boot.extraModprobeConfig = "options ifb numifbs=0";
      boot.kernelModules = [ "ifb" "sch_cake" "act_mirred" "cls_flower" ];
      # cake's bytes and drops on the ifb are this host's internet-only
      # ingress, which interface counters can't separate from LAN copies. It
      # answers "who was filling the line" when services.network-probes spikes.
      services.prometheus.exporters.node.enabledCollectors = ["qdisc"];
      networking.networkmanager.dispatcherScripts = [{
        source = lib.getExe script;
        type = "basic";
      }];
      # The dispatcher only fires on link events, so without this a deploy that
      # changes the rate leaves the old cake running until the next replug.
      # restartTriggers re-runs it on every switch that changes the script.
      systemd.services.ingress-shaping-reapply = {
        wantedBy = [ "multi-user.target" ];
        after = [ "NetworkManager.service" ];
        restartTriggers = [ script ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        path = [ pkgs.iproute2 pkgs.gawk ];
        script = ''
          for iface in $(ip -o route show default | awk '{print $5}' | sort -u); do
            ${lib.getExe script} "$iface" up
          done
        '';
      };
    };
  };
}
