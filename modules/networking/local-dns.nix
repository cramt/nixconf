# A local DNS cache that answers from stale entries while it refreshes them,
# so lookups don't hang when the FritzBox's forwarder stalls (it did for the
# whole house when a deploy filled the line, 2026-11-29; see ingress-shaping.nix).
#
# NetworkManager's own dnsmasq mode rather than a standalone resolver: it
# forwards to whatever DHCP handed out, so the fleet names the FritzBox serves
# keep resolving at home and a roaming laptop follows its network. tailscaled
# still owns resolv.conf (100.100.100.100, which carries both tailnets' split
# DNS) and forwards everything else to this cache as the base config.
{ ... }: {
  flake.nixosModules."networking.local-dns" = { config, lib, ... }:
  let
    cfg = config.myNixOS.local-dns;
  in {
    options.myNixOS.local-dns.enable = lib.mkEnableOption "a local dnsmasq cache that serves stale answers";

    config = lib.mkIf cfg.enable {
      assertions = [{
        assertion = config.networking.networkmanager.enable;
        message = "myNixOS.local-dns runs NetworkManager's dnsmasq";
      }];
      networking.networkmanager.dns = "dnsmasq";
      environment.etc."NetworkManager/dnsmasq.d/cache.conf".text = ''
        # Answer expired entries immediately (TTL 0) and refresh in the background.
        use-stale-cache
        cache-size=10000
      '';
    };
  };
}
