{ lib, config, myLib, inputs, ... }:
let
  hostsDir = ../../hosts;

  # hosts/ holds exactly the NixOS hosts — one directory each — so the fleet is
  # discovered rather than listed. Adding a machine is "make the folder".
  hostNames = builtins.attrNames (
    lib.filterAttrs (_: type: type == "directory") (builtins.readDir hostsDir)
  );

  knobsFor = name: hostsDir + "/${name}/host.nix";
  site = import ../../myLib/site.nix;
  ciRunners = import ../../myLib/ci-runners.nix;

  # Resolved here rather than by peeking at other hosts' nixosConfigurations,
  # which would make every host evaluate every other host. Peers dial each
  # other over the tailnet, so a member off the home network still builds.
  buildPool = lib.mapAttrs
    (_: host: host.builder // { address = host.tailnetAddress; })
    (lib.filterAttrs (_: host: host.builder != null) config.nixosHosts);
in
{
  options.nixosHosts = lib.mkOption {
    type = lib.types.attrsOf (lib.types.submodule ({ name, ... }: {
      options = {
        config = lib.mkOption {
          type = lib.types.path;
          default = hostsDir + "/${name}/configuration.nix";
          description = "Path to the host's configuration.nix";
        };
        nixpkgs = lib.mkOption {
          type = lib.types.unspecified;
          default = inputs.nixpkgs;
          description = "Which nixpkgs flake to build the system from. Override per-host to match a vendor cache (e.g. nixos-raspberrypi).";
        };
        tailnetAddress = lib.mkOption {
          type = lib.types.str;
          default = "${name}.${site.tailnet_domain}";
          description = "The host's MagicDNS name on the fleet tailnet (myNixOS.services.tailscale). Deploys and the build pool dial this, so both work off the LAN, and no router DNS lease can point it at a dead address.";
        };
        ciRunner = lib.mkOption {
          type = lib.types.nullOr (lib.types.enum (lib.attrValues ciRunners));
          default = null;
          description = "GitHub Actions runner CI builds this host's toplevel on (modules/flake/ci.nix). null = the runner for its build platform, from myLib/ci-runners.nix.";
        };
        builder = lib.mkOption {
          type = lib.types.nullOr (lib.types.submodule {
            options = {
              maxJobs = lib.mkOption {
                type = lib.types.ints.positive;
                description = "Concurrent builds the rest of the pool may run here.";
              };
              speedFactor = lib.mkOption {
                type = lib.types.ints.positive;
                default = 1;
                description = "Relative per-job speed; Nix prefers the higher one among equally loaded builders.";
              };
              systems = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [ "x86_64-linux" ];
              };
              features = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                # builder-rpc-v0: every member's daemon takes pipelined
                # derivations (modules/networking/build-pool.nix).
                default = [ "nixos-test" "benchmark" "big-parallel" "kvm" "builder-rpc-v0" ];
              };
              spare = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = "Someone's desktop: triskaidekaphile lends it only what its owner leaves idle (a spare, not a store), and its owner can stop builds there with `triskaidekaphile nah`.";
              };
              # On for every member since triskaidekaphile 0a68588: callisto
              # went first (22ec23b6), and the one thing against it, h2
              # ending the connection under chatty build logs, is fixed. A
              # grpc connection opens in ~25 ms against ~390 over ssh-ng, and
              # an ssh burst at a run's start once lost saturn to sshd's
              # MaxStartups (triskaidekaphile docs/explanation/grpc.md).
              grpc = lib.mkOption {
                type = lib.types.bool;
                default = true;
                description = "Also serve the store over nix-grpc-store's gRPC daemon (modules/networking/build-pool.nix), which triskaidekaphile on the other members dials (grpc://) instead of ssh-ng://.";
              };
              # Doubles as the client identity: the daemon (root) authenticates
              # with the host key, so there's no builder keypair to provision.
              hostKey = lib.mkOption {
                type = lib.types.str;
                default = lib.fileContents (hostsDir + "/${name}/ssh_host_ed25519_key.pub");
                description = "The host's ed25519 SSH host public key.";
              };
            };
          });
          default = null;
          description = "Join the build pool: offload builds to the other members and accept theirs. null = not a member.";
        };
      };
    }));
    default = {};
    description = "Mapping of hostname to NixOS configuration entrypoint";
  };

  config = {
    # Every field defaults off the directory name, so a host only needs a
    # host.nix when it deviates (eros builds from the rpi vendor nixpkgs).
    nixosHosts = lib.genAttrs hostNames (name:
      lib.optionalAttrs (builtins.pathExists (knobsFor name))
        (import (knobsFor name) { inherit inputs; }));

    flake.nixosConfigurations = lib.mapAttrs
      (name: host: myLib.mkSystem (host // { inherit name buildPool; }))
      config.nixosHosts;
  };
}
