# deploy-rs's `nix`: a symlink `just deploy` puts first on deploy-rs's PATH.
# deploy-rs's one evaluation, `nix eval --json REF#ATTR --apply F`, done by
# iets instead, which iets' own `nix eval` (and so `tri`, iets' `nix` with
# triskaidekaphile building) hands to the real nix for its `--apply`. On
# nixconf that's 6 s for callisto where nix takes 19.6, the JSON byte for
# byte the same. Everything else, and any failure, is the real nix
# ($TRI_REAL_NIX).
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
      echo "deploy-rs-nix: iets couldn't evaluate $3, or not every .drv is in the store; nix will" >&2
      ;;
  esac
fi
exec "$real" "$@"
