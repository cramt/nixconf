{
  description = "Nixos config flake";

  nixConfig = {
    extra-substituters = [
      "https://cramt.cachix.org"
      "https://nvf.cachix.org"
      "https://nixos-raspberrypi.cachix.org"
      "https://niri.cachix.org"
      "https://cache.numtide.com"
      "https://nix-community.cachix.org"
      # CI builds luna too, and cache.nixos.org has no unfree CUDA
      "https://cache.nixos-cuda.org"
      # tack (the pin manager, .tack/pins.toml) from its own CI
      "https://cache.manic.systems"
    ];
    extra-trusted-public-keys = [
      "cramt.cachix.org-1:F7DlWw50o0gCn5TxMuep2PPku+7L9dxTIarTnPaNvls="
      "nvf.cachix.org-1:GMQWiUhZ6ux9D5CvFFMwnc2nFrUHTeGaXRlVBXo+naI="
      "nixos-raspberrypi.cachix.org-1:4iMO9LXa8BqhU+Rpg6LQKiGa2lsNh/j2oiYLNOQ5sPI="
      "niri.cachix.org-1:Wv0OmO7PsuocRKzfDoJ3mulSl7Z6oezYhGhR+3W2964="
      "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g="
      "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
      "cache.nixos-cuda.org:74DUi4Ye579gUqzH4ziL9IyiJBlDpMRn9MBN8oNan9M="
      "cache.manic.systems-1:s6OZanN8Us8vRi0jVivP3qlMn0cYHBjBALKrNe5nH8s="
    ];
  };

  # No flake inputs: every pin lives in .tack/pins.toml, locked in
  # .tack/pins.lock.json, so a pin can carry patches straight from a PR URL.
  # self is the only thing the flake itself still provides.
  outputs = {self, ...}: let
    # _meta/_patched/__functor are tack's own, not pins.
    inputs = removeAttrs (import ./.tack) ["_meta" "_patched" "__functor"] // {inherit self;};
  in
    inputs.flake-parts.lib.mkFlake {inherit inputs;}
    (inputs.import-tree ./modules);
}
