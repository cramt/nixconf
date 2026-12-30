{
  lib,
  stdenvNoCC,
  fetchurl,
  makeWrapper,
  installShellFiles,
  nodejs_24,
  libsecret,
}:
# src, the TanStack Source CLI (https://source.tanstack.com). Upstream ships it
# as `curl .../install | sh`, which drops three files in ~/.source/bin and
# patches rc files. We fetch the same three files instead.
#
# The /cli/ URLs are unversioned and get overwritten on every release (a
# per-commit path 404s), so these hashes break on a fresh fetch once upstream
# releases; hestia keeps serving the pinned copy until then. To bump: download
# /cli/release.json, check its signature with the node block in /install
# (RELEASE_CHECK), and copy the sha256s from its manifest.
let
  commit = "b82a7b431c66bd7d258f35636bfb4166caa234a7";
  file = name: hash:
    fetchurl {
      url = "https://source.tanstack.com/cli/${name}";
      inherit hash;
    };
in
  stdenvNoCC.mkDerivation {
    pname = "tanstack-source";
    version = "0-unstable-${builtins.substring 0 9 commit}";

    srcs = [];
    dontUnpack = true;
    nativeBuildInputs = [makeWrapper installShellFiles];

    entry = file "src-entry.mjs" "sha256-p51FbW8qylbtFFgvPOxfESU7Sr01HM3rsP2ZdbkMd78=";
    bundle = file "src-main.mjs" "sha256-AnHIgjFkwOvErgdSRCnilPVPon6Pxo78AG989Ga4ozE=";
    jq = file "jq.wasm" "sha256-GNijlV0hL+3VBl44BROX4wQb/8Vd4J+DrqCunajLR9s=";

    # The entry imports ./src-main.mjs and loads ./jq.wasm, so all three share
    # a folder, named the way the installer names them.
    #
    # The runner keeps its credentials in the OS store, which on Linux it
    # reaches by shelling out to secret-tool.
    #
    # `src update` would rewrite files in the store, so its nag is off; a bump
    # is a hash change here.
    installPhase = ''
      runHook preInstall
      d=$out/lib/tanstack-source
      install -Dm644 $entry $d/src.mjs
      install -Dm644 $bundle $d/src-main.mjs
      install -Dm644 $jq $d/jq.wasm
      makeWrapper ${lib.getExe nodejs_24} $out/bin/src \
        --add-flags $d/src.mjs \
        --set-default SRC_NO_UPDATE_NOTIFIER 1 \
        ${lib.optionalString stdenvNoCC.hostPlatform.isLinux "--prefix PATH : ${lib.makeBinPath [libsecret]}"}
      export HOME=$TMPDIR
      for sh in bash zsh fish; do
        $out/bin/src completion --shell $sh > src.$sh
      done
      installShellCompletion src.{bash,zsh,fish}
      runHook postInstall
    '';

    meta = {
      description = "TanStack Source CLI";
      homepage = "https://source.tanstack.com";
      mainProgram = "src";
      platforms = lib.platforms.all;
    };
  }
