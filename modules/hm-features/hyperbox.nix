{ inputs, ... }: let
  secrets = import ../../myLib/secrets.nix;
  # Per user: op-secrets renders one file per secret, and each user's copy has to be
  # theirs, since Hyperbox refuses a client file anyone else can read.
  secretName = user: "hyperboxGoogleEnv-${user}";
in {
  # The Nix build carries no Google OAuth client (upstream keeps its secret out of the
  # public flake, nix/package.nix), so Google sign-in and Calendar fail without one
  # until it's given its own: a "Desktop app" client in GCP project
  # lateral-booking-518310-e5, in Testing with alex.cramt@gmail.com as test user.
  # Hyperbox reads it from ~/.hyperbox/google.env (KEY=VALUE lines, mode 600, symlinks
  # followed), which is the 1Password field verbatim.
  hmModules.features.hyperbox = { config, lib, pkgs, ... }: {
    options.myHomeManager.hyperbox.enable = lib.mkEnableOption "myHomeManager.hyperbox";
    config = lib.mkIf config.myHomeManager.hyperbox.enable {
      home.packages = [ inputs.hyperbox.packages.${pkgs.stdenv.hostPlatform.system}.default ];
      home.file.".hyperbox/google.env".source =
        config.lib.file.mkOutOfStoreSymlink "${secrets.dir}/${secretName config.home.username}";
    };
  };

  flake.nixosModules."desktop.hyperbox" = { config, lib, ... }: let
    users = lib.filterAttrs
      (_: u: lib.attrByPath [ "myHomeManager" "hyperbox" "enable" ] false u)
      config.home-manager.users;
  in {
    config.myNixOS.secrets = lib.mapAttrs' (user: _: lib.nameValuePair (secretName user) {
      reference = "op://Homelab/Hyperbox Google OAuth/googleEnv";
      owner = user;
      mode = "0600";
    }) users;
  };
}
