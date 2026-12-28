# `nix build .#checks.x86_64-linux.catch-up`: luna and one client, with real
# TLS, harmonia, deploy-rs profiles and switch-to-configuration. Tailscale is
# the one stand-in (a hosts entry and a throwaway CA).
{ inputs, pkgs, lib, site }: let
  name = "${site.catch_up.host}.${site.tailnet_domain}";
  port = toString site.catch_up.port;

  certs = pkgs.runCommand "catch-up-test-certs" { nativeBuildInputs = [ pkgs.minica ]; } ''
    mkdir $out && cd $out
    minica --ca-cert ca.pem --ca-key ca.key --domains ${name}
    mv ${name}/* . && chmod 644 *.pem ca.key
  '';

  # deploy-rs's profile wrapper around nixpkgs' prebuilt binary, as in
  # modules/flake/deploy.nix.
  deployLib = (import inputs.nixpkgs {
    inherit (pkgs.stdenv.hostPlatform) system;
    overlays = [
      inputs.deploy-rs.overlays.default
      (_: prev: { deploy-rs = { inherit (pkgs) deploy-rs; inherit (prev.deploy-rs) lib; }; })
    ];
  }).deploy-rs.lib;

  common = { lib, ... }: {
    imports = [
      ../../base/portselector.nix
      inputs.self.nixosModules."services.catch-up"
    ];
    options.myNixOS.tailnet-https.ports = lib.mkOption {
      type = lib.types.attrsOf lib.types.lines;
      default = { };
    };
    config = {
      nix.enable = true;
      nix.package = inputs.nix-src.packages.${pkgs.stdenv.hostPlatform.system}.default;
      nix.settings.substituters = lib.mkForce [ ];
      system.switch.enable = true;
      # qemu boots the kernel directly, and the disk has nowhere to put GRUB.
      boot.loader.grub.enable = false;
      virtualisation.writableStore = true;
      virtualisation.memorySize = 2048;
    };
  };

  # What gets "deployed" to mars. Each one names itself in /etc/variant.
  variants = {
    good.systemd.services.catch-up.environment.CHANGED = "1";
    byhand = { };
    # Comes up fine but can no longer reach luna.
    cutoff = { nodes, ... }: {
      systemd.services.cutoff = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
        path = [ pkgs.iproute2 ];
        script = "ip route add blackhole ${nodes.luna.networking.primaryIPAddress}/32";
        preStop = "ip route del blackhole ${nodes.luna.networking.primaryIPAddress}/32";
      };
    };
    # Never finishes activating, so the test can pull the plug on it.
    hang.systemd.services.hang = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig = { Type = "oneshot"; TimeoutStartSec = "infinity"; };
      script = "sleep infinity";
    };
    # The new system doesn't have the unit that is installing it.
    removed.myNixOS.services.catch-up.enable = lib.mkForce false;
  };
in
pkgs.testers.runNixOSTest {
  name = "catch-up";

  nodes.luna = { config, nodes, ... }: {
    imports = [ common ];
    virtualisation.additionalPaths = lib.attrValues nodes.mars.system.build.variants;
    networking.firewall.allowedTCPPorts = [ site.catch_up.port ];
    services.caddy = {
      enable = true;
      virtualHosts."https://${name}:${port}".extraConfig = ''
        tls ${certs}/cert.pem ${certs}/key.pem
        # tailnet-https's own guard, with mars as the whole tailnet
        @offTailnet not remote_ip ${nodes.mars.networking.primaryIPAddress}
        respond @offTailnet 403
        ${config.myNixOS.tailnet-https.ports.${port}}
      '';
    };
  };

  nodes.mars = { nodes, extendModules, ... }: {
    imports = [ common ];
    networking.hosts.${nodes.luna.networking.primaryIPAddress} = [ name ];
    security.pki.certificateFiles = [ "${certs}/ca.pem" ];
    myNixOS.services.catch-up.confirmTimeout = 20;
    # The test starts the service itself, bar the one step about the timer.
    systemd.timers.catch-up.timerConfig = {
      OnBootSec = lib.mkForce "1d";
      OnUnitInactiveSec = lib.mkForce "1d";
    };
    environment.etc.variant.text = lib.mkDefault "original";
    system.build.variants = lib.mapAttrs (variant: module:
      deployLib.activate.nixos (extendModules {
        modules = [ module { environment.etc.variant.text = variant; } ];
      })) variants;
  };

  testScript = { nodes, ... }: ''
    import json
    paths = json.loads('${builtins.toJSON (lib.mapAttrs (_: p: "${p}") nodes.mars.system.build.variants)}')
    profile = "/nix/var/nix/profiles/system"

    def now(m):
        return int(m.succeed("date +%s"))

    def record(variant, at=None):
        luna.succeed(f"catch-up-record set {at or now(luna)} mars {paths[variant]}")

    def run():
        return mars.execute("systemctl start catch-up.service")[0]

    def variant():
        return mars.succeed("cat /etc/variant")

    def on_profile(name):
        return mars.succeed(f"readlink -f {profile}").strip() == paths[name]

    def tries(name):
        return int(mars.succeed(f"journalctl -u catch-up -o cat | grep -cF 'catching up to {paths[name]}' || true"))

    start_all()
    luna.wait_for_unit("caddy.service")
    luna.wait_for_open_port(${port})
    mars.wait_for_unit("multi-user.target")
    # A plain system, as `nh os switch` leaves it
    mars.succeed(f"nix-env -p {profile} --set $(readlink -f /run/current-system)")
    original = mars.succeed(f"readlink -f {profile}").strip()

    # The sleeps before record(): times are whole seconds, equal is superseded

    with subtest("nothing recorded is not an error"):
        assert run() == 0

    with subtest("catches up after being offline, surviving a change to its own unit"):
        mars.block()
        mars.sleep(2)
        record("good")
        assert run() == 0
        assert variant() == "original"
        mars.fail(f"nix-store --check-validity {paths['good']}")
        mars.unblock()
        mars.wait_until_succeeds("curl -fs https://${name}:${port}/nix-cache-info")
        assert run() == 0, mars.succeed("journalctl -u catch-up")
        assert variant() == "good"
        assert on_profile("good")
        mars.succeed("systemctl cat catch-up | grep CHANGED")
        mars.fail("test -e /var/lib/catch-up/attempt")

    with subtest("a record older than the last local switch is ignored"):
        before = now(luna)
        mars.sleep(2)
        mars.succeed(f"nix-env -p {profile} --set {original} && {original}/bin/switch-to-configuration switch")
        record("byhand", before)
        assert run() == 0
        assert variant() == "original"
        assert tries("byhand") == 0

    with subtest("only the tailnet gets an answer"):
        for path in ["records/mars", "nix-cache-info"]:
            mars.succeed(f"curl -fs https://${name}:${port}/{path}")
            code = luna.succeed(f"curl -sk -o /dev/null -w '%{{http_code}}' --resolve ${name}:${port}:127.0.0.1 https://${name}:${port}/{path}")
            assert code == "403", code

    with subtest("a deploy that started earlier can't replace or clear a newer record"):
        mars.sleep(2)
        record("good")
        record("byhand", before)
        luna.succeed(f"catch-up-record clear {before} mars")
        assert paths["good"] in luna.succeed("cat /var/lib/catch-up-server/records/mars")
        assert luna.succeed("readlink /nix/var/nix/gcroots/catch-up/mars").strip() == paths["good"]
        luna.succeed(f"catch-up-record clear {now(luna)} mars")
        luna.fail("test -e /var/lib/catch-up-server/records/mars")
        luna.fail("test -L /nix/var/nix/gcroots/catch-up/mars")
        assert run() == 0
        assert variant() == "original"

    with subtest("rolls back, onto a system without deploy-rs-activate, when luna is out of reach"):
        record("cutoff")
        assert run() != 0
        assert variant() == "original"
        assert mars.succeed(f"readlink -f {profile}").strip() == original
        mars.succeed("curl -fs https://${name}:${port}/nix-cache-info")
        mars.fail("test -e /var/lib/catch-up/attempt")
        assert tries("cutoff") == 1

    with subtest("does not retry the failed path, even if the profile looks older"):
        assert run() == 0
        assert tries("cutoff") == 1
        mars.succeed(f"touch -h -d @{before} {profile}")
        assert run() != 0
        assert tries("cutoff") == 1
        assert variant() == "original"

    with subtest("a newer deploy after a failure still applies, off the timer"):
        mars.sleep(2)
        record("good")
        mars.succeed(
            "mkdir -p /run/systemd/system/catch-up.timer.d",
            "printf '[Timer]\\nOnActiveSec=1s\\n' > /run/systemd/system/catch-up.timer.d/now.conf",
            "systemctl daemon-reload && systemctl restart catch-up.timer",
        )
        mars.wait_until_succeeds("grep -q good /etc/variant && ! test -e /var/lib/catch-up/attempt", timeout=120)
        mars.fail("test -e /var/lib/catch-up/failed")

    with subtest("a power cut half way through rolls back at the next start, with luna out of reach"):
        mars.sleep(2)
        record("hang")
        mars.succeed("systemctl start --no-block catch-up.service")
        mars.wait_until_succeeds("grep -q hang /etc/variant")
        mars.succeed("sync")
        mars.crash()
        luna.succeed("systemctl stop caddy.service")
        mars.start()
        mars.wait_for_unit("multi-user.target")
        assert on_profile("hang")
        assert run() != 0
        assert variant() == "good"
        assert on_profile("good")
        mars.succeed(f"grep -F {paths['hang']} /var/lib/catch-up/failed")
        luna.succeed("systemctl start caddy.service")
        mars.wait_until_succeeds("curl -fs https://${name}:${port}/nix-cache-info")
        run()
        assert variant() == "good"

    with subtest("finishes even when the new system drops the unit"):
        mars.sleep(2)
        record("removed")
        run()
        assert variant() == "removed"
        assert on_profile("removed")
        mars.fail("test -e /var/lib/catch-up/attempt")
        assert "caught up to" in mars.succeed("journalctl -u catch-up -o cat | tail -n 5")
  '';
}
