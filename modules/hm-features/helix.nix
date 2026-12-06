{ ... }: {
  hmModules.features.helix = { config, lib, pkgs, ... }: {
    options.myHomeManager.helix.enable = lib.mkEnableOption "myHomeManager.helix";
    config = lib.mkIf config.myHomeManager.helix.enable {
      # Theme and transparency come from stylix's helix target, which strips the
      # background whenever terminal opacity isn't 1.0, same as nvf's transparentBackground.
      programs.helix = {
        enable = true;
        # Wrapped onto hx's PATH only, so a devshell's toolchain-matched server
        # (rust-analyzer especially) still wins when it's on PATH first.
        extraPackages = with pkgs; [
          nil
          alejandra
          rust-analyzer
          markdown-oxide
          bash-language-server
          typescript-language-server
          vscode-langservers-extracted
          tailwindcss-language-server
          taplo
        ];
        settings = {
          editor = {
            line-number = "absolute";
            cursorline = true;
            bufferline = "multiple";
            color-modes = true;
            # nvf yanks to unnamedplus; same here, so y/p talk to the system clipboard
            default-yank-register = "+";
            end-of-line-diagnostics = "hint";
            inline-diagnostics.cursor-line = "warning";
            lsp.display-inlay-hints = true;
            cursor-shape = { insert = "bar"; normal = "block"; select = "underline"; };
            indent-guides = { render = true; character = "▏"; };
            # neo-tree shows dotfiles but hides gitignored; match that in pickers and the explorer
            file-picker.hidden = false;
            soft-wrap.enable = false;
          };
          # Same leader muscle memory as neovim.nix and zed.nix. space w/c replace
          # helix's window menu and comment toggle; those stay on ctrl-w and ctrl-c.
          keys = let
            shared = {
              space = {
                w = ":write";
                q = ":quit";
                Q = ":quit-all";
                c = ":buffer-close";
                C = ":buffer-close!";
              };
              H = "goto_previous_buffer";
              L = "goto_next_buffer";
              C-h = "jump_view_left";
              C-j = "jump_view_down";
              C-k = "jump_view_up";
              C-l = "jump_view_right";
            };
          in {
            normal = shared;
            select = shared // {
              tab = "indent";
              S-tab = "unindent";
            };
          };
        };
        languages = {
          language-server = {
            nil.config.nil = {
              formatting.command = ["alejandra" "--quiet" "--"];
              nix.flake.autoArchive = true;
            };
            # wikilinks/backlinks across a notes folder, same server zed.nix uses
            markdown-oxide.command = "markdown-oxide";
          };
          language = [
            { name = "nix"; auto-format = true; language-servers = ["nil"]; }
            { name = "markdown"; language-servers = ["markdown-oxide"]; }
          ];
        };
      };
    };
  };
}
