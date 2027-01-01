#!/usr/bin/env bash
# Scryfall bulk-data helper for the mtg and mtg-commander skills.
#
# Everything here exists to keep an agent off the per-card search API. Scryfall
# asks for <10 req/s with a 50-100ms gap between calls; resolving a 100-card
# decklist one request at a time is slow, rude, and gets rate limited. The bulk
# files are the sanctioned way to ask about every card at once.
set -euo pipefail

CACHE="${SCRYFALL_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/scryfall}"
# Bulk files rebuild roughly daily; Scryfall explicitly asks callers not to
# re-download them more often than that.
MAX_AGE_SECONDS=$((24 * 60 * 60))
UA="nixconf-mtg-skill/1.0"

mkdir -p "$CACHE"
INDEX="$CACHE/index.json"
TAGS="$CACHE/tags.json"

# Game state for `play` lives outside the cache on purpose: the cache is
# disposable (it's a mirror of Scryfall's bulk files and gets rebuilt daily),
# a game in progress is not.
STATE="${SCRYFALL_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/scryfall/games}"

# Decklist parsing lives in `gauntlet`, not here.
#
# `check` and `play` must agree on what a decklist *is* — a disagreement means a
# deck validates at 100 cards and then deals a different 100 — and the only way
# to guarantee that is one implementation, rather than one regex plus a comment
# begging future editors not to copy it.
#
# It also decides `commander` and `outside` per entry and emits them as fields,
# so the fiddly rules live in one place: a companion is a 101st card (CR 903.11),
# "Sticker Package" is emphatically not a sideboard, and a multi-category line
# has to be tested per category or `[Ramp,Commander{top}]` stops being a
# commander.
parse_decklist() {
  [[ -r ${1:-} ]] || die "cannot read decklist: ${1:-}"
  gauntlet parse "$1" || die "could not parse $1 — see the error above"
}

# Name normalisation, which must match how `sync` built the index or every
# lookup misses. Prepended to the jq programs that consult it.
JQ_PRELUDE=$(
  cat <<'JQ'
def keyname: ascii_downcase | gsub("^\\s+|\\s+$"; "");
JQ
)

# Manabase reading, shared by `check` and `lands`. Agents build manabases from
# memory (precon gainlands, zero MDFCs) because nothing measured them; these
# defs are what does now. Heuristics over oracle text, so they report rather
# than fail the verdict.
MANA_PRELUDE=$(
  cat <<'JQ'
def front_type: .type_line | split(" // ")[0];
def is_land: front_type | test("\\bLand\\b");
# A spell on the front, a land on the back, chosen on play (modal_dfc, not a
# transform card that flips on a condition): counts toward land drops and
# costs no spell slot. Pathways are Land // Land and stay plain lands.
def is_mdfc: .layout == "modal_dfc" and (is_land | not)
  and (.type_line | split(" // ")[1:] | any(test("\\bLand\\b")));
def landish: is_land or is_mdfc;
# Supertypes stack, so a snow basic reads "Basic Snow Land": match the word, not "Basic Land".
def is_basic: front_type | test("\\bBasic\\b");
def basic_type: {W: "Plains", U: "Island", B: "Swamp", R: "Mountain", G: "Forest"};
def tap_status:
  if (.oracle | test("enters (the battlefield )?tapped"; "i") | not) then "untapped"
  elif (.oracle | test("tapped unless|you may pay [0-9]+ life"; "i")) then "conditional"
  else "tapped" end;
# Colours a land (or MDFC back) can make, restricted to the deck's identity:
# what its mana abilities produce (Scryfall's produced_mana), plus what it can
# fetch. Only "search *your* library" fetches: Ghost Quarter and Field of Ruin
# let the *opponent* search for a basic, which read as rainbow fixing when this
# matched any "search ... basic land".
def produces($ci):
  .oracle as $o | (.produced // []) as $made
  | if ($o | test("[Ss]earch your library[^.\\n]*basic land"))
    then $ci
    else [ $ci[] as $c | basic_type[$c] as $b | select(
        ($made | index($c))
        or ($o | test("[Ss]earch your library[^.\\n]*" + $b))) | $c ]
    end;
# Karsten counts a fetch fully for every colour it can find, and a fetch for
# "an Island card" also finds Watery Grave or a Triome. So the colours of the
# deck's own lands carrying a type it names count too, not just the basic's.
def produces($ci; $pool):
  produces($ci) as $base | .oracle as $o
  | [ basic_type[] as $b
      | select($o | test("[Ss]earch your library for an? [^.\\n]*\\b" + $b + "\\b"))
      | select($o | test("[Ss]earch your library[^.\\n]*basic") | not) | $b ] as $types
  | if ($types | length) == 0 then $base
    else ($base + [ $pool[] | select(.type_line as $t | $types | any(. as $b | $t | test("\\b" + $b + "\\b")))
                    | (.produced // [])[] | select(. as $c | $ci | index($c)) ]) | unique end;
# Karsten's 2022 table, 99-card column: coloured sources a spell of mana value
# $mv with $n pips of one colour needs to be cast on curve (assumes 41 lands).
# Rows past the table clamp to its last entry. See the mtg skill for the source.
def karsten99($mv; $n):
  if $n <= 0 then 0
  elif $n == 1 then ([19,19,19,18,16,15,14][[$mv,6]|min] // 14)
  elif $n == 2 then ([30,30,30,28,26,23,22,20][[$mv,7]|min])
  elif $n == 3 then ([36,36,36,36,33,30,28,26][[$mv,7]|min])
  else ([39,39,39,39,39,36][[$mv,5]|min]) end;
def pips($c): ((.mana_cost // "") | split(" // ")[0] // "")
  | [ scan("\\{[^}]*\\}") | select(test($c)) ] | length;
JQ
)

# House defaults for the manabase warnings. Tunable, not gospel: the point is
# that a list with a dozen taplands and no MDFCs says so out loud.
MAX_TAPPED_LANDS=4
MIN_MDFCS=4

# Alex's house bans: format-legal cards she treats as banned at every bracket.
# Not a playgroup rule — a variance one, learned from the creators
# mtg-lore syncs. Turn-one Sol Ring either wins the game on the spot or paints
# you as the table's archenemy, and neither is a fun coinflip.
# Newline-separated; override for other people's decks.
HOUSE_BANS="${MTG_HOUSE_BANS:-Sol Ring}"
# The Game Changers list's "Permanent Fast Mana" category. Scryfall flags Game
# Changers but not their category, and brackets 3-4 cap this one (3: none,
# 4: at most three), so it lives here. Source: the Dec 14 2026 brackets update,
# https://magic.wizards.com/en/news/announcements/commander-brackets-beta-update-december-14-2026
# Re-check at each panel check-in (next: 2027-03-08, 06-21, 10-04, 12-13).
FAST_MANA_GAME_CHANGERS="Ancient Tomb
Chrome Mox
Gaea's Cradle
Gemstone Caverns
Grim Monolith
Lion's Eye Diamond
Mana Vault
Mishra's Workshop
Mox Amber
Mox Diamond
Mox Opal
Serra's Sanctum"
# Bump when the index gains or changes a field; `fresh` rebuilds on mismatch.
INDEX_SCHEMA=5

die() {
  printf 'scryfall: %s\n' "$*" >&2
  exit 1
}

fresh() {
  [[ -s $1 ]] || return 1
  # An index built by an older version of this script lacks fields the newer
  # one promises; treat it as stale rather than serve nulls for a day.
  [[ $(jq -r '.schema // 0' "$1") == "$INDEX_SCHEMA" ]] || return 1
  (($(($(date +%s) - $(stat -c %Y "$1"))) < MAX_AGE_SECONDS))
}

# --- sync -------------------------------------------------------------------
# Downloads Oracle Cards (one entry per unique card, ~25MB gz — the right file
# for deckbuilding; default_cards is every *printing* and 3x the size) and
# renders a compact index holding only the fields deck work needs.
cmd_sync() {
  if [[ ${1:-} != "--force" ]] && fresh "$INDEX"; then
    printf 'index fresh (%s cards, %s)\n' \
      "$(jq -r '.cards|length' "$INDEX")" "$(jq -r .updated_at "$INDEX")" >&2
    return 0
  fi

  local raw="$CACHE/oracle-cards.jsonl" meta uri updated
  meta=$(curl -sSL --max-time 60 --retry 2 -A "$UA" -H 'Accept: application/json' \
    https://api.scryfall.com/bulk-data/oracle_cards) ||
    die "could not reach the bulk-data endpoint"
  # Scryfall serves these as gzipped JSONL: one card object per line.
  uri=$(jq -er .jsonl_download_uri <<<"$meta") || die "no jsonl_download_uri in metadata"
  updated=$(jq -r .updated_at <<<"$meta")

  echo "downloading oracle cards ($updated)..." >&2
  curl -sSL --max-time 600 -A "$UA" "$uri" | gzip -dc >"$raw.tmp" || die "bulk download failed"
  mv "$raw.tmp" "$raw"

  echo "building index..." >&2
  # `reduce inputs` streams the JSONL line by line, so peak memory is the size
  # of the finished index rather than all 150MB+ of raw card objects.
  jq -n --arg updated "$updated" --arg schema "$INDEX_SCHEMA" '
    def keyname: ascii_downcase | gsub("^\\s+|\\s+$"; "");
    # Cards exempt from singleton say so in their own rules text, so read it off
    # the card rather than keeping a hand-maintained list of Rats and Petitioners.
    # Tokens, emblems and art-series entries share names with real cards
    # (Llanowar Elves, Mutavault, Timeless Witness, and 34 others). They land
    # later in the bulk file, so an unfiltered reduce overwrites the real
    # record and `check` then reports those cards as not commander-legal.
    def playable: (.layout // "normal")
      | test("^(token|double_faced_token|emblem|art_series)$") | not;
    reduce (inputs | select(playable)) as $c ({cards: {}, oids: {}};
      {
        name: $c.name,
        ci: ($c.color_identity // []),
        commander_legal: ($c.legalities.commander // "not_legal"),
        game_changer: ($c.game_changer // false),
        type_line: ($c.type_line // ""),
        layout: ($c.layout // "normal"),
        cmc: ($c.cmc // 0),
        # Pip ratios are a manabase question; without this the agent goes to the
        # live API per card, which got this machine rate-banned once.
        mana_cost: ($c.mana_cost // (($c.card_faces // [])[0].mana_cost) // ""),
        keywords: ($c.keywords // []),
        # Kept in the index so "every card with splice onto Arcane" is a jq pass
        # rather than a hundred API calls. Both faces, for DFCs.
        oracle: (($c.oracle_text // "")
                 + (($c.card_faces // []) | map(.oracle_text // "") | join("\n"))),
        any_number: (($c.oracle_text // "")
                     | test("A deck can have any number of cards named"; "i")),
        # Nazgûl and Seven Dwarves cap at a count instead ("up to nine"), so a
        # boolean any_number flagged a legal 9x Nazgûl as a singleton violation.
        copy_limit: (($c.oracle_text // "")
                     | capture("A deck can have up to (?<n>\\w+) cards named"; "i").n
                     | ascii_downcase
                     | {"two":2,"three":3,"four":4,"five":5,"six":6,"seven":7,
                        "eight":8,"nine":9,"ten":10}[.] // tonumber?) // null,
        usd: ($c.prices.usd // null),
        # Scryfall records what the mana abilities of the card make, both
        # faces. Authoritative where reading "Add" out of oracle text guessed.
        produced: ($c.produced_mana // []),
        # Front face for DFCs: `card` and deck reviews want the body you cast.
        power: ($c.power // (($c.card_faces // [])[0].power) // null),
        toughness: ($c.toughness // (($c.card_faces // [])[0].toughness) // null),
        loyalty: ($c.loyalty // (($c.card_faces // [])[0].loyalty) // null),
        defense: ($c.defense // (($c.card_faces // [])[0].defense) // null),
        uri: $c.scryfall_uri
      } as $rec
      | .cards[($c.name | keyname)] = $rec
      # Oracle tags reference cards by oracle_id, so keep the mapping to resolve
      # them back to names without a second pass over the raw file.
      | .oids[$c.oracle_id] = $c.name
      # Split cards and MDFCs are stored as "Front // Back", but decklists (and
      # people) routinely write only the front face. Index both spellings.
      | if ($c.card_faces // [] | length) > 0
        then .cards[($c.card_faces[0].name | keyname)] //= $rec
        else . end
    )
    | {updated_at: $updated, schema: ($schema|tonumber)} + .
  ' "$raw" >"$INDEX.tmp"
  mv "$INDEX.tmp" "$INDEX"
  printf 'indexed %s names\n' "$(jq -r '.cards|length' "$INDEX")" >&2

  sync_tags "$updated"
}

# Scryfall's community Oracle tags (the `otag:` search prefix) also ship as a
# bulk file, so tag lookups need no API calls either.
sync_tags() {
  local updated=$1 raw="$CACHE/oracle-tags.jsonl" uri
  uri=$(curl -sSL --max-time 60 --retry 2 -A "$UA" -H 'Accept: application/json' \
    https://api.scryfall.com/bulk-data/oracle_tags | jq -er .jsonl_download_uri) ||
    die "could not reach the oracle-tags bulk endpoint"

  echo "downloading oracle tags..." >&2
  curl -sSL --max-time 600 -A "$UA" "$uri" | gzip -dc >"$raw.tmp" || die "tag download failed"
  mv "$raw.tmp" "$raw"

  echo "building tag index..." >&2
  jq -n --slurpfile idx "$INDEX" --arg updated "$updated" '
    ($idx[0].oids) as $oids
    | (reduce inputs as $t ({};
        .[$t.id] = {slug: $t.slug, label: $t.label,
                    description: ($t.description // ""),
                    children: ($t.child_ids // []),
                    own: [$t.taggings[]?.oracle_id]}
      )) as $byid

    # Tags are a hierarchy: `removal` itself has no taggings, its children
    # (removal-exile, removal-bounce, ...) hold them. Scryfall expands children
    # on lookup, so resolve the transitive closure here. Iterating to a fixed
    # point on a uniqued set terminates even if the graph has a cycle.
    | def closure($id):
        [$id]
        | until(
            . == ((. + (map($byid[.].children // []) | add // [])) | unique);
            (. + (map($byid[.].children // []) | add // [])) | unique
          );

    # from_entries rather than `reduce . + {…}`: the latter copies a growing
    # accumulator once per tag, which is quadratic over 4.5k tags.
    { updated_at: $updated,
      tags: ([ $byid | keys_unsorted[] as $id
               | { key: $byid[$id].slug,
                   value: {
                     label: $byid[$id].label,
                     description: $byid[$id].description,
                     cards: ([ closure($id)[] | $byid[.].own[]? | $oids[.] // empty ] | unique)
                   } } ] | from_entries)
    }
  ' "$raw" >"$TAGS.tmp"
  mv "$TAGS.tmp" "$TAGS"
  printf 'indexed %s oracle tags\n' "$(jq -r '.tags|length' "$TAGS")" >&2
}

need_index() {
  fresh "$INDEX" || cmd_sync
  [[ -s $INDEX ]] || die "no index; run: scryfall sync --force"
}

# --- lookups ----------------------------------------------------------------
cmd_card() {
  [[ $# -gt 0 ]] || die "usage: scryfall card <name>"
  need_index
  jq -er --arg n "$*" \
    '.cards[($n|ascii_downcase)] // error("no such card: \($n)")' "$INDEX"
}

# The live Game Changers list. Never hardcode this — it has been revised four
# times since launch (40 cards at launch, then Apr 2025, Oct 2025, Feb 2026).
cmd_gamechangers() {
  need_index
  jq -r '[.cards|to_entries[]|select(.value.game_changer)|.value.name]|unique|.[]' "$INDEX"
}

cmd_path() {
  need_index
  echo "$INDEX"
}

# Discovery: you rarely know a tag's exact slug ("manarock" is really "mana-rock").
cmd_tags() {
  need_index
  jq -r --arg q "${1:-}" '
    [ .tags | to_entries[]
      | select($q == "" or (.key | test($q; "i")) or (.value.description | test($q; "i")))
      | select(.value.cards | length > 0) ]
    | sort_by(-(.value.cards | length))
    | .[] | "\(.key)\t\(.value.cards|length)\t\(.value.description)"
  ' "$TAGS" | column -t -s $'\t'
}

# The local equivalent of Scryfall's `otag:` prefix, with optional colour-identity
# and mana-value filters so results are already deck-relevant.
cmd_otag() {
  [[ $# -gt 0 ]] || die "usage: scryfall otag <slug> [color-identity] [max-cmc]"
  need_index
  local slug=$1 ci=${2:-} maxcmc=${3:-99}
  jq -er --slurpfile idx "$INDEX" \
    --arg slug "$slug" --arg ci "$ci" --argjson maxcmc "$maxcmc" '
    ($idx[0].cards) as $db
    | (.tags[$slug] // error("no such tag: \($slug) — try: scryfall tags <pattern>")) as $t
    | ($ci | ascii_upcase | split("") | map(select(. != ""))) as $want
    | [ $t.cards[]
        | $db[ascii_downcase] // empty
        | select(.cmc <= $maxcmc)
        | select($want == [] or ((.ci - $want) | length == 0))
        | select(.commander_legal == "legal") ]
    | unique_by(.name) | sort_by(.cmc, .name)
    | .[]
    # "C" rather than an empty cell, so colourless rows do not collapse the
    # column layout; strip the ".0" jq puts on whole mana values.
    | "\(.cmc | tostring | sub("\\.0$"; ""))\t\(.name)\t\(if (.ci|length) == 0
        then "C" else (.ci|join("")) end)\t\(.usd // "-")"
  ' "$TAGS" | column -t -s $'\t'
}

# --- check ------------------------------------------------------------------
# Validates an Archidekt-style decklist: size, singleton, commander legality,
# colour identity, and Game Changer count -> minimum legal bracket.
cmd_check() {
  [[ -r ${1:-} ]] || die "usage: scryfall check <decklist-file> [target-bracket]"
  need_index
  # Default to 3: Alex builds 1-3.
  local bracket=${2:-3}
  local report
  report=$(mktemp) && trap 'rm -f "$report"' RETURN

  local parsed ident
  parsed=$(parse_decklist "$1")
  # Which cards the commanders let in is a rule of the game, and Rulebreaker
  # commanders change it card by card (The Unluckiest Planeswalker lets in
  # Auras and basics of any identity). gauntlet reads each Rulebreaker and
  # judges every card, so the rule is tested Rust rather than jq here.
  ident=$(gauntlet identity "$1") || die "gauntlet could not judge colour identity for $1"

  jq -n --argjson lines "$parsed" --argjson ident "$ident" --slurpfile idx "$INDEX" \
    --arg housebans "$HOUSE_BANS" \
    --arg fastmana "$FAST_MANA_GAME_CHANGERS" \
    --argjson bracket "$bracket" \
    --argjson maxtapped "$MAX_TAPPED_LANDS" \
    --argjson minmdfc "$MIN_MDFCS" \
    "$JQ_PRELUDE$MANA_PRELUDE"'
    ($idx[0].cards) as $db
    | ($housebans | split("\n") | map(ascii_downcase | gsub("^\\s+|\\s+$"; ""))
       | map(select(length > 0))) as $house

    | ($lines | map(. + {rec: $db[(.name | keyname)]})) as $cards
    | ($cards | map(select(.rec == null) | .name))      as $unknown
    | ($cards | map(select(.rec != null)))              as $known
    # Partners, backgrounds and Doctor/companion pairs put two cards in the
    # command zone, and colour identity is their *union* — taking only the first
    # would flag the other partner and its whole colour as illegal.
    | ($known | map(select(.commander))) as $cmdrs
    | ([ $cmdrs[].rec.ci[]? ] | unique) as $cmdci
    # A companion is a 101st card outside the deck (CR 903.11), so it is counted
    # and colour-checked separately rather than against the 100. Whether a line is
    # outside the deck is decided by `gauntlet`, so `check` and `play` cannot
    # disagree about it.
    | ($known | map(select(.outside)))       as $comps
    | ($known | map(select(.outside | not))) as $deck
    # The colours the deck needs mana of: the identity, plus every colour a
    # Rulebreaker let in. Equal to the identity for any other commander, so
    # no other deck has its manabase numbers move.
    | ($ident.colors | split("")) as $deckci
    | ($ident.cards | map({key: (.name | keyname), value: .}) | from_entries) as $judged

    | {
        total: ([ $deck[] | .qty ] | add // 0),
        target_bracket: $bracket,
        commanders: [ $cmdrs[].rec.name ],
        commander_identity: $cmdci,
        companion: [ $comps[].rec.name ],
        # A companion sits outside the 100 but must still be inside the
        # combined commander colour identity (CR 903.11).
        companion_identity_violations: [ $comps[]
          | select((.rec.ci - $cmdci) | length > 0)
          | {name: .rec.name, identity: .rec.ci} ],
        unknown: $unknown,
        illegal: [ $known[]
          | select(.rec.commander_legal != "legal")
          | {name: .rec.name, status: .rec.commander_legal} ],
        # Decided by `gauntlet identity`, which reads each commander
        # Rulebreaker; this only reports it.
        color_identity_violations: [ $deck[]
          | select($judged[.rec.name | keyname].standing == "outside")
          | {name: .rec.name, identity: .rec.ci} ],
        # Cards a Rulebreaker let in, said out loud so a pass shows why.
        rulebreaker_admitted: [ $deck[]
          | $judged[.rec.name | keyname] as $j
          | select($j.standing == "rulebreaker" or $j.standing == "chosen_color")
          | {name: .rec.name, identity: .rec.ci, by: $j.by}
            + (if $j.color then {color: $j.color} else {} end) ],
        # Outside the identity, and nothing can say whether that is legal: a
        # Rulebreaker gauntlet cannot read (Alesha), or a card missing from
        # the index gauntlet reads. Never a pass.
        identity_unjudged: [ $deck[]
          | $judged[.rec.name | keyname] as $j
          | select($j == null or $j.standing == "unjudged" or $j.standing == "unknown")
          | {name: .rec.name,
             why: ($j.why // "not in the gauntlet index; run: gauntlet sync")} ],
        max_size: $ident.max_size,
        singleton_violations: [ $deck[]
          | select(.qty > 1)
          | select(((.rec | is_basic) or .rec.any_number) | not)
          | select(.qty > (.rec.copy_limit // 1))
          | {name: .rec.name, qty: .qty, limit: (.rec.copy_limit // 1)} ],
        game_changers: ([ $deck[] | select(.rec.game_changer) | .rec.name ] | sort),
        house_ban_violations: [ $deck[]
          | select(.rec.name | ascii_downcase | IN($house[]))
          | .rec.name ],
        # Computed here because an agent without `bc` on PATH will otherwise
        # hand-roll this and get an empty answer.
        usd_total: ([ $deck[] | (.rec.usd // "0" | tonumber) * .qty ] | add // 0
                    | . * 100 | round / 100),
        priciest: ([ $deck[] | select(.rec.usd != null)
                     | {name: .rec.name, usd: (.rec.usd | tonumber)} ]
                   | sort_by(-.usd) | .[0:8]),
        manabase: (
          ($deck | map(select(.rec | landish))) as $lands
          | ($deck | map(select(.rec | is_land | not))) as $spells
          # Karsten scales with land count, measured his way: MDFCs count 0.4 each.
          | ([ $deck[] | select(.rec | is_land) | .qty ] | add // 0) as $nland
          | ($nland + 0.4 * ([ $lands[] | select(.rec | is_mdfc) | .qty ] | add // 0)) as $efflands
          | ($deckci | map(. as $c | {($c): (
              [ $spells[] | .rec as $r
                | ($deckci | map(. as $k | $r | pips($k)) | map(select(. > 0)) | length) as $ncol
                | {name: $r.name, cost: $r.mana_cost,
                   # X costs price at X=2 (the Karsten "typical X" rule), not at X=0.
                   need: (karsten99(($r.cmc + 2 * ([($r.mana_cost // "") | split(" // ")[0] // "" | scan("\\{X\\}")] | length)) | floor; $r | pips($c))
                          # Karsten gold rule: +1 to each colour of a multicolour card.
                          + (if $ncol > 1 and ($r | pips($c)) > 0 then 1 else 0 end))} ]
              | max_by(.need) // {need: 0}
              | .need = ((.need * $efflands / 41 * 10 | round) / 10))}) | add // {}) as $karsten
          # Sources counted the Karsten way: a land/spell MDFC is 0.8 of a source.
          | ([ $lands[].rec ]) as $pool
          | ($deckci | map(. as $c | {($c): ([ $lands[] | select(.rec | produces($deckci; $pool) | index($c))
                | .qty * (if .rec | is_mdfc then 0.8 else 1 end) ] | add // 0)}) | add // {}) as $src
          | {
              lands: $nland,
              effective_lands: $efflands,
              mdfcs: [ $lands[] | select(.rec | is_mdfc) | .rec.name ],
              # How many the deck *could* run: the gap is the nag.
              mdfcs_available: ([ $db[] | select(is_mdfc and .commander_legal == "legal"
                                    and ((.ci - $cmdci) | length == 0)) | .name ] | unique | length),
              tapped: [ $lands[] | select(.rec | tap_status == "tapped") | .rec.name ],
              conditional: [ $lands[] | select(.rec | tap_status == "conditional") | .rec.name ],
              basics: ([ $deck[] | select(.rec | is_basic) | .qty ] | add // 0),
              # Cultivate and friends want basics specifically; fetch effects that
              # take any Forest-typed land do not, and are not counted.
              basic_fetchers: [ $spells[] | select(.rec.oracle | test("[Ss]earch your library[^.]*basic land")) | .rec.name ],
              sources: $src,
              # Per colour: the Karsten requirement for the hardest spell, scaled
              # to this land count, against the sources the lands provide.
              # Ignores dorks and rocks (count those by hand, per the skill).
              karsten: ($karsten | with_entries(.key as $c | .value += {have: ($src[$c] // 0)}))
            }
          | .warnings = [
              (if (.mdfcs | length) < $minmdfc and .mdfcs_available > (.mdfcs | length)
               then "\(.mdfcs | length) MDFCs of \(.mdfcs_available) in identity — scryfall lands \($cmdci | join(""))"
               else empty end),
              (if (.tapped | length) > $maxtapped
               then "\(.tapped | length) lands always enter tapped: \(.tapped | join(", "))" else empty end),
              (.karsten | to_entries[] | select(.value.need - .value.have >= 1)
               | "\(.key): \(.value.name) (\(.value.cost)) wants ~\(.value.need) \(.key) sources by Karsten, lands give \(.value.have)"),
              (if (.basic_fetchers | length) * 2 > .basics
               then "\(.basic_fetchers | length) basic-land fetchers against \(.basics) basics" else empty end)
            ]
        )
      }
    | .game_changer_count = (.game_changers | length)
    | .fast_mana_game_changers =
        ([ .game_changers[] | select(IN(($fastmana | split("\n"))[])) ])
    | .fast_mana_count = (.fast_mana_game_changers | length)
    # Game Changers only ever set a *floor*. Mass land denial, intended two-card
    # combos and multiple extra turns also push a deck up, and none of those are
    # detectable from card data — a human still has to read the deck.
    | .min_bracket_from_game_changers =
        (if .game_changer_count == 0 then 1
         elif .game_changer_count <= 3 and .fast_mana_count == 0 then 3
         elif .game_changer_count <= 6 and .fast_mana_count <= 3 then 4
         else 5 end)
    | .errors = ((.unknown | length) + (.illegal | length)
                 + (.color_identity_violations | length)
                 + (.singleton_violations | length)
                 + (.companion_identity_violations | length)
                 + (.identity_unjudged | length)
                 + (if .total >= 100 and (.max_size == null or .total <= .max_size) then 0 else 1 end))
    | .legal = (.errors == 0)
    | .ok = (.legal and (.house_ban_violations | length) == 0)
    # Human-readable one-liner, duplicated to stderr by the caller. The script
    # cannot check mass land denial, two-card combos, multiple extra turns, or the
    # deckbuilding restriction a companion imposes — say so rather than let a
    # green verdict imply otherwise.
    | .verdict = (if .ok then "PASS" else
        "FAIL: " + ([
          (if .total < 100 or (.max_size != null and .total > .max_size)
           then "\(.total) cards, expected \(if .max_size == null then "at least 100" else .max_size end)" else empty end),
          (if (.unknown|length) > 0 then "\(.unknown|length) unknown card(s): \(.unknown|join(", "))" else empty end),
          (if (.illegal|length) > 0 then "\(.illegal|length) not commander-legal" else empty end),
          (if (.color_identity_violations|length) > 0 then "\(.color_identity_violations|length) outside colour identity \(.commander_identity|join(""))" else empty end),
          (if (.identity_unjudged|length) > 0 then "\(.identity_unjudged|length) outside colour identity and unjudged: \(.identity_unjudged[0].why)" else empty end),
          (if (.singleton_violations|length) > 0 then "\(.singleton_violations|length) singleton violation(s)" else empty end),
          (if (.companion_identity_violations|length) > 0 then "companion outside colour identity" else empty end),
          (if (.house_ban_violations|length) > 0 then "house ban: \(.house_ban_violations|join(", "))" else empty end)
        ] | join("; ")) end)
    | .unchecked = "mass land denial, intended two-card combos, more than one extra turn, companion deckbuilding restriction"
  ' >"$report"

  cat "$report"
  # The verdict also goes to stderr, and the exit code reflects it. A caller that
  # pipes stdout through `jq '{some,fields}'` can drop the failure from the JSON
  # — that has happened — but stderr still lands in front of whoever is reading.
  jq -r '.verdict' "$report" >&2
  # Manabase warnings ride stderr too, for the same reason, but never flip the
  # exit code: legality is a fact, a manabase is a judgement.
  jq -r '.manabase.warnings[] | "manabase: " + .' "$report" >&2
  jq -e '.ok' "$report" >/dev/null
}

# The land pool for an identity, so a manabase is picked from a list rather than
# recalled. MDFCs first: they are spells that never cost a land slot, and the
# ones recall forgets. Then lands by how often they enter untapped.
cmd_lands() {
  [[ -n ${1:-} ]] || die "usage: scryfall lands <color-identity> [pattern]"
  need_index
  jq -r --arg ci "$1" --arg q "${2:-}" "$JQ_PRELUDE$MANA_PRELUDE"'
    ($ci | ascii_upcase | split("") | map(select(. != ""))) as $want
    | [ .cards[] | select(landish and .commander_legal == "legal"
          and ((.ci - $want) | length == 0)
          and ($q == "" or (.name + " " + .oracle | test($q; "i")))) ]
    | unique_by(.name)
    | map(. + {kind: (if is_mdfc then "mdfc" else "land" end),
               tap: tap_status, makes: (produces($want) | join(""))})
    # Basics and snow basics are not a menu item.
    | map(select(.type_line | test("Basic") | not))
    | sort_by((if .kind == "mdfc" then 0 else 1 end),
              ({untapped: 0, conditional: 1, tapped: 2}[.tap]),
              -(.makes | length), .name)
    | .[] | "\(.kind)\t\(.tap)\t\(if .makes == "" then "-" else .makes end)\t\(.name)\t\(.usd // "-")"
  ' "$INDEX" | column -t -s $'\t'
}

# --- play -------------------------------------------------------------------
# A shuffled deck with honest zone bookkeeping. Deliberately NOT a rules
# engine: it owns the randomness and where every card is, and the caller makes
# every decision. There is no mana pool, stack, priority or combat here on
# purpose — the tool only tracks what it can be authoritative about, and an
# agent that has to state its own plays out loud cannot quietly fudge them.
#
# Shuffling is `shuf`, never a hand-rolled PRNG. Two prototypes were rejected
# for producing confident wrong numbers: an LCG in jq dealt 82% of opening
# hands at exactly 1 land (correct: 16.4%), and an awk srand() keystream fed to
# --random-source biased the mean lands-in-seven to 2.3195 against a true
# 2.5457 — eight standard errors off.
#
# The acceptance test for any change to the shuffle is the hypergeometric
# distribution for the deck. For 36 lands in 99 cards, n=7: mean 2.5457,
# SD 1.2331, so 2000 deals should land within ~3 SE (0.0276) of the mean,
# i.e. 2.46-2.63. Both `shuf` and the openssl keystream cleared this.
GAME=default

game_file() { printf '%s/%s.json' "$STATE" "$GAME"; }

need_game() {
  [[ -s $(game_file) ]] ||
    die "no game '$GAME'; start one with: scryfall play new <decklist>"
}

# `shuf` seeded from urandom by default. With a seed, route through the AES-CTR
# keystream that the coreutils manual documents for reproducible `shuf`/`sort
# -R`: it is uniform by construction, which is exactly what the rejected
# prototypes above were not.
shuffle_lines() {
  if [[ -n ${1:-} ]]; then
    # Without this guard a missing openssl yields an empty keystream and `shuf`
    # dies with a bare "end of file" naming a /dev/fd path, which tells you
    # nothing about the actual cause.
    command -v openssl >/dev/null ||
      die "seeded shuffles need openssl on PATH; drop --seed for an unseeded deal"
    shuf --random-source=<(openssl enc -aes-256-ctr -pass "pass:$1" -nosalt \
      </dev/zero 2>/dev/null)
  else
    shuf
  fi
}

# Play-time jq helpers. `locate` refuses an ambiguous match rather than
# guessing: silently moving the wrong copy of Plains is precisely the
# bookkeeping error this tool exists to make impossible.
PLAY_JQ=$(
  cat <<'JQ'
def zones_order: ["library","hand","battlefield","graveyard","exile","command"];

# Search order when --from is not given. The library is deliberately absent:
# it holds copies of most cards, so including it made almost every move
# ambiguous ("move Plains battlefield" collided with the 16 Plains still in the
# library). Cards leave the library by drawing, or by `top`/`bottom` after a
# peek — reach for it explicitly with --from library.
def search_order: ["hand","battlefield","command","graveyard","exile"];

# First zone in priority order that holds a match wins, and duplicates within
# one zone are interchangeable so the first will do. `state` prints the result
# straight after every move, so the resolution is always visible rather than
# silent.
def locate($q; $from):
  [ (if $from == "" then search_order[] else $from end) as $z
    | (.zones[$z] // error("no such zone: \($z)")) | to_entries[]
    | select(.value.id == $q or (.value.name | ascii_downcase) == ($q | ascii_downcase))
    | {zone: $z, idx: .key} ]
  | if length == 0
      then error("not found: \($q)"
                 + (if $from == "" then " in hand/battlefield/command/graveyard/exile"
                                        + " — pass --from library to reach the library"
                    else " in \($from)" end))
    else (.[0].zone) as $z | map(select(.zone == $z)) | .[0] end;

# Battlefield cards carry tapped state and counters; everywhere else they are
# just {id, name}. Strip on the way out so a card does not remember that it
# was tapped three zones ago, and seed the fields on the way in.
def entering($to; $c; $tapped):
  if $to == "battlefield"
  then {id: $c.id, name: $c.name, tapped: $tapped, counters: ($c.counters // {})}
  else {id: $c.id, name: $c.name} end;

def move_one($q; $from; $to; $tapped):
  (if (.zones | has($to)) then . else error("no such zone: \($to)") end)
  | locate($q; $from) as $at
  | .zones[$at.zone][$at.idx] as $c
  | .zones[$at.zone] |= del(.[$at.idx])
  | .zones[$to] += [entering($to; $c; $tapped)];

def draw_n($n):
  if $n > (.zones.library | length)
  then error("cannot draw \($n): library has \(.zones.library | length)")
  else .zones.hand += .zones.library[:$n]
       | .zones.library |= .[$n:] end;
JQ
)

# Read-modify-write on the state file. Every mutating subcommand goes through
# here so the write is atomic (temp file then mv) and the log entry cannot be
# forgotten. A half-written state would lose or duplicate cards, which is the
# one failure mode that would make the whole tool worthless.
# The `filter` arguments callers pass in are jq programs, so their `$name`
# references are jq bindings supplied via --arg, not shell expansions.
# shellcheck disable=SC2016
state_edit() {
  local msg=$1 filter=$2
  shift 2
  local f
  f=$(game_file)
  jq --arg _log "$msg" "$@" "$PLAY_JQ$filter"' | .log += [$_log]' "$f" >"$f.tmp" ||
    die "refused: $msg"
  mv "$f.tmp" "$f"
  printf '%s\n' "$msg" >&2
}

play_new() {
  [[ -r ${1:-} ]] || die "usage: scryfall play new <decklist> [--seed S] [--name G]"
  need_index
  local deck=$1 seed=
  shift
  while [[ $# -gt 0 ]]; do
    case $1 in
    --seed)
      [[ $# -ge 2 ]] || die "--seed needs a value"
      seed=$2
      shift 2
      ;;
    *) die "play new: unknown option: $1" ;;
    esac
  done

  mkdir -p "$STATE"
  local f
  f=$(game_file)

  # Quantities are expanded into individual instances up front: the list says
  # "18x Plains", and a library holding one Plains deals nothing like the real
  # deck. Ids are stable so `move` can name a specific copy.
  local parsed
  parsed=$(parse_decklist "$deck")

  jq -n --argjson lines "$parsed" --slurpfile idx "$INDEX" \
    --arg deck "$deck" --arg seed "$seed" --arg game "$GAME" \
    "$JQ_PRELUDE"'
    ($idx[0].cards) as $db

    | ([ $lines[] | select((.name | keyname) | in($db) | not) | .name ]) as $unknown
    | if ($unknown | length) > 0
      then error("unknown card(s): \($unknown | join(", ")) — run `scryfall check` first")
      else . end
    | [ $lines[] | select(.outside | not) | . as $l
        | range(1; $l.qty + 1)
        | {id: (($l.name | keyname | gsub("[^a-z0-9]+"; "-")) + "#" + tostring),
           name: $l.name,
           cmdr: $l.commander} ] as $all
    | {game: $game, deck: $deck, seed: $seed, turn: 0, mulligans: 0, owed: 0,
       zones: {
         library:     [$all[] | select(.cmdr | not) | {id, name}],
         hand: [], battlefield: [], graveyard: [], exile: [],
         command:     [$all[] | select(.cmdr) | {id, name}]
       },
       log: []}
  ' >"$f.tmp" || die "could not build a game from $deck"
  mv "$f.tmp" "$f"

  play_shuffle "$seed"
  state_edit "opening hand" 'draw_n(7)'
  play_state
}

# Reorders the library by shuffling its ids as lines, so the randomness comes
# from `shuf` rather than from anything written here.
play_shuffle() {
  local f order
  f=$(game_file)
  order=$(jq -r '.zones.library[].id' "$f" | shuffle_lines "${1:-}" | jq -Rn '[inputs]')
  jq --argjson order "$order" '
    .zones.library = ((.zones.library | INDEX(.id)) as $by | [$order[] | $by[.]])
  ' "$f" >"$f.tmp" || die "shuffle failed"
  mv "$f.tmp" "$f"
}

# London mulligan: a fresh seven every time, then N cards to the bottom. `owed`
# records the debt so `bottom` can pay it down rather than trusting memory.
play_mull() {
  need_game
  local n
  n=$(($(jq -r '.mulligans' "$(game_file)") + 1))
  state_edit "mulligan to $((7 - n))" \
    '.zones.library += .zones.hand | .zones.hand = [] | .mulligans += 1'
  # Derive a fresh seed per mulligan so the second seven is not the first one
  # again — but only when the game was seeded at all. Deriving unconditionally
  # would turn an unseeded game into a seeded one from "m1" onward.
  play_shuffle "$(jq -r 'if .seed == "" then "" else .seed + "m" + (.mulligans | tostring) end' \
    "$(game_file)")"
  state_edit "new seven, $n owed to the bottom" 'draw_n(7) | .owed = .mulligans'
  play_state
}

# One jq pass over the index, and the padding is computed per section inside
# jq. Two things this avoids: slurping a 25MB index once per zone (this runs
# after every single mutation, so it has to be cheap), and piping everything
# through one `column` pass, which lets the longest type line in the graveyard
# set the hand column widths and silently eats the blank lines between
# sections.
play_state() {
  need_game
  need_index
  jq -r --slurpfile idx "$INDEX" "$PLAY_JQ"'
    ($idx[0].cards) as $db
    | . as $s
    | def typ($n): ($db[$n | ascii_downcase].type_line // "?");
      def mv($n): ($db[$n | ascii_downcase].cmc // 0 | tostring | sub("\\.0$"; ""));
      # jq multiplies a string by 0 to null rather than "", so guard the width.
      def pad($w): . + (($w - length) as $k
                        | if $k > 0 then " " * $k else "" end);
      # rows are [col, col, ...]; widths are measured within one section only
      def table($rows):
        ($rows | map(map(length)) | transpose | map(max)) as $w
        | $rows[] | [range(0; length) as $i | .[$i] | pad($w[$i])]
                    | join("  ") | sub(" +$"; "");

      "game \(.game)   turn \(.turn)   seed \(if .seed == "" then "random" else .seed end)"
      + "   mulls \(.mulligans)\(if .owed > 0 then "   OWED \(.owed) to bottom" else "" end)",
      ([zones_order[] | "\(.) \($s.zones[.] | length)"] | join("   ")),

      (zones_order[] as $z
       | $s.zones[$z] as $cards
       | if ($cards | length) == 0 or $z == "library" then empty
         else
           "",
           "\($z | ascii_upcase) (\($cards | length))",
           table(
             if $z == "battlefield"
             then [$cards[] | ["  " + .name,
                               (if .tapped then "TAPPED" else "untapped" end),
                               typ(.name),
                               ((.counters // {}) | to_entries
                                | map("\(.key)=\(.value)") | join(" "))]]
             # Hand and the rest group by name: five separate Plains lines is
             # noise, "5x Plains" is the thing you actually reason about.
             else [$cards | group_by(.name) | sort_by(-length, .[0].name)[]
                   | ["  " + (if length > 1 then "\(length)x " else "" end) + .[0].name,
                      "mv " + mv(.[0].name),
                      typ(.[0].name)]]
             end)
         end)
  ' "$(game_file)" >&2
}

play_peek() {
  need_game
  need_index
  local n=${1:-1}
  jq -r --slurpfile idx "$INDEX" --argjson n "$n" '
    ($idx[0].cards) as $db
    | "top \($n) of library (still there — use `play top`/`play bottom` after a scry):",
      (.zones.library[:$n][]
       | "  \(.id)\t\(.name)\t\($db[.name | ascii_downcase].type_line // "?")")
  ' "$(game_file)" | column -t -s $'\t' >&2
}

# As in state_edit: the single-quoted strings below are jq programs handed to
# state_edit, so their `$name` references are jq bindings, not shell ones.
# shellcheck disable=SC2016
cmd_play() {
  # --name is valid on every subcommand, so strip it before dispatch instead of
  # repeating the flag in a dozen little parsers.
  local args=()
  while [[ $# -gt 0 ]]; do
    case $1 in
    --name)
      [[ $# -ge 2 ]] || die "--name needs a value"
      GAME=$2
      shift 2
      ;;
    *)
      args+=("$1")
      shift
      ;;
    esac
  done
  set -- ${args[@]+"${args[@]}"}

  local sub=${1:-state}
  [[ $# -gt 0 ]] && shift

  case $sub in
  new) play_new "$@" ;;
  state) play_state ;;
  peek) play_peek "$@" ;;
  mull | mulligan) play_mull ;;
  log)
    need_game
    jq -r '.log[]' "$(game_file)"
    ;;
  draw)
    need_game
    state_edit "draw ${1:-1}" 'draw_n($n)' --argjson n "${1:-1}"
    play_state
    ;;
  turn)
    need_game
    local nodraw=${1:-}
    state_edit "turn" '.turn += 1 | .zones.battlefield |= map(.tapped = false)'
    [[ $nodraw == --no-draw ]] || state_edit "draw for turn" 'draw_n(1)'
    play_state
    ;;
  move)
    need_game
    [[ $# -ge 2 ]] ||
      die "usage: scryfall play move <card> <to-zone> [--from <zone>] [--tapped]"
    local card=$1 to=$2 from='' tapped=false
    shift 2
    while [[ $# -gt 0 ]]; do
      case $1 in
      --from)
        [[ $# -ge 2 ]] || die "--from needs a zone"
        from=$2
        shift 2
        ;;
      --tapped)
        tapped=true
        shift
        ;;
      *) die "play move: unknown option: $1" ;;
      esac
    done
    state_edit "move $card -> $to$([[ $tapped == true ]] && echo ' (tapped)')" \
      'move_one($c; $f; $t; $tap)' \
      --arg c "$card" --arg f "$from" --arg t "$to" --argjson tap "$tapped"
    play_state
    ;;
  tap | untap)
    need_game
    [[ $# -ge 1 ]] || die "usage: scryfall play $sub <card>"
    local want=true
    [[ $sub == untap ]] && want=false
    state_edit "$sub $1" \
      'locate($c; "battlefield") as $at | .zones.battlefield[$at.idx].tapped = $v' \
      --arg c "$1" --argjson v "$want"
    ;;
  counter)
    need_game
    [[ $# -ge 3 ]] ||
      die "usage: scryfall play counter <card> <kind> <delta>   e.g. counter 'City of Shadows' storage +1"
    state_edit "counter $1 $2 $3" '
      locate($c; "battlefield") as $at
      | .zones.battlefield[$at.idx].counters[$k] =
          (((.zones.battlefield[$at.idx].counters[$k] // 0) + $d) | if . < 0 then 0 else . end)
      | if .zones.battlefield[$at.idx].counters[$k] == 0
        then .zones.battlefield[$at.idx].counters |= del(.[$k]) else . end' \
      --arg c "$1" --arg k "$2" --argjson d "$3"
    play_state
    ;;
  top | bottom)
    need_game
    [[ $# -ge 1 ]] ||
      die "usage: scryfall play $sub <card> [--from <zone>]   (--from library after a scry)"
    local tcard=$1 tfrom=''
    shift
    while [[ $# -gt 0 ]]; do
      case $1 in
      --from)
        [[ $# -ge 2 ]] || die "--from needs a zone"
        tfrom=$2
        shift 2
        ;;
      *) die "play $sub: unknown option: $1" ;;
      esac
    done
    local pos='[$e] + .zones.library'
    [[ $sub == bottom ]] && pos='.zones.library + [$e]'
    # Reordering after a scry means the card is already in the library, which
    # the default search order excludes — hence --from library.
    state_edit "$sub of library: $tcard" "
      locate(\$c; \$f) as \$at
      | .zones[\$at.zone][\$at.idx] as \$e
      | .zones[\$at.zone] |= del(.[\$at.idx])
      | .zones.library = ($pos)
      | if \$at.zone == \"hand\" and .owed > 0 then .owed -= 1 else . end" \
      --arg c "$tcard" --arg f "$tfrom"
    play_state
    ;;
  end)
    need_game
    rm -f "$(game_file)"
    printf 'game %s deleted\n' "$GAME" >&2
    ;;
  *) die "play: unknown subcommand '$sub' (new|state|draw|mull|peek|top|bottom|move|tap|untap|turn|counter|log|end)" ;;
  esac
}

case "${1:-}" in
sync) shift; cmd_sync "$@" ;;
card) shift; cmd_card "$@" ;;
gamechangers | gc) shift; cmd_gamechangers "$@" ;;
check) shift; cmd_check "$@" ;;
path) shift; cmd_path "$@" ;;
tags) shift; cmd_tags "$@" ;;
otag) shift; cmd_otag "$@" ;;
lands) shift; cmd_lands "$@" ;;
play) shift; cmd_play "$@" ;;
*)
  cat >&2 <<'USAGE'
usage: scryfall <command>

  sync [--force]   refresh the cached bulk indexes (auto, max 1/day)
  card <name>      one card's deck-relevant fields
  gamechangers     the live Game Changers list
  check <file> [b] validate an Archidekt-style decklist (JSON report)
  tags [pattern]   find Oracle tag slugs, biggest first
  otag <slug> [ci] [max-cmc]
                   cards carrying an Oracle tag, optionally filtered to a colour
                   identity and mana value, e.g. `otag mana-rock GUR 2`
  lands <ci> [re]  the land pool for an identity: MDFCs first, then untapped
                   fixing; optional regex on name/text
  path             path to the index, for your own jq queries
  play <subcommand>
                   deal and play out a real shuffled deck (see below)

`play` is a shuffled deck plus zone bookkeeping — not a rules engine. It owns
the randomness and where every card is; you make every decision.

  play new <file> [--seed S]  shuffle, put the commander in the command zone,
                              draw seven
  play state                  every zone, with type line and mana value
  play draw [n]               draw n (default 1)
  play mull                   London mulligan: fresh seven, N owed to the bottom
  play peek [n]               look at the top n without moving them (scry)
  play top|bottom <card> [--from <zone>]
                              put a card on top of / under the library;
                              after a scry the card is already there, so
                              reach for it with --from library
  play move <card> <zone> [--from <zone>] [--tapped]
  play tap|untap <card>
  play turn [--no-draw]       untap everything, next turn, draw
  play counter <card> <kind> <delta>
  play log | play end
  --name <G>                  run several games at once (default: "default")

Zones are library, hand, battlefield, graveyard, exile, command. Every
subcommand accepts --name. A worked turn:

  scryfall play new deck.txt --seed 42
  scryfall play move Plains battlefield
  scryfall play tap Plains
  scryfall play counter "City of Shadows" storage +1
  scryfall play turn

The index is {updated_at, cards: {"lowercased name": {...}}}, so arbitrary
questions are one jq away — no API calls, no rate limit:

  jq -r '[.cards|to_entries[]|select(.value.ci==["G"] and .value.cmc<=2)
          |.value.name]|sort|.[]' "$(scryfall path)"
USAGE
  exit 64
  ;;
esac
