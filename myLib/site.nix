{
  domain = "cramt.dk";
  email = "alex.cramt@gmail.com";
  # MagicDNS zone of the fleet tailnet (Tailscale's own control server, managed
  # in infra/tailscale.nix): <host>.tailaf2719.ts.net
  tailnet_domain = "tailaf2719.ts.net";
  luna_internal_address = "192.168.178.24";
  # The FritzBox: router, DHCP and the LAN's DNS forwarder.
  lan_gateway = "192.168.178.1";
  lan_cidr = "192.168.178.0/24";
  # Tailscale's CGNAT and ULA ranges: every tailnet source address is in one.
  tailnet_cidrs = ["100.64.0.0/10" "fd7a:115c:a1e0::/48"];
  ip = "185.187.144.195";
  # Home line's download rate: 8 parallel streams from Hetzner/OVH with the
  # shaper off, 2150 Mbit/s (2026-12-07; the FritzBox syncs at 2400/550). The
  # earlier 100 came from cache.nixos.org NAR fetches, which measured
  # cache.nixos.org, and capped every host at 90 Mbit for a week.
  # myNixOS.ingress-shaping shapes under it.
  wan_downlink_mbit = 2150;
  # The fleet binary cache (modules/services/hestia-cache.nix). .github/workflows
  # repeats `oci`, since YAML can't read this file.
  hestia = {
    oci = "ghcr.io/cramt/nixconf/hestia";
    host = "luna";
    # hestia keys a cache root by <branch>-<system of the runner that pushed>,
    # and one daemon serves one system, so luna runs one per CI runner system.
    ports = {
      x86_64-linux = 37515;
      aarch64-linux = 37516;
    };
    # main's pushes, `update`'s, which is what `just update` merges, and
    # my-nixpkgs' main (its CI pushes here with `branch: my-nixpkgs-<ref>`, so
    # its roots never collide with ours).
    branches = ["main" "update" "my-nixpkgs-main"];
  };
  # Where `just deploy` leaves the systems of hosts it had to skip, and where
  # they fetch them (modules/services/catch-up.nix).
  catch_up = {
    host = "luna";
    port = 9444;
  };
}
