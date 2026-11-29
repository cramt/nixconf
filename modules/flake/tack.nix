# `nix run .#tack -- <cmd>`: the pin manager at the rev .tack pins, which is
# the version that wrote .tack/default.nix. nixpkgs' tack trails releases.
{inputs, ...}: {
  perSystem = {system, ...}: {
    apps.tack = {
      type = "app";
      program = "${inputs.tack.packages.${system}.tack}/bin/tack";
      meta.description = "tack, the pin manager for .tack/pins.toml";
    };
  };
}
