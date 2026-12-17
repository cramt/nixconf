# deploy-rs's `nix`: a symlink `just deploy` puts first on deploy-rs's PATH.
# deploy-rs's one evaluation, `nix eval --json REF#ATTR --apply F`, done by
# iets instead, which iets' own `nix eval` (and so `tri`, iets' `nix` with
# triskaidekaphile building) hands to the real nix for its `--apply`. On
# nixconf that's 6 s for callisto where nix takes 19.6, the JSON byte for
# byte the same. Everything else, and any failure, is the real nix
# ($TRI_REAL_NIX).
#
# `--prewarm REF#ATTR HOST...` runs those evaluations ahead of deploy-rs,
# beside `tri build`. deploy-rs evaluates its hosts one after another once
# the build is done, and after any edit to the tree every one of them misses
# iets' cache: 26-48 s for nixconf's 8 hosts from saturn. Run 4 at a time
# during the build they take ~12 s that the build hides, and deploy-rs's
# then hit, 0.6-2.9 s for all 8.
#
# iets keys an evaluation on the expression's bytes, so the prewarm has to
# send deploy-rs's own. Rather than a copy of deploy-rs's format string, the
# expression of the last evaluation deploy-rs asked for is kept, its node's
# name blanked out ($TRI_DEPLOY_HOSTS says which names are nodes): a deploy-rs
# that phrases it differently costs one deploy of misses, not a silent
# forever.
template=${XDG_CACHE_HOME:-$HOME/.cache}/tri-deploy-rs-nix/apply

flake_of() {
  local ref=$1 dir top
  case "$ref" in
    "" | . | ./* | ../* | /*) ;;
    *) return 1 ;;
  esac
  dir=$(realpath "${ref:-.}")
  if top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) && [ "$top" = "$dir" ]; then
    echo "git+file://$dir"
  else
    echo "path:$dir"
  fi
}

# evaluate REF#ATTR APPLY
evaluate() {
  local flake
  flake=$(flake_of "${1%%#*}") || return 1
  iets-feed nix eval --json --impure \
    --expr "($2) (builtins.getFlake \"$flake\").${1#*#}"
}

if [ "${1:-}" = --prewarm ]; then
  [ $# -ge 3 ] && [ -r "$template" ] || exit 0
  installable=$2
  shift 2
  apply=$(cat "$template")
  for host in "$@"; do
    while [ "$(jobs -rp | wc -l)" -ge 4 ]; do wait -n || true; done
    evaluate "$installable" "${apply//\"@node@\"/\"$host\"}" >/dev/null 2>&1 &
  done
  wait
  exit 0
fi

real=${TRI_REAL_NIX:?deploy-rs-nix: TRI_REAL_NIX names the real nix}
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
if $evaluates && flake_of "${3%%#*}" >/dev/null; then
  # the one node this evaluation names, if exactly one does
  nodes=()
  for host in ${TRI_DEPLOY_HOSTS:-}; do
    if [[ "$5" == *"\"$host\""* ]]; then nodes+=("$host"); fi
  done
  if [ ${#nodes[@]} -eq 1 ]; then
    mkdir -p "${template%/*}"
    printf '%s' "${5//\"${nodes[0]}\"/\"@node@\"}" >"$template.$$" && mv "$template.$$" "$template"
  fi
  # iets writes no .drv to the store; deploy-rs builds each drvPath,
  # so they must already be there (tri build, just before, put them)
  if out=$(evaluate "$3" "$5") \
    && mapfile -t drvs < <(jq -r '.. | objects | .drvPath? // empty' <<<"$out") \
    && { [ ${#drvs[@]} -eq 0 ] || nix-store --check-validity "${drvs[@]}" 2>/dev/null; }; then
    printf '%s\n' "$out"
    exit 0
  fi
  echo "deploy-rs-nix: iets couldn't evaluate $3, or not every .drv is in the store; nix will" >&2
fi
exec "$real" "$@"
