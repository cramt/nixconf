add_foundry_zips:
    #!/usr/bin/env nu
    ls ../nix-static/ | each { |it| nix-store --add-fixed sha256 $it.name } | each { |path| cachix push cramt $path }
    null

# Nix defaults to "one build per core, and every core inside each build", which
# pins the machine for the whole deploy — fine on saturn, miserable on a laptop
# you're still using. jobs * cores is the ceiling; the daemon honours both
# because cramt is a trusted-user. Bump either for a one-off:
# `just jobs=8 cores=8 deploy luna`. Empty jobs means nproc/4 of whichever
# machine ends up building, which with `on=` isn't this one.
jobs := ""
cores := "2"

# Run the deploy from another host: `just on=luna deploy` ships the flake to
# luna and runs the deploy there, so luna builds and pushes closures out. Spares
# the machine you're on the CPU, and the uplink when luna is a target anyway.
on := ""

# Build the current config and activate it on every fleet host that answers on
# the network right now. Powered-off hosts are reported and skipped, not fatal,
# so this is safe to run whenever. `just deploy luna ganymede` narrows it.
#
# The Cloudflare infra (infra/, via `nix run .#infra`) goes first, so DNS for a
# new vhost exists before the host asks ACME for its cert. It's a target named
# `infra`: a bare `just deploy` includes it, `just deploy luna` skips it,
# `just deploy infra` runs it alone. tofu asks before applying any change.
#
# The local machine is just another node — it gets deployed over SSH like the
# rest, so this works from whichever host you happen to be sitting at.
deploy *hosts:
    #!/usr/bin/env bash
    set -euo pipefail
    just _patched

    # Node list comes straight out of the flake, so it tracks hosts/ with no
    # second table to keep in sync. One line per node: name, address, ssh opts.
    nodes=$(nix eval --raw .#deploy.nodes --apply \
      'ns: builtins.concatStringsSep "\n" (builtins.attrValues (builtins.mapAttrs (n: v: builtins.concatStringsSep " " ([ n v.hostname ] ++ (v.sshOpts or [ ]))) ns))')
    # `<host>-remote` nodes are the same machine through its WAN port forward
    # (modules/flake/deploy.nix), for when you're off the home network. Only
    # deployed when named, or luna would go out twice from the LAN.
    defaults=$(cut -d' ' -f1 <<<"$nodes" | grep -v -- '-remote$' | tr '\n' ' ')

    want=""; infra=false
    if [ -z "{{hosts}}" ]; then infra=true; fi
    for w in {{hosts}}; do
      if [ "$w" = infra ]; then infra=true; else want+="$w "; fi
    done
    for w in $want; do
      grep -qE "^$w " <<<"$nodes" || { echo "unknown host: $w" >&2; exit 1; }
    done

    if $infra; then
      nix run .#infra -- apply
      # only `infra` named: an empty $want would otherwise mean every host
      if [ -n "{{hosts}}" ] && [ -z "$want" ]; then exit 0; fi
    fi

    # infra already ran here (it executes on luna regardless), so the remote run
    # gets an explicit host list: an empty one would mean "everything + infra".
    if [ -n "{{on}}" ] && [ "{{on}}" != "$(hostname)" ]; then
      read -r _ addr opts < <(awk -v h="{{on}}" '$1 == h' <<<"$nodes") \
        || { echo "unknown host for on=: {{on}}" >&2; exit 1; }
      [ -n "$want" ] || want=$defaults
      # Source tree (uncommitted edits included) plus every pin, so the remote
      # eval is this one exactly, no git checkout needed over there. Pins'
      # own inputs are left for the remote to fetch from their locks.
      # --no-check-sigs: fetched trees are unsigned. Root over ssh owns the
      # box anyway (see infra.nix).
      src=$(nix flake archive --json --dry-run . | jq -r .path)
      NIX_SSHOPTS="$opts" nix copy --no-check-sigs --to "ssh-ng://root@$addr" "$src" $(just _pins)
      # -A: the remote deploy reaches the fleet as root with our keys, same as
      # from here. on= cleared so it can't bounce again. git because Lix shells
      # out to it for eval-time fetchGit (niri's cargo git deps), and root's
      # PATH on a server has none.
      tty=(); if [ -t 0 ] && [ -t 1 ]; then tty=(-t); fi
      exec ssh -A "${tty[@]}" $opts "root@$addr" "cd $src && nix shell -f $(just _nixpkgs) just git --command \
        just on= jobs={{jobs}} cores={{cores}} deploy $want"
    fi
    [ -n "$want" ] || want=$defaults
    wanted() { for w in $want; do [ "$w" = "$1" ] && return 0; done; return 1; }

    # Deploying the host you're on: activation restarts units, and whatever ran
    # this may die with one of them. A T3 Code agent's scope gets stopped by the
    # restarted server, and a shell under any other restarted unit dies with it.
    # deploy-rs goes too, the confirm never arrives, and magic rollback undoes a
    # good deploy. So it runs in a transient unit of its own and we follow its
    # journal. If the caller dies, the deploy carries on, and
    # `journalctl --user -u 'deploy-*'` still has the tail. Interrupting
    # systemd-run alone leaves the unit running, hence the INT trap for Ctrl-C.
    if [ -z "${JUST_DEPLOY_DETACHED:-}" ] && { wanted "$(hostname)" || wanted "$(hostname)-remote"; }; then
      unit="deploy-$(date +%s)"
      since=$(date '+%Y-%m-%d %H:%M:%S')
      journalctl --user -f -o cat -u "$unit" --since "$since" & follow=$!
      trap 'systemctl --user stop "$unit"; kill "$follow" 2>/dev/null; exit 130' INT
      rc=0
      systemd-run --user --quiet --wait --collect --same-dir --unit="$unit" \
        -E PATH="$PATH" -E JUST_DEPLOY_DETACHED=1 ${SSH_AUTH_SOCK:+-E SSH_AUTH_SOCK} \
        just on= jobs={{jobs}} cores={{cores}} deploy $want || rc=$?
      sleep 1; kill "$follow" 2>/dev/null || true
      exit "$rc"
    fi

    # Probe over SSH rather than ping: a host can answer ICMP while sshd is down
    # or absent, and that's the case deploy-rs would choke on. All in parallel —
    # an offline host otherwise costs the full connect timeout, serially.
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
    while read -r name addr opts; do
      wanted "$name" || continue
      ( ssh -o BatchMode=yes -o ConnectTimeout=4 -o StrictHostKeyChecking=accept-new $opts \
          "root@$addr" true >/dev/null 2>&1 && : > "$tmp/$name" ) &
    done <<<"$nodes"
    wait

    targets=()
    while read -r name addr _; do
      wanted "$name" || continue
      if [ -e "$tmp/$name" ]; then
        echo "  $name ($addr): online"
        targets+=( ".#$name" )
      else
        echo "  $name ($addr): offline, skipping"
      fi
    done <<<"$nodes"

    if [ ${#targets[@]} -eq 0 ]; then
      echo "no hosts reachable — nothing to deploy" >&2
      exit 1
    fi

    jobs="{{jobs}}"
    [ -n "$jobs" ] || jobs=$(nproc | awk '{n = int($1 / 4); print (n < 1 ? 1 : n)}')

    # -f our pinned nixpkgs: the CLI matches the one the activation wrappers
    # are built from, rather than the ambient registry.
    # --skip-checks: deploy-rs's pre-deploy `nix flake check` evaluates every
    # host (stylix's palette IFD builds included) just to schema-check the
    # deploy attrset, which costs minutes on luna and which the deploy itself
    # would fail on anyway. A manual `nix flake check` still runs it.
    exec nix run -f "$(just _nixpkgs)" deploy-rs -- --skip-checks --targets "${targets[@]}" -- \
      --fallback --max-jobs "$jobs" --cores {{cores}}

# Put a host's config onto a machine booted from the installer USB
# (`nix run .#flash-installer`), via nixos-anywhere. The closure is built (or
# pulled from the cache) here and copied over; the stick itself only runs sshd.
#
# mode=mount (default) is the repair path: it mounts the host's existing disko
# layout at /mnt and nixos-installs over it. That rewrites the bootloader and
# the system profile and leaves /home and /var alone. Use it when a host won't boot.
# mode=disko wipes and repartitions. The SSH host keys survive when the old disk
# still mounts; otherwise a build pool member needs its ssh_host_ed25519_key.pub
# re-keyscanned afterwards.
#
# `just install ganymede`, `just install ganymede 192.168.178.50 disko`
install host addr="installer" mode="mount":
    #!/usr/bin/env bash
    set -euo pipefail
    case "{{mode}}" in mount|disko) ;; *) echo "mode must be mount or disko" >&2; exit 1 ;; esac
    just _patched
    cfg=".#nixosConfigurations.{{host}}.config"

    phases=disko,install
    if [ "$(nix eval "$cfg.system.build" --apply 'b: b ? diskoScript')" != true ]; then
      # No disko layout (mars): nothing to mount or format it with, so the
      # partitions have to be mounted at /mnt on the stick by hand first.
      [ "{{mode}}" = mount ] || { echo "{{host}} has no disko layout, can't wipe it declaratively" >&2; exit 1; }
      ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "root@{{addr}}" mountpoint -q /mnt \
        || { echo "{{host}} has no disko layout: mount its root at /mnt (and /boot under it) on the stick first" >&2; exit 1; }
      phases=install
    fi

    extra=()
    if [ "{{mode}}" = disko ]; then
      read -r -p ">> WIPE every disk {{host}}'s disko layout names, on {{addr}}? type 'yes': " ans
      [ "$ans" = yes ] || { echo aborted; exit 1; }
      files=$(mktemp -d); trap 'rm -rf "$files"' EXIT
      extra=(--extra-files "$files")
      # A wipe takes /etc/opnix-token with it; bring this machine's along so
      # secrets render on first boot, same as flash-eros does.
      if [ "$(nix eval "$cfg.services.onepassword-secrets.enable")" = true ]; then
        install -D -m0640 /etc/opnix-token "$files/etc/opnix-token"
      fi
      # Carry the old SSH host keys over if the disk still mounts: they're the
      # build pool's identity (ssh_host_ed25519_key.pub) and in every known_hosts.
      ssho=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null)
      mount=$(nix build --no-link --print-out-paths "$cfg.system.build.mountScript")
      NIX_SSHOPTS="${ssho[*]}" nix copy --to "ssh://root@{{addr}}" "$mount"
      if ssh "${ssho[@]}" "root@{{addr}}" "$mount >/dev/null 2>&1 && ls /mnt/etc/ssh/ssh_host_ed25519_key >/dev/null"; then
        install -d -m0755 "$files/etc/ssh"
        ssh "${ssho[@]}" "root@{{addr}}" 'cd /mnt/etc/ssh && tar -c ssh_host_*' \
          | tar -C "$files/etc/ssh" -x
        echo ">> keeping {{host}}'s SSH host keys: $(cut -d' ' -f2 "$files/etc/ssh/ssh_host_ed25519_key.pub")"
      else
        echo ">> no old SSH host keys found, {{host}} gets new ones (re-keyscan if it's a build pool member)" >&2
      fi
      ssh "${ssho[@]}" "root@{{addr}}" 'umount -R /mnt 2>/dev/null || true'
    fi

    nix run -f "$(just _nixpkgs)" nixos-anywhere -- \
      --flake ".#{{host}}" --target-host "root@{{addr}}" \
      --phases "$phases" --disko-mode "{{mode}}" "${extra[@]}"
    echo ">> done. reboot {{host}} off its own disk: ssh root@{{addr}} reboot"

# Phones aren't in `just deploy`: they're off the LAN or asleep most of the
# time, and nixup-rebuild talks adb (it lists the phones it sees and asks) or
# ssh, not deploy-rs. Evaluation happens here; the phone fetches its store paths
# from cache.nixos.org itself.
#
# e.g. `just phone phobos dry-activate`, or over the tailnet instead of adb:
# `just phone phobos switch --target-host root@phobos.ts.cramt.dk`
#
# Apply phones/<name> with Nixup
phone name action="switch" *args:
    nix run .#nixup-rebuild -- {{action}} --flake .#{{name}} {{args}}

# Runs as cramt so it reads the server's ~/.t3 state, and by absolute path
# because a non-interactive ssh shell has no user profile on PATH.
#
# Print a T3 Code host's connection string, pairing token and QR (`just t3_pair saturn`)
t3_pair host="luna":
    #!/usr/bin/env bash
    set -euo pipefail
    if [ "{{host}}" = "$(hostname)" ]; then
      /run/current-system/sw/bin/t3 pair --base-dir "$HOME/.t3"
    else
      ssh "cramt@{{host}}" /run/current-system/sw/bin/t3 pair --base-dir /home/cramt/.t3
    fi

clean_ruby:
    rm -rf ~/.local/share/gem/

# The pinned nixpkgs' store path, for `nix run -f` (the flake has no inputs
# for --inputs-from to read).
_nixpkgs:
    @nix eval --raw -f .tack nixpkgs.outPath 2>/dev/null

# Pins carrying patches evaluate from their patched tree, which has to be in
# this machine's store before anything evaluates the flake. No-op without patches.
_patched:
    @nix-build .tack -A _patched --no-out-link >/dev/null

# Every pin's store path.
_pins:
    @nix eval --raw -f .tack --apply 'ps: toString (map (n: "${ps.${n}}") (builtins.attrNames (removeAttrs ps ["_meta" "_patched" "__functor"])))' 2>/dev/null

# Pin or group names (see .tack/pins.toml), or none for everything. gh's token
# lifts GitHub's 60 req/h anonymous cap.
update_pins *pins:
    GITHUB_TOKEN="${GITHUB_TOKEN:-$(gh auth token 2>/dev/null || true)}" nix run .#tack -- update {{pins}}

update_gems:
    (cd gems && bundle lock --update)

# Merge the newest commit on `update` that CI built green into main and push.
# update.yml keeps that branch bumped and caught up with main every 6h, and a
# green commit there means every host toplevel is already in the hestia cache — so this
# never asks you to build something uncached. Older green commits are a fallback
# when the tip is red or still building, with a warning saying so.
update:
    #!/usr/bin/env bash
    set -euo pipefail
    [ "$(git branch --show-current)" = main ] || { echo "not on main" >&2; exit 1; }
    git fetch -q origin main update
    tip=$(git rev-parse origin/update)

    # Combined status is the latest per context; "Build & Cache" is what
    # build.yml's report job posts on dispatched runs. Walk first-parent so a
    # merged-in main commit (built on main's own trigger, not here) is skipped.
    status() {
      gh api "repos/{owner}/{repo}/commits/$1/status" \
        --jq '[.statuses[] | select(.context == "Build & Cache")][0] // {state: "unbuilt", target_url: ""} | "\(.state) \(.target_url)"' 2>/dev/null
    }
    green=""; first=""
    for sha in $(git rev-list --first-parent -n 30 origin/update); do
      read -r state url <<<"$(status "$sha")" || true
      [ -n "$first" ] || first="${state:-none} ${url:-}"
      if [ "${state:-}" = success ]; then green=$sha; break; fi
    done

    if [ "$green" != "$tip" ]; then
      read -r state url <<<"$first"
      echo -e "\033[1;33mwarning:\033[0m update tip ${tip:0:9} is not green (${state}${url:+, $url})" >&2
    fi
    [ -n "$green" ] || { echo "no green commit in the last 30 on update, nothing to merge" >&2; exit 1; }
    if git merge-base --is-ancestor "$green" HEAD; then
      echo "main already has the newest green update (${green:0:9})"
      exit 0
    fi
    [ "$green" = "$tip" ] || echo "merging older green commit ${green:0:9}: $(git log -1 --format=%s "$green")" >&2
    git merge --no-edit "$green"
    git push origin main

# Bump every pinned source (tack pins, gems, packages) in place. This is
# what update.yml runs; locally it means building whatever isn't cached yet, so
# `just update` is the normal path.
#
# Anonymous GitHub API calls cap out at 60/h, which tack + nix-update blow
# through fast. Borrow gh's token (or CI's GITHUB_TOKEN) and hand it to all of
# them: nix via access-tokens, tack/nix-update via GITHUB_TOKEN.
hard_update:
    #!/usr/bin/env bash
    set -euo pipefail
    GITHUB_TOKEN="${GITHUB_TOKEN:-$(gh auth token 2>/dev/null || true)}"
    if [ -n "$GITHUB_TOKEN" ]; then
      export GITHUB_TOKEN
      export NIX_CONFIG="access-tokens = github.com=$GITHUB_TOKEN${NIX_CONFIG:+$'\n'$NIX_CONFIG}"
    else
      echo ">> no GitHub token (gh not authed?), running anonymous, expect rate limits" >&2
    fi
    just update_pins
    just update_gems

# Run OpenTofu against the Cloudflare infra (`just tf plan`); `just deploy` applies it
tf *args:
    nix run .#infra -- {{args}}
