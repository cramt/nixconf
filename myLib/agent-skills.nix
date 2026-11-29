# Skill libraries and helper binaries for Claude Code
# (modules/hm-features/claude-code.nix), which symlinks them into
# ~/.claude/skills: the enumeration of each set and the exclusion list.
#
# It lives in myLib/ rather than modules/ because import-tree turns every .nix
# file under modules/ into a flake-parts module; this is a plain helper,
# imported by relative path the same way myLib/site.nix is.
{
  lib,
  pkgs,
  inputs,
}: let
  dirsIn = path:
    builtins.attrNames
    (lib.filterAttrs (_: type: type == "directory") (builtins.readDir path));

  skillsRoot = ../modules/hm-features/claude-skills;

  # Vendored rather than pinned: upstream pstack is one tree rooted at
  # `poteto-mode`, and only these ten stand alone. Each also needs its
  # `disable-model-invocation` flag stripped to fire without that dispatcher,
  # so there's nothing for a pin to track cleanly. See pstack/README.md.
  pstackDir = "${skillsRoot}/pstack";

  # mattpocock/skills nests a category level (skills/<category>/<name>), so
  # flatten two deep. Enumerating rather than listing means new upstream skills
  # arrive on `just update`; the exclusion is the only thing to maintain.
  # setup-matt-pocock-skills rewrites a repo's issue-tracker and label
  # vocabulary to match upstream's conventions, which ours don't follow.
  mattpocockExclude = ["setup-matt-pocock-skills"];
  mattpocockRoot = "${inputs.mattpocock-skills}/skills";
  # progress-engine's CLI. Exported below as well as wrapped by `scryfall`:
  # the skill runs `gauntlet test` directly, and a copy reachable only from
  # inside that wrapper read as "not installed" in four sessions out of six.
  gauntlet = inputs.progress-engine.packages.${pkgs.stdenv.hostPlatform.system}.default;
in {
  inherit gauntlet;

  # Each entry is { name; path; } where path is a store path to a skill
  # directory containing SKILL.md — the shape both agents' config wants.
  pstack =
    map (name: {
      inherit name;
      path = "${pstackDir}/${name}";
    })
    (dirsIn pstackDir);

  mattpocock =
    lib.filter (s: !(builtins.elem s.name mattpocockExclude))
    (lib.concatMap
      (category:
        map (name: {
          inherit name;
          path = "${mattpocockRoot}/${category}/${name}";
        })
        (dirsIn "${mattpocockRoot}/${category}"))
      (dirsIn mattpocockRoot));

  status = {
    name = "status";
    path = "${skillsRoot}/status";
  };

  write-like-alex = {
    name = "write-like-alex";
    path = "${skillsRoot}/write-like-alex";
  };

  gm = {
    name = "gm";
    path = "${skillsRoot}/gm";
  };

  # Two skills sharing one toolchain: `mtg` is format-agnostic (lookups, rules,
  # playtesting), `mtg-commander` layers the Commander-only parts on top of it.
  mtg = {
    name = "mtg";
    path = "${skillsRoot}/mtg/SKILL.md";
  };

  mtg-commander = {
    name = "mtg-commander";
    # A directory, not just SKILL.md: principles.md ships beside it.
    path = "${skillsRoot}/mtg-commander";
  };

  # The mtg skills lean on this helper for every card lookup, so it
  # gets a real derivation with its deps closed over rather than a bare script
  # in the skill dir: an agent that can't find `jq` would silently fall back to
  # guessing card data from memory, which is the one thing the skill forbids.
  #
  # openssl is new, for `play`: it supplies the AES-CTR keystream behind
  # reproducible seeded deals. coreutils was already load-bearing (stat, date,
  # mktemp, mv) but resolving off the ambient PATH, because
  # writeShellApplication prepends runtimeInputs rather than replacing PATH;
  # `play` adds `shuf` to that list, and a silently missing shuffler is the
  # worst failure this script could have.
  # gauntlet (from the progress-engine repo) owns decklist parsing outright. `check` and `play` used to
  # share one jq regex on the strength of a comment begging future editors not
  # to copy it; now they shell out to the same binary instead, which is the only
  # version of that guarantee a comment cannot undermine.
  scryfall = pkgs.writeShellApplication {
    name = "scryfall";
    runtimeInputs =
      (with pkgs; [curl jq gzip util-linux coreutils openssl])
      ++ [gauntlet];
    text = builtins.readFile "${skillsRoot}/mtg/scryfall.sh";
  };

  # Transcripts of Commander creators, the raw material the mtg skill's
  # distilled lessons are cited against. Same packaging reasoning as scryfall.
  mtg-lore = pkgs.writeShellApplication {
    name = "mtg-lore";
    runtimeInputs = with pkgs; [yt-dlp gawk gnugrep findutils coreutils];
    text = builtins.readFile "${skillsRoot}/mtg/mtg-lore.sh";
  };

  dm-me = {
    name = "dm-me";
    path = "${skillsRoot}/dm-me/SKILL.md";
  };

  # Packaged rather than left as a script in the skill dir so curl/jq/op are
  # closed over — the hand-rolled version needed a `nix shell` fallback.
  dm-me-bin = pkgs.writeShellApplication {
    name = "dm-me";
    runtimeInputs = with pkgs; [curl jq _1password-cli coreutils];
    text = builtins.readFile "${skillsRoot}/dm-me/dm-me.sh";
  };

  outlook = {
    name = "outlook";
    path = "${skillsRoot}/outlook/SKILL.md";
  };

  # The account secret is rendered by the NixOS side (hosts/mars), which
  # home-manager can't see, hence the shared path from myLib/secrets.nix.
  outlook-browser = pkgs.writeShellApplication {
    name = "outlook-browser";
    runtimeInputs = with pkgs; [agent-browser nodejs jq oath-toolkit coreutils];
    text =
      ''
        CREDS_FILE=${(import ./secrets.nix).dir}/m365Account
        STUB=${skillsRoot + "/outlook/webauthn-stub.mjs"}
      ''
      + builtins.readFile "${skillsRoot}/outlook/outlook-browser.sh";
  };

  inherit (pkgs) agent-browser;
}
