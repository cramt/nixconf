# A host trusts its own committed host key, so `ssh root@<this host>` (how an
# agent gets root: sudo wants a password) works from the host itself. The
# build pool's known_hosts only lists peers, and on callisto the agent's
# `ssh root@callisto` died on "Host key verification failed" (2027-01-02).
# Hosts without a committed key keep trust-on-first-use.
{ ... }: {
  flake.nixosModules."networking.self-known-host" = { config, lib, hostDir, ... }:
    let
      keyFile = hostDir + "/ssh_host_ed25519_key.pub";
      site = import ../../myLib/site.nix;
      name = config.networking.hostName;
    in
    lib.mkIf (builtins.pathExists keyFile) {
      programs.ssh.knownHosts."${name}-self" = {
        hostNames = [ name "${name}.${site.tailnet_domain}" "localhost" "127.0.0.1" "::1" ];
        publicKey = lib.fileContents keyFile;
      };
    };
}
