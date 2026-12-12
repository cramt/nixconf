# tri build [-o LINK | --no-link] [--print-out-paths] [-v] [INSTALLABLE...]
#
# `nix build`, evaluated by iets and built by triskaidekaphile: iets-feed
# hands each derivation over as it makes it, and triskaidekaphile places
# and starts builds while the evaluation goes on, across the machines file.


# Run as `nix` (a symlink `just deploy` puts first on deploy-rs's PATH):
# deploy-rs's one evaluation, `nix eval --json REF#ATTR --apply F`, done by
# iets instead, which iets' own `nix eval` doesn't take `--apply` for. On
# nixconf that's 6 s for callisto where nix takes 19.6, the JSON byte for
# byte the same. Everything else, and any failure, is the real nix
# ($TRI_REAL_NIX).
if [ "$(basename "$0")" = nix ]; then
  real=${TRI_REAL_NIX:?tri as nix: TRI_REAL_NIX names the real nix}
  # deploy-rs passes its build flags (`-- --fallback --max-jobs N --cores
  # N`) to the evaluation too; they change nothing there
  evaluates=false
  if [ $# -ge 5 ] && [ "$1" = eval ] && [ "$2" = --json ] && [ "$4" = --apply ] \
    && [[ "$3" == *#* ]] && [[ "${3#*#}" =~ ^[A-Za-z_][A-Za-z0-9_.-]*$ ]]; then
    evaluates=true
    rest=("${@:6}")
    while [ ${#rest[@]} -gt 0 ]; do
      case "${rest[0]}" in
        --fallback) rest=("${rest[@]:1}") ;;
        --max-jobs | -j | --cores)
          [ ${#rest[@]} -ge 2 ] || { evaluates=false; break; }
          rest=("${rest[@]:2}") ;;
        *) evaluates=false; break ;;
      esac
    done
  fi
  if $evaluates; then
    ref=${3%%#*}
    case "$ref" in
      "" | . | ./* | ../* | /*)
        dir=$(realpath "${ref:-.}")
        if top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) && [ "$top" = "$dir" ]; then
          flake="git+file://$dir"
        else
          flake="path:$dir"
        fi
        # iets writes no .drv to the store; deploy-rs builds each drvPath,
        # so they must already be there (tri build, just before, put them)
        if out=$(iets-feed nix eval --json --impure \
          --expr "($5) (builtins.getFlake \"$flake\").${3#*#}") \
          && mapfile -t drvs < <(jq -r '.. | objects | .drvPath? // empty' <<<"$out") \
          && { [ ${#drvs[@]} -eq 0 ] || nix-store --check-validity "${drvs[@]}" 2>/dev/null; }; then
          printf '%s\n' "$out"
          exit 0
        fi
        echo "tri as nix: iets couldn't evaluate $3, or not every .drv is in the store; nix will" >&2
        ;;
    esac
  fi
  exec "$real" "$@"
fi

usage() {
  cat >&2 <<'EOF'
usage: tri build [-o LINK | --no-link] [--print-out-paths] [-v] [INSTALLABLE...]

INSTALLABLE is FLAKEREF#ATTR, as for nix build (default: .#default). ATTR
is looked up as packages.<system>.ATTR, legacyPackages.<system>.ATTR, then
ATTR itself. Evaluated by iets-feed, built by triskaidekaphile stream across
the machines file; -v shows each job.
EOF
  exit 2
}

[ "${1:-}" = build ] || usage
shift
link=result
print=false
quiet=(--quiet)
installables=()
while [ $# -gt 0 ]; do
  case "$1" in
    -o | --out-link) link=${2:?--out-link needs a path}; shift ;;
    --no-link) link= ;;
    --print-out-paths) print=true ;;
    -v | --verbose) quiet=() ;;
    -h | --help) usage ;;
    -*) echo "tri: unknown flag $1" >&2; usage ;;
    *) installables+=("$1") ;;
  esac
  shift
done
[ ${#installables[@]} -gt 0 ] || installables=(.)

# A local flake is read from its git tree when it has one (as nix build
# does: untracked files are left out), else as a plain path.
flake_ref() {
  case "$1" in
    "" | . | ./* | ../* | /*)
      local dir top
      dir=$(realpath "${1:-.}")
      if top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) && [ "$top" = "$dir" ]; then
        echo "git+file://$dir"
      else
        echo "path:$dir"
      fi
      ;;
    *) echo "$1" ;;
  esac
}

# iets' getFlake reads local flakes only: anything else is nix build's.
for i in "${installables[@]}"; do
  case "${i%%#*}" in
    "" | . | ./* | ../* | /*) ;;
    *)
      echo "tri: ${i%%#*} isn't a local flake, which iets can't read yet; building with nix build" >&2
      args=()
      [ -n "$link" ] && args+=(-o "$link") || args+=(--no-link)
      $print && args+=(--print-out-paths)
      exec nix build "${args[@]}" "${installables[@]}"
      ;;
  esac
done

jobs=$(for i in "${installables[@]}"; do
  ref=${i%%#*}
  attr=default
  [ "$ref" != "$i" ] && attr=${i#*#}
  jq -nc --arg ref "$(flake_ref "$ref")" --arg attr "$attr" '{ref: $ref, attr: $attr}'
done | jq -sc .)

# Read through getEnv, so no attribute name or path needs quoting into Nix.
# shellcheck disable=SC2016 # Nix's ${...}, not the shell's
expr='
let
  sys = builtins.currentSystem;
  jobs = builtins.fromJSON (builtins.getEnv "TRI_JOBS");
  path = s: builtins.filter builtins.isString (builtins.split "\\." s);
  at = set: p: builtins.foldl'"'"' (a: k:
    if a != null && builtins.isAttrs a && builtins.hasAttr k a then builtins.getAttr k a else null) set p;
  pick = j:
    let
      f = builtins.getFlake j.ref;
      p = path j.attr;
      found = builtins.filter (x: x != null)
        (map (at f) [ ([ "packages" sys ] ++ p) ([ "legacyPackages" sys ] ++ p) p ]);
    in
    if found == [ ] then throw "${j.ref} has no ${j.attr}" else builtins.head found;
in
builtins.listToAttrs (builtins.genList (i: {
  name = "job${toString i}";
  value = pick (builtins.elemAt jobs i);
}) (builtins.length jobs))'

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
rc=0
# eval-jobs in one process: its workers cannot share one feed
TRI_JOBS=$jobs IETS_DRV_FEED=/dev/fd/3 iets-feed eval-jobs --max-memory-size 0 --impure -E "$expr" \
  3>&1 >"$tmp/jobs" 2>"$tmp/eval" \
  | TRISKAIDEKAPHILE_PURPOSE=${TRISKAIDEKAPHILE_PURPOSE:-tri} triskaidekaphile stream "${quiet[@]}" >"$tmp/out" \
  || rc=$?
if jq -e -r 'select(.error) | "error: \(.attr): \(.error)"' "$tmp/jobs" >&2 2>/dev/null; then
  rc=1
elif [ "$rc" -ne 0 ] && [ -s "$tmp/eval" ]; then
  tail -20 "$tmp/eval" >&2
fi
[ "$rc" -eq 0 ] || exit "$rc"

n=0
while read -r p; do
  [ -n "$p" ] || continue
  $print && echo "$p"
  if [ -n "$link" ]; then
    l=$link
    [ "$n" -gt 0 ] && l="$link-$n"
    nix-store --add-root "$l" --indirect --realise "$p" >/dev/null
  fi
  n=$((n + 1))
done <"$tmp/out"
