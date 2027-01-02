# my-nixpkgs' services.t3code.path default puts /run/current-system/sw/bin
# ahead of /run/wrappers/bin, and every agent T3 spawns inherits that PATH (the
# Claude Code shell snapshot keeps it too). NixOS ships sudo, su, mount,
# newuidmap, fusermount3, pkexec and op in sw/bin as well, without their
# setuid/setgid bit, so agents got "sudo: /run/current-system/sw/bin/sudo must
# be owned by uid 0 and have the setuid bit set" and the like instead of the
# wrappers. Same order as the systemd user manager's DefaultEnvironment.
# Remove once my-nixpkgs' modules/t3code.nix default lists /run/wrappers/bin first.
{ ... }: {
  flake.nixosModules."services.t3code-path" = { config, lib, ... }: let
    user = config.services.t3code.user;
  in {
    config = lib.mkIf config.services.t3code.enable {
      services.t3code.path = [
        "/run/wrappers/bin"
        "/home/${user}/.nix-profile/bin"
        "/etc/profiles/per-user/${user}/bin"
        "/run/current-system/sw/bin"
        "/nix/var/nix/profiles/default/bin"
      ];
    };
  };
}
