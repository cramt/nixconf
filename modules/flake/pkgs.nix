# perSystem's `pkgs`. flake-parts takes it from inputs'.nixpkgs, which it builds
# from self.inputs, and that's empty since every pin moved to tack (flake.nix).
# Same nixpkgs it would have picked, read off the tack pin instead.
{ inputs, ... }: {
  perSystem = { system, ... }: {
    _module.args.pkgs = inputs.nixpkgs.legacyPackages.${system};
  };
}
