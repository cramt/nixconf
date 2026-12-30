{ inputs, ... }: {
  hmModules.default = { pkgs, lib, config, ... }:
  let
    types_float = lib.mkOptionType {
      name = "float";
      check = builtins.isFloat;
    };
  in {
    imports = [
      inputs.nvf.homeModules.default
      inputs.zen-browser.homeModules.beta
      inputs.nixcord.homeModules.nixcord
      inputs.hyprshell.homeModules.hyprshell
      # niri-flake's homeModules.config is injected into home-manager.sharedModules
      # by its nixosModule (see modules/desktop/niri.nix); importing it here too
      # would double-declare programs.niri.* and conflict.
      # noctalia's own homeModules.default is NOT imported: home-manager
      # upstreamed the same module (nix-community/home-manager#9757), and both
      # declare programs.noctalia.*, which is a duplicate-option eval error.
      # HM's copy is the flake module verbatim apart from validateConfig ->
      # checkConfig (we set neither) and package defaulting to pkgs.noctalia.
      # Re-add the flake module — with disabledModules on HM's — only if
      # noctalia starts shipping options HM's copy lacks.
      {
        # We run home-manager master against nixos-unstable, whose version
        # number moves ahead of HM's release tag, so the mismatch is expected.
        home.enableNixpkgsReleaseCheck = false;
      }
      ({ lib, config, ... }: {
        # home-manager stopped inferring cursor generation from
        # `home.pointerCursor.{name,package}` being set and will drop the
        # implicit path (nix-community/home-manager#6492); stylix's HM cursor
        # module still only sets those. Declare the enable here so cursors keep
        # generating instead of silently vanishing on a future HM bump.
        # Remove once stylix sets `home.pointerCursor.enable` itself.
        config = lib.mkIf config.stylix.enable {
          home.pointerCursor.enable = true;
        };
      })
      {
        # Discord is Phoenix with no client mod (hm-features/discord-phoenix.nix),
        # so stylix's Discord themes have nothing to load them. Off on every
        # host, not just graphical ones: the nixcord target reads nixcord's
        # legacy discord.{vencord,equicord}.enable, which have no default
        # since nixcord 808b414 and fail eval wherever nixcord is imported.
        # Back on if we ever set discord.phoenix.clientMod.
        stylix.targets = {
          nixcord.enable = false;
          vencord.enable = false;
          vesktop.enable = false;
        };
      }
      ({ lib, config, ... }: {
        config = lib.mkIf (config.stylix.enable && config.programs.neovide.enable) {
          stylix.targets.neovide.enable = lib.mkForce false;
          programs.neovide.settings.font = {
            normal = [ config.stylix.fonts.monospace.name ];
            size = config.stylix.fonts.sizes.terminal;
          };
          programs.neovim.initLua = ''
            if vim.g.neovide then
              vim.g.neovide_normal_opacity = ${toString config.stylix.opacity.terminal}
            end
          '';
        };
      })
      {
        options.myHomeManager.monitors = lib.mkOption {
          type = lib.types.listOf (
            lib.types.submodule {
              options = {
                workspace = lib.mkOption { type = lib.types.ints.unsigned; };
                transform = lib.mkOption { type = lib.types.ints.unsigned; };
                refresh_rate = lib.mkOption { type = lib.types.nullOr types_float; default = null; };
                port = lib.mkOption { type = lib.types.str; };
                name = lib.mkOption { type = lib.types.str; };
                # Declared rather than left to the compositor's own state, so
                # saturn's Windows (modules/flake/windows.nix) converts the
                # pointer speed at the scale Linux actually runs.
                scale = lib.mkOption { type = types_float; default = 1.0; };
                pos = lib.mkOption {
                  type = lib.types.submodule {
                    options = {
                      x = lib.mkOption { type = lib.types.int; };
                      y = lib.mkOption { type = lib.types.int; };
                    };
                  };
                };
                res = lib.mkOption {
                  type = lib.types.submodule {
                    options = {
                      width = lib.mkOption { type = lib.types.ints.unsigned; };
                      height = lib.mkOption { type = lib.types.ints.unsigned; };
                    };
                  };
                };
              };
            }
          );
        };
        # Pointer and key repeat, the one definition tezzeret's config
        # (modules/hm-features/tezzeret.nix) and saturn's Windows
        # (defenestrate's cosmic.compositor, modules/flake/windows.nix) both
        # derive from. Under cosmic-comp's names because that's what
        # defenestrate's schema takes.
        options.myHomeManager.input = {
          input_default = {
            state = lib.mkOption {
              type = lib.types.enum [ "Enabled" "Disabled" ];
              default = "Enabled";
            };
            acceleration = {
              profile = lib.mkOption {
                type = lib.types.enum [ "Flat" "Adaptive" ];
                default = "Flat";
              };
              speed = lib.mkOption {
                type = types_float;
                default = 0.6042271248762552;
                description = "libinput's pointer speed, -1 to 1.";
              };
            };
          };
          xkb_config = {
            repeat_delay = lib.mkOption { type = lib.types.ints.positive; default = 600; };
            repeat_rate = lib.mkOption { type = lib.types.ints.positive; default = 25; };
          };
        };
      }
    ];
    nixpkgs = {
      overlays = import ../../overlays inputs;
      config = {
        allowUnfree = true;
      };
    };
  };
}
