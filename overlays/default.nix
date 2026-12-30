inputs: [
  inputs.nur.overlays.default

  # Exposes niri-stable/niri-unstable and xwayland-satellite-stable/-unstable
  # under pkgs.*. We use niri-stable (v25.08) + xwayland-satellite-stable, which
  # have niri's integrated xwayland-satellite support (no manual DISPLAY juggling).
  inputs.niri-flake.overlays.niri

  # noctalia 5.x (native Wayland+GLES rewrite, no longer quickshell). Exposes
  # `pkgs.noctalia` (v5) — distinct from nixpkgs' older quickshell-based
  # `pkgs.noctalia-shell` (4.7.x), which is left untouched. We consume pkgs.noctalia
  # and feed it to home-manager's own programs.noctalia module. The v5
  # shell avoids the quickshell layer-shell-over-IPC crash that cosmic-comp
  # triggers on multi-output setups.
  inputs.noctalia-shell.overlays.default

  # pkgs.vintagestoryPackages.<version>. Client (saturn) and server (luna) both
  # use .latest so a `just update` moves them together.
  inputs.vintagestory-nix.overlays.default

  # Pre-unlock the gpg agent by signing a throwaway payload before the TUI takes
  # over, so signing a commit from inside lazygit never needs a pinentry prompt
  # mid-TUI. Shadows pkgs.lazygit so every consumer gets the wrapper.
  (final: prev: {
    lazygit = prev.writeScriptBin "lazygit" ''
      echo 'a' | ${prev.gnupg}/bin/gpg --sign -u alex.cramt@gmail.com > /dev/null && ${prev.lazygit}/bin/lazygit
    '';
  })

  # Permanent preference, not a workaround: the patch zeroes SSD_HEIGHT (36 -> 0)
  # so cosmic-comp draws no server-side title bar on windows it decorates itself.
  # Nothing upstream to track — COSMIC has no setting for this.
  # doCheck disables rustPlatform's default (nixpkgs sets nothing) — the reason
  # predates this comment and isn't recorded; drop the line on the next COSMIC
  # bump and see whether the check phase actually passes.
  (final: prev: {
    cosmic-comp = prev.cosmic-comp.overrideAttrs (old: {
      patches =
        (old.patches or [])
        ++ [
          ../patches/no_ssd.patch
          # Workaround: a failed window capture (e.g. a game's XWayland window briefly at
          # 65535x0) calls remove_session on a surface that never had a capture session,
          # and its .unwrap() panics, taking the whole session down.
          # https://github.com/pop-os/cosmic-comp/issues/2383 — drop once remove_session
          # stops unwrapping ImageCopySessionsData upstream (the patch will fail to apply).
          ../patches/cosmic-comp-image-copy-remove-session.patch
        ];
      doCheck = false;
    });
  })

  # cosmic-ctl's CLI tests are unit tests that find the binary through
  # assert_cmd's cargo_bin, which needs CARGO_BIN_EXE_cosmic-ctl and that cargo
  # only sets for integration tests; the newer cargo in nixpkgs dropped the
  # target-dir fallback. https://github.com/cosmic-ext-orbit/cosmic-ctl/issues/15,
  # nixpkgs https://github.com/NixOS/nixpkgs/issues/609012. Drop once either
  # closes (the tests move to tests/ or nixpkgs skips them).
  (final: prev: {
    cosmic-ext-ctl = prev.cosmic-ext-ctl.overrideAttrs (old: {
      checkFlags = (old.checkFlags or []) ++ ["--skip=tests::cli::"];
    });
  })

  (import ./local-packages.nix).overlay

  # pkgs.determinate-nix: nix-src's own build on its own nixpkgs (see its pin).
  # Only exists where nix-src builds natively, which is where nixos-default.nix
  # picks it.
  (final: prev: {
    determinate-nix = inputs.nix-src.packages.${final.stdenv.hostPlatform.system}.default;
  })

  # pkgs.felix from Felix's own package.nix: Lix's recipe, which knows how to
  # cross-compile (nixpkgs' lix recipes fail at configure for venus' armv7l).
  # Its scope is spliced for cross, which only works with the overlay applied
  # to a whole nixpkgs, so it gets a private instance: applying it to the
  # system pkgs would rebuild everything that links nix against Felix.
  #
  # LLVM 22, not nixpkgs' default 23: 23's new hand-written
  # compiler-rt/lib/builtins/arm/divdf3.S
  # (https://github.com/llvm/llvm-project/pull/179923) doesn't assemble with GNU
  # as ("syntax error -- `ldr r6,=(.L_reciptbl-0x80)-(.L_get_reciptbl+8)'"),
  # and the armv7l clang's compiler-rt-libc is cross-built with gcc. Nothing
  # filed upstream as of 2026-12-30. Drop both _22s once a cross
  # compiler-rt-libc for armv7l builds with the default llvmPackages.
  (final: prev: {
    felix = let
      felixPkgs = import inputs.nixpkgs {
        localSystem = final.stdenv.buildPlatform;
        crossSystem = final.stdenv.hostPlatform;
        overlays = [
          (_: p: {clangStdenv = p.llvmPackages_22.stdenv;})
          inputs.felix.overlays.default
        ];
      };
    in
      felixPkgs.lix.override {llvmPackages = felixPkgs.llvmPackages_22;};
  })

  # Zed's Delta agent, as `zed-delta` (`delta` is git-delta).
  inputs.delta-nix.overlays.default

  (final: prev: {
    # Zed extensions that aren't in its registry, so `programs.zed-editor.extensions`
    # can't reach them. Prebuilt here into Zed's installed-extension layout and
    # symlinked in by modules/hm-features/zed.nix. See packages/mkZedExtension.nix.
    mkZedExtension = prev.callPackage ../packages/mkZedExtension.nix {
      rustToolchain = let
        fenix = inputs.fenix.packages.${prev.stdenv.hostPlatform.system};
      in
        fenix.combine [
          fenix.stable.rustc
          fenix.stable.cargo
          fenix.targets.wasm32-wasip2.stable.rust-std
        ];
    };

    zed-spade = final.mkZedExtension {src = inputs.zed-spade;};
    zed-vixen = final.mkZedExtension {src = inputs.vixen-zed;};

    # tack from its own repo, not nixpkgs': .tack/default.nix is written by
    # the version that locked it, and nixpkgs trails releases.
    inherit (inputs.tack.packages.${final.stdenv.hostPlatform.system}) tack;
  })

  # Everything in cramt/my-nixpkgs. Its t3code is built from upstream
  # nightlies with no provider wrapper, so t3code spawns the home-manager
  # agents; the fleet's servers run its t3code-fork instead
  # (modules/services/t3code-fleet.nix).
  #
  # packages/ is for what isn't there. A name in both would mean two copies
  # with one silently winning, so that fails eval instead.
  (final: prev: let
    mine = inputs.my-nixpkgs.overlays.default final prev;
    both = builtins.filter (n: mine ? ${n}) (import ./local-packages.nix).names;
  in
    assert both == [] || throw "packages/ and my-nixpkgs both define ${builtins.concatStringsSep ", " both}: keep one (my-nixpkgs, unless it's nixconf-only)";
      mine)

  # niri-stable (v25.08) links libdisplay-info-sys 0.2.2, which only binds a
  # system libdisplay-info of the same major.minor. nixpkgs dropped
  # `libdisplay-info_0_2` (keeping only _0_3 and the current 0.4) and left a
  # *throwing* alias in its place, so niri-flake's `libdisplay-info_0_2 ?
  # libdisplay-info` fallback never fires — callPackage still finds the
  # attribute — and its `assert libdisplay-info_0_2.version == "0.2.0"` blows up
  # during eval of every host with niri enabled. Rebuilding 0.2.0 (rather than
  # pointing at _0_3) is deliberate: 0.3 would be an ABI mismatch for the crate.
  # Upstream: https://github.com/sodiboo/niri-flake/issues/1851, fix in flight as
  # https://github.com/sodiboo/niri-flake/pull/1853, which resurrects 0.2.0 the
  # same way. Remove once that PR lands and our niri-flake pin includes it.
  (final: prev: {
    libdisplay-info_0_2 = prev.libdisplay-info.overrideAttrs {
      version = "0.2.0";
      src = prev.fetchFromGitLab {
        domain = "gitlab.freedesktop.org";
        owner = "emersion";
        repo = "libdisplay-info";
        rev = "0.2.0";
        hash = "sha256-6xmWBrPHghjok43eIDGeshpUEQTuwWLXNHg7CnBUt3Q=";
      };
    };
  })

  # ffmpeg 9.0 dropped AVVulkanDeviceContext's queue_family_decode_index /
  # nb_decode_queues fields, which moonlight 6.1.0's plvk.cpp still reads, so it
  # fails to compile against the default ffmpeg. Upstream took the same fix in
  # https://github.com/NixOS/nixpkgs/pull/552212 (merged 2026-08-13), wiring
  # ffmpeg_8 straight into the package and dropping the `ffmpeg` argument.
  # Our main nixpkgs now carries that commit, but eros builds from nixpkgs-rpi,
  # which does not — so the override is still needed there and throws
  # everywhere else. Hence the argument probe; drop the whole block once
  # nixpkgs-rpi catches up and the probe is false on every host.
  # final, not prev: eros applies nixos-raspberrypi's overlays after this one,
  # which swap in the Pi-accelerated `ffmpeg-rpi` (already 8.x, so it was never
  # broken). Reading through `final` keeps eros on ffmpeg-rpi and leaves its
  # moonlight derivation bit-identical; `prev` would silently downgrade the TV
  # kiosk to a generic ffmpeg and force an aarch64 rebuild.
  (final: prev: {
    # Conditional on the value, not on the attrset: gating the attribute itself
    # forces moonlight-qt while the overlay's names are still being computed,
    # which is infinite recursion.
    moonlight-qt =
      if prev.moonlight-qt.override.__functionArgs or {} ? ffmpeg
      then prev.moonlight-qt.override {ffmpeg = final.ffmpeg_8;}
      else prev.moonlight-qt;
  })

  # writeNu's syntax check (nixpkgs 772d673fc0, https://github.com/NixOS/nixpkgs/pull/526412)
  # runs a wrapper whose shebang is the *host* nushell. On venus (cross-built
  # armv7l from x86) the kernel can't exec it, bash falls back to reading it as
  # shell, and every writeNu script dies with "def: command not found". Same
  # check, run by buildPackages' nushell; the script's own shebang stays on the
  # host one. Only applied when cross, so native hosts keep upstream's
  # derivations. Drop once nixpkgs builds the check from buildPackages itself.
  (final: prev:
    prev.lib.optionalAttrs (!prev.stdenv.buildPlatform.canExecute prev.stdenv.hostPlatform) {
      writers = let
        w = prev.writers;
        interpreter = "${prev.lib.getExe final.nushell} --no-config-file\n";
        check =
          w.makeScriptWriter {
            interpreter = "${prev.lib.getExe final.buildPackages.nushell} --no-config-file\n";
          } "nu-check-wrapper" "def main [path] { nu-check --debug $path }";
        writeNu = name: argsOrScript:
          if prev.lib.isAttrs argsOrScript && !prev.lib.isDerivation argsOrScript
          then w.makeScriptWriter ({inherit check;} // argsOrScript // {inherit interpreter;}) name
          else writeNu name {} argsOrScript;
      in
        w
        // {
          inherit writeNu;
          writeNuBin = name: writeNu "/bin/${name}";
        };
    })

  # nano 9.4 ships gnulib's open.c from its 2026-11-25 regression, which dropped
  # <unistd.h> and so fails on close() wherever rpl_open gets compiled. Natively
  # it never is; cross-configure (venus) guesses "no working fcntl.h" and
  # replaces open. Seed glibc's native answer instead. Fixed in gnulib by
  # https://git.savannah.gnu.org/cgit/gnulib.git/commit/?id=c73ea2687f88759a7f68f6f8a881b458b85520bd;
  # drop once nixpkgs' nano is a release newer than 9.4.
  (final: prev:
    prev.lib.optionalAttrs (!prev.stdenv.buildPlatform.canExecute prev.stdenv.hostPlatform) {
      nano = prev.nano.overrideAttrs (old: {
        configureFlags = (old.configureFlags or []) ++ ["gl_cv_header_working_fcntl_h=yes"];
      });
    })

  # The armv7l clang's compiler-rt-libc is cross-built with gcc, and LLVM 23's
  # new hand-written arm/divdf3.S (https://github.com/llvm/llvm-project/pull/179923)
  # doesn't assemble with GNU as ("syntax error -- `ldr r6,=(.L_reciptbl-0x80)-...").
  # COMPILER_RT_ARM_OPTIMIZED_FP=OFF builds the generic C routines instead.
  # venus' systemd needs that clang through rust-bindgen. Nothing filed
  # upstream as of 2026-12-30; drop once compiler-rt-libc cross-builds for
  # armv7l without it. Felix's private nixpkgs doesn't get our overlays, so
  # it pins LLVM 22 instead (above).
  (final: prev:
    prev.lib.optionalAttrs (prev.stdenv.hostPlatform.isAarch32 && !prev.stdenv.buildPlatform.canExecute prev.stdenv.hostPlatform) {
      llvmPackages_23 = prev.llvmPackages_23.overrideScope (_: p: {
        compiler-rt-libc = p.compiler-rt-libc.overrideAttrs (old: {
          cmakeFlags = (old.cmakeFlags or []) ++ ["-DCOMPILER_RT_ARM_OPTIMIZED_FP=OFF"];
        });
      });
    })

  (final: prev: {
    docker = prev.docker.override {
      buildxSupport = true;
    };
  })
]
