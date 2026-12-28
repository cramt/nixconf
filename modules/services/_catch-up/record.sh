# What `just deploy` calls on luna, as root. TIME is when that deploy started,
# so of two overlapping deploys the later one stands whichever finishes last.
usage() { echo "usage: catch-up-record set TIME HOST PATH | clear TIME HOST..." >&2; exit 2; }
[ $# -ge 3 ] || usage
verb=$1 at=$2
shift 2
[[ $at =~ ^[0-9]+$ ]] || usage

# A deployer whose clock runs ahead would otherwise outrank real deploys.
now=$(date +%s)
if ((at > now)); then at=$now; fi

exec 9> /run/lock/catch-up-record
flock 9

newer_exists() {
  local old=0
  [[ $1 =~ ^[a-z0-9-]+$ ]] || usage
  if [ -e "$RECORDS/$1" ]; then read -r old _ < "$RECORDS/$1"; fi
  if ((old > at)); then echo "$1: a newer deploy's record stands"; else return 1; fi
}

case $verb in
  set)
    [ $# -eq 2 ] || usage
    host=$1 path=$2
    if newer_exists "$host"; then exit 0; fi
    # Rooted before the check: luna's daemon collects garbage on its own when
    # the disk runs low, so a path that is only valid can be gone a second later.
    ln -sfnT "$path" "$ROOTS/.$host"
    if ! nix-store --check-validity "$path"; then
      rm "${ROOTS:?}/.${host:?}"
      exit 1
    fi
    mv -T "$ROOTS/.$host" "$ROOTS/$host"
    echo "$at $path" > "$RECORDS/.$host"
    mv "$RECORDS/.$host" "$RECORDS/$host"
    ;;
  clear)
    for host in "$@"; do
      if newer_exists "$host"; then continue; fi
      rm -f "${RECORDS:?}/${host:?}" "${ROOTS:?}/${host:?}"
    done
    ;;
  *) usage ;;
esac
