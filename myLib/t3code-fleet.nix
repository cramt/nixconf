# Every host running a T3 Code server (myNixOS.services.t3code), and the
# vhost each is reached at. Each server links to all the others
# (modules/services/t3code-fleet.nix), so this is a fleet fact rather than a
# per-host one: a host's own config can't see the others' without making
# every host evaluate every other host.
#
# Servers link to each other at https://<host>.<tailnet>.ts.net: each one
# serves its own tailnet name with Tailscale's cert (myNixOS.tailnet-https),
# where the fork's tailnet trust (cramt/t3code FORK.md) knows who's asking.
# There's no shared secret: being one of `trustedClients` on the tailnet is the
# sign-in, and links bootstrap themselves. Browsers off the tailnet still come
# in through luna's caddy, `t3-<host>.<domain>` → `<host>:3773`, and pair the
# upstream way (`just t3_pair <host>`); `<port>.t3-<host>.<domain>` goes to
# that host's preview gateway.
#
# Lives in myLib/ rather than modules/ because import-tree would turn it into a
# flake-parts module; it's a plain helper imported by relative path.
let
  site = import ./site.nix;
in rec {
  # Runs caddy and the passkey portal, so it fronts the others.
  hub = "luna";
  hubAddress = site.luna_internal_address;

  # Host → vhost. The hub's is its own myNixOS.services.t3code.subdomain.
  servers = {
    luna = "t3";
    saturn = "t3-saturn";
    ganymede = "t3-ganymede";
    mars = "t3-mars";
  };
  # Where peers link to each other: the tailnet, not the public vhosts.
  url = host: "https://${host}.${site.tailnet_domain}";

  # Tailnet nodes that are Alex at every server: no pairing, owner access.
  # Never the hub: its caddy relays the internet (`t3-<host>.<domain>`) to the
  # other servers over the tailnet, so its tailnet identity is everyone's, and
  # it runs other people's code besides. Links don't need it here (pushed
  # codes, see FORK.md), only the hub's own browsers do, which pair instead.
  # `phobos` is the phone's NixOS side. Tailscale's Android client registers
  # its own phobos-vpn-N nodes, and the T3 Code app's traffic leaves through
  # those, so the app still pairs once.
  trustedClients = ["saturn" "mars" "ganymede" "phobos"];

  # Fixed rather than port-selector's, because the hub dials it on other hosts.
  # Clear of 377x: the desktop app's own server takes the first free port
  # after 3773, so on a host also running the background server it sits on 3774.
  previewGatewayPort = 38774;
}
