# Nix defaults to "one build per core, and every core inside each build", which
# pins the machine for the whole deploy — fine on saturn, miserable on a laptop
# you're still using. jobs * cores is the ceiling; the daemon honours both
# because cramt is a trusted-user. Bump either for a one-off:
# `just jobs=8 cores=8 deploy luna`. Empty jobs means nproc/4 of whichever
# machine ends up building, which with `on=` isn't this one.
jobs := ""
cores := "2"

# What builds the hosts' closures before deploy-rs activates them. `tri`:
# iets evaluates and triskaidekaphile builds across the build pool while it
# evaluates (`tri build`, modules/networking/build-pool.nix), so deploy-rs
# finds everything built. `nix`: deploy-rs builds with nix and its build
# hook, as before. Each deploy reports its phases to the local OTLP collector
# (Prometheus: deploy_duration_seconds{builder,phase}), so the two compare.
builder := "tri"

# Run the deploy from another host: `just on=luna deploy` ships the flake to
# luna and runs the deploy there, so luna builds and pushes closures out. Spares
# the machine you're on the CPU, and the uplink when luna is a target anyway.
on := ""

# Build the current config and activate it on every target that answers on
# the network right now. Offline ones are reported and skipped, not fatal, so
# this is safe to run whenever. `just deploy luna phobos` narrows it.
#
# A skipped host is still built, and left on luna for it to pick up when it's
# back (modules/services/catch-up.nix). Phones aren't.
#
# Targets are `.#deployTargets`, one tagged entry each, contributed by the
# module that owns the kind:
#   infra   the Cloudflare/Tailscale infra (infra.nix). Goes first, so DNS for
#           a new vhost exists before a host asks ACME for its cert. tofu asks
#           before applying any change.
#   nixos   every hosts/ dir, through deploy-rs (deploy.nix)
#   phone   every phones/ dir, through arcanix-rebuild (phones.nix). The phone
#           fetches its closure itself.
#
# Every target is reached as root over ssh at its MagicDNS name, so this works
# the same off the home network, and the local machine is just another node:
# it runs from whichever host you happen to be sitting at.
deploy *names:
    #!/usr/bin/env bash
    set -euo pipefail
    started=$(date +%s)

    # One deploy per machine at a time: two racing each other (2026-12-20,
    # saturn twice a minute apart) fight over the same switches and catch-up
    # records. The lock file says who holds it. The detached unit below can't
    # inherit our fd, so the caller lets go just before starting it and the
    # unit takes it back, waiting a little for that handover.
    lock=${XDG_RUNTIME_DIR:-/tmp}/just-deploy.lock
    exec 9<>"$lock"
    handover=0; [ -z "${JUST_DEPLOY_DETACHED:-}" ] || handover=30
    if ! flock -w "$handover" 9; then
      echo "another deploy is running here: $(cat "$lock" 2>/dev/null || echo '(no details)')" >&2
      exit 1
    fi
    echo "pid $$${JUST_DEPLOY_UNIT:+ in user unit $JUST_DEPLOY_UNIT}, since $(date -d "@$started" '+%F %T'): deploy {{names}}" > "$lock"
    just _patched

    # One tab-separated line per target: name, kind, address.
    table=$(nix eval --json .#deployTargets | jq -r '
      to_entries[] | .key as $name | .value | to_entries[0]
      | [$name, .key, (.value.address // "-")] | @tsv')
    field() { awk -F'\t' -v n="$1" -v f="$2" '$1 == n { print $f }' <<<"$table"; }

    want=()
    if [ -z "{{names}}" ]; then
      mapfile -t want < <(cut -f1 <<<"$table")
    else
      for n in {{names}}; do
        [ -n "$(field "$n" 2)" ] || { echo "unknown target: $n ($(cut -f1 <<<"$table" | tr '\n' ' '))" >&2; exit 1; }
        want+=("$n")
      done
    fi
    of_kind() { for n in "${want[@]}"; do [ "$(field "$n" 2)" = "$1" ] && echo "$n"; done; true; }
    mapfile -t hosts < <(of_kind nixos)
    mapfile -t phones < <(of_kind phone)

    if [ -n "$(of_kind infra)" ]; then
      nix run .#infra -- apply
    fi
    rest=("${hosts[@]}" "${phones[@]}")
    [ ${#rest[@]} -gt 0 ] || exit 0

    # infra already ran here (it executes on luna regardless), so the remote
    # run gets the rest by name: an empty list would mean "everything + infra".
    if [ -n "{{on}}" ] && [ "{{on}}" != "$(hostname)" ]; then
      [ "$(field "{{on}}" 2)" = nixos ] || { echo "on= needs a host: {{on}}" >&2; exit 1; }
      addr=$(field "{{on}}" 3)
      # Source tree (uncommitted edits included) plus every pin, so the remote
      # eval is this one exactly, no git checkout needed over there. Pins'
      # own inputs are left for the remote to fetch from their locks.
      # --no-check-sigs: fetched trees are unsigned. Root over ssh owns the
      # box anyway (see infra.nix).
      src=$(nix flake archive --json --dry-run . | jq -r .path)
      nix copy --no-check-sigs --to "ssh-ng://root@$addr" "$src" $(just _pins)
      # -A: the remote deploy reaches the fleet as root with our keys, same as
      # from here. on= cleared so it can't bounce again. git because Lix shells
      # out to it for eval-time fetchGit (niri's cargo git deps), and root's
      # PATH on a server has none.
      tty=(); if [ -t 0 ] && [ -t 1 ]; then tty=(-t); fi
      exec ssh -A "${tty[@]}" "root@$addr" "cd $src && nix shell -f $(just _nixpkgs) just git --command \
        just on= jobs={{jobs}} cores={{cores}} builder={{builder}} deploy ${rest[*]}"
    fi

    # Deploying the host you're on: activation restarts units, and whatever ran
    # this may die with one of them. A T3 Code agent's scope gets stopped by the
    # restarted server, and a shell under any other restarted unit dies with it.
    # deploy-rs goes too, the confirm never arrives, and magic rollback undoes a
    # good deploy. So it runs in a transient unit of its own and we follow its
    # journal. If the caller dies, the deploy carries on, and
    # `journalctl --user -u 'deploy-*'` still has the tail. Interrupting
    # systemd-run alone leaves the unit running, hence the INT trap for Ctrl-C.
    self=false
    for h in "${hosts[@]}"; do [ "$h" = "$(hostname)" ] && self=true; done
    if [ -z "${JUST_DEPLOY_DETACHED:-}" ] && $self; then
      unit="deploy-$(date +%s)"
      since=$(date '+%Y-%m-%d %H:%M:%S')
      journalctl --user -f -o cat -u "$unit" --since "$since" 9>&- & follow=$!
      trap 'systemctl --user stop "$unit"; kill "$follow" 2>/dev/null; exit 130' INT
      rc=0
      # The unit takes the lock over (above).
      exec 9>&-
      systemd-run --user --quiet --wait --collect --same-dir --unit="$unit" \
        -E PATH="$PATH" -E JUST_DEPLOY_DETACHED=1 -E JUST_DEPLOY_UNIT="$unit" ${SSH_AUTH_SOCK:+-E SSH_AUTH_SOCK} \
        just on= jobs={{jobs}} cores={{cores}} builder={{builder}} deploy "${rest[@]}" || rc=$?
      sleep 1; kill "$follow" 2>/dev/null || true
      exit "$rc"
    fi

    # Probe over SSH rather than ping: a host can answer ICMP while sshd is down
    # or absent, and that's the case deploy-rs would choke on. All in parallel —
    # an offline target otherwise costs the full connect timeout, serially.
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
    for n in "${rest[@]}"; do
      ( ssh -o BatchMode=yes -o ConnectTimeout=4 -o StrictHostKeyChecking=accept-new \
          "root@$(field "$n" 3)" true >/dev/null 2>&1 && : > "$tmp/$n" ) &
    done
    wait
    online() {
      for n in "$@"; do
        if [ -e "$tmp/$n" ]; then echo "  $n ($(field "$n" 3)): online" >&2; echo "$n"
        else echo "  $n ($(field "$n" 3)): offline, skipping" >&2; fi
      done
    }
    # The host that keeps the skipped ones' systems. It can't do that for itself.
    keeper=$(nix eval --raw -f myLib/site.nix catch_up.host)
    keeper_ssh="root@$(field "$keeper" 3)"
    ssh_keeper() { ssh -o BatchMode=yes -o ConnectTimeout=4 -o StrictHostKeyChecking=accept-new "$keeper_ssh" "$@" </dev/null; }
    skipped=()
    for h in "${hosts[@]}"; do [ -e "$tmp/$h" ] || [ "$h" = "$keeper" ] || skipped+=("$h"); done
    mapfile -t hosts < <(online "${hosts[@]}")
    mapfile -t phones < <(online "${phones[@]}")
    if [ $(( ${#hosts[@]} + ${#phones[@]} + ${#skipped[@]} )) -eq 0 ]; then
      echo "nothing reachable — nothing to deploy" >&2
      exit 1
    fi

    jobs="{{jobs}}"
    [ -n "$jobs" ] || jobs=$(nproc | awk '{n = int($1 / 4); print (n < 1 ? 1 : n)}')
    failed=()
    # What happened to each target, for the summary at the end.
    declare -A result=()
    for n in "${rest[@]}"; do [ -e "$tmp/$n" ] || result[$n]="offline"; done

    if [ ${#hosts[@]} -gt 0 ]; then
      # This deploy replaces whatever an earlier one left for these hosts. A
      # host ignores a record older than its last switch anyway, so failing
      # here is no reason to stop. Withdrawn up front rather than per host as
      # each one lands: catch-up's client relies on the deploy withdrawing
      # before it looks for an attempt (_catch-up/client.sh). The old ones are
      # kept here to put back for any host this run doesn't deploy after all.
      ssh_keeper "cd /var/lib/catch-up-server/records 2>/dev/null || exit 0
        for h in ${hosts[*]}; do [ ! -e \$h ] || echo \"\$h \$(cat \$h)\"; done" > "$tmp/old-records" \
        || echo ">> couldn't read old catch-up records on $keeper" >&2
      ssh_keeper catch-up-record clear "$started" "${hosts[@]}" \
        || echo ">> couldn't clear old catch-up records on $keeper" >&2
      # One that's activating its record right now would fight deploy-rs over
      # the switch lock. With the record gone it can't start another.
      for h in "${hosts[@]}"; do
        ssh -o BatchMode=yes -o ConnectTimeout=4 "root@$(field "$h" 3)" '
          for i in $(seq 300); do
            [ -e /var/lib/catch-up/attempt ] || exit 0
            [ "$i" -gt 1 ] || echo ">> waiting for '"$h"' to finish catching up" >&2
            sleep 3
          done; exit 1' </dev/null || echo ">> $h may still be catching up, deploying anyway" >&2
      done

      # -f our pinned nixpkgs: the CLI matches the one the activation wrappers
      # are built from, rather than the ambient registry.
      # --skip-checks: deploy-rs's pre-deploy `nix flake check` evaluates every
      # host (stylix's palette IFD builds included) just to schema-check the
      # deploy attrset, which costs minutes on luna and which the deploy itself
      # would fail on anyway. A manual `nix flake check` still runs it.
      # Each phase to the collector as a gauge; never in the deploy's way.
      report() {
        local builder=$1 ok=$2 attrs
        attrs=$(jq -nc --arg b "$builder" --arg ok "$ok" --arg n "${#hosts[@]}" --arg tri "$tri_ok" \
          '[{key: "builder", value: {stringValue: $b}}, {key: "ok", value: {stringValue: $ok}},
            {key: "hosts", value: {stringValue: $n}}, {key: "tri_ok", value: {stringValue: $tri}}]')
        jq -nc --argjson a "$attrs" --arg t "$(date +%s%N)" \
          --argjson build "$build_s" --argjson deploy "$deploy_s" '
          {resourceMetrics: [{resource: {attributes: [{key: "service.name", value: {stringValue: "deploy"}}]},
            scopeMetrics: [{scope: {name: "just deploy"}, metrics: [{name: "deploy.duration", unit: "s",
              gauge: {dataPoints: [
                {attributes: ($a + [{key: "phase", value: {stringValue: "build"}}]), timeUnixNano: $t, asDouble: $build},
                {attributes: ($a + [{key: "phase", value: {stringValue: "deploy-rs"}}]), timeUnixNano: $t, asDouble: $deploy},
                {attributes: ($a + [{key: "phase", value: {stringValue: "total"}}]), timeUnixNano: $t, asDouble: ($build + $deploy)}
              ]}}]}]}]}' \
          | curl -s -m 3 -o /dev/null -H 'Content-Type: application/json' --data-binary @- \
              "${OTEL_EXPORTER_OTLP_ENDPOINT:-http://127.0.0.1:4318}/v1/metrics" || true
      }
      builder={{builder}}
      if [ "$builder" = tri ] && ! command -v tri >/dev/null; then
        echo ">> no tri here (not a build pool member): deploy-rs builds with nix" >&2
        builder=nix
      fi
      t0=$(date +%s.%N)
      # "false" when tri's build failed and deploy-rs built with nix after
      # all: such a deploy is neither builder's number
      tri_ok=-
      prewarm=
      if [ "$builder" = tri ]; then
        # The profiles deploy-rs is about to ask for, built first. A failure
        # here isn't the deploy's: deploy-rs builds whatever is still missing.
        echo ">> building ${hosts[*]} with tri" >&2
        profiles=()
        for h in "${hosts[@]}"; do profiles+=(".#deploy.nodes.$h.profiles.system.path"); done
        tri_ok=true
        # deploy-rs's evaluations of the same hosts, run during the build so
        # deploy-rs's own hit iets' cache (see deploy-rs-nix.sh). Only the
        # cache sees what it does.
        if command -v tri-deploy-rs-nix >/dev/null; then
          tri-deploy-rs-nix --prewarm .#deploy "${hosts[@]}" >/dev/null 2>&1 & prewarm=$!
        fi
        # tri hands any failure to the real nix by itself; here deploy-rs
        # does that, so tri_ok stays a fact about iets and triskaidekaphile
        IETS_NIX_FALLBACK=never TRISKAIDEKAPHILE_PURPOSE=deploy tri build --no-link -v "${profiles[@]}" \
          || { tri_ok=false; echo ">> tri build failed; deploy-rs builds what's missing with nix" >&2; }
      fi
      t1=$(date +%s.%N)
      ok=true
      # deploy-rs evaluates every host again with nix, 20 s a host here; with
      # tri, iets does that evaluation (tri-deploy-rs-nix as `nix`,
      # modules/networking/_build-pool/deploy-rs-nix.sh). A host from before
      # it has the bash tri, which did the same run as `nix`.
      shim=()
      if [ "$builder" = tri ]; then
        shimdir=$(mktemp -d)
        ln -s "$(command -v tri-deploy-rs-nix || command -v tri)" "$shimdir/nix"
        # a tri from before its nix mode would fail deploy-rs outright
        if TRI_REAL_NIX="$(command -v nix)" "$shimdir/nix" --version >/dev/null 2>&1; then
          shim=(env TRI_REAL_NIX="$(command -v nix)" TRI_DEPLOY_HOSTS="${hosts[*]}" PATH="$shimdir:$PATH")
        fi
      fi
      # deploy-rs's first evaluations would only repeat one still going
      [ -z "$prewarm" ] || wait "$prewarm" || true
      # One deploy-rs per host: given them all, it stops at the first that
      # fails and never tries the rest (2027-01-01: luna failed, saturn was
      # never attempted), and by default also revokes the ones it already
      # switched. One at a time, not in parallel: deploying the machine this
      # runs on restarts its tailscaled, which would cut every other host's
      # activation mid-confirm and magic-roll it back, and each run's
      # evaluation peaks at several GB. Each host's own magic rollback still
      # guards it.
      nixpkgs=$(just _nixpkgs)
      # This machine last, for the same tailscaled reason: from luna, luna
      # would otherwise sit between callisto and saturn.
      order=()
      for h in "${hosts[@]}"; do [ "$h" = "$(hostname)" ] || order+=("$h"); done
      for h in "${hosts[@]}"; do [ "$h" != "$(hostname)" ] || order+=("$h"); done
      for h in "${order[@]}"; do
        echo ">> deploying $h" >&2
        if "${shim[@]}" nix run -f "$nixpkgs" deploy-rs -- --skip-checks --targets ".#$h" -- \
            --fallback --max-jobs "$jobs" --cores {{cores}} |& tee "$tmp/deploy-$h.log" >&2; then
          result[$h]=deployed
        else
          why=$(grep -a '\[ERROR\]' "$tmp/deploy-$h.log" | tail -n1 | sed 's/.*\[ERROR\] *//' | cut -c1-240 || true)
          result[$h]="FAILED: ${why:-deploy-rs exited non-zero, its output is above}"
          failed+=("$h"); ok=false
        fi
      done
      t2=$(date +%s.%N)
      build_s=$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.3f", b - a }')
      deploy_s=$(awk -v a="$t1" -v b="$t2" 'BEGIN { printf "%.3f", b - a }')
      report "$builder" "$ok"
    fi

    # A host that was online but didn't deploy gets back whatever record it
    # had, so this run costs it nothing it would otherwise have caught up to.
    # It gets no record of this deploy: a failed activation would just fail
    # again unattended, and it needs eyes anyway (the summary names it).
    for h in "${hosts[@]}"; do
      [ "${result[$h]:-}" != deployed ] || continue
      read -r _ at path < <(grep "^$h " "$tmp/old-records" 2>/dev/null) || continue
      if ssh_keeper catch-up-record set "$at" "$h" "$path" >&2; then
        result[$h]+="; its earlier catch-up record ($path) is back"
      else
        result[$h]+="; its earlier catch-up record couldn't be put back"; failed+=("catch-up:$h")
      fi
    done

    # Before the phones, which can take an hour: a phone that hangs (or gets
    # killed) must not cost the offline hosts their records, as 2027-01-01's
    # did. A keeper deployed just now already has catch-up-record.
    leave() {
      local h=$1 path
      path=$(nix build --no-link --print-out-paths --fallback --max-jobs "$jobs" --cores {{cores}} \
        ".#deploy.nodes.$h.profiles.system.path") || return 1
      if [ "$(hostname)" != "$keeper" ]; then
        nix copy --no-check-sigs --substitute-on-destination --to "ssh-ng://$keeper_ssh" "$path" || return 1
      fi
      ssh_keeper catch-up-record set "$started" "$h" "$path" || return 1
      echo ">> $h is offline, left $path on $keeper for it" >&2
      result[$h]="offline, left on $keeper for catch-up"
    }
    if [ ${#skipped[@]} -gt 0 ]; then
      if ! ssh_keeper 'command -v catch-up-record' >/dev/null; then
        echo ">> $keeper can't take records (offline, or not deployed with catch-up yet)" >&2
        for h in "${skipped[@]}"; do result[$h]="offline, NO catch-up record ($keeper can't take one)"; done
        failed+=("${skipped[@]/#/catch-up:}")
      else
        if command -v tri >/dev/null && [ "{{builder}}" = tri ]; then
          IETS_NIX_FALLBACK=never TRISKAIDEKAPHILE_PURPOSE=deploy tri build --no-link -v \
            $(printf '.#deploy.nodes.%s.profiles.system.path ' "${skipped[@]}") \
            || echo ">> tri build failed; nix builds what's missing" >&2
        fi
        for h in "${skipped[@]}"; do
          leave "$h" || { result[$h]="offline, NO catch-up record (its closure didn't build or copy)"; failed+=("catch-up:$h"); }
        done
      fi
    fi

    # A phone's APKs built for another system (t3code-fork-android: its SDK
    # only runs on x86_64) can't be built on the phone, so one CI hasn't
    # pushed to hestia yet made the phone download 1.3 GiB of build inputs and
    # fail on "platform mismatch" (2026-12-21, 12-29, 2027-01-02). Those get
    # built here and put on the keeper, whose harmonia the phone also
    # substitutes from (modules/phone/my-nixpkgs.nix). Prints why not on failure.
    site=$(nix eval --json -f myLib/site.nix)
    hestia_x86=$(jq -r '"http://\(.hestia.host).\(.tailnet_domain):\(.hestia.ports."x86_64-linux")"' <<<"$site")
    keeper_cache=$(jq -r '"https://\(.catch_up.host).\(.tailnet_domain):\(.catch_up.port)"' <<<"$site")
    served() { local base=${2#/nix/store/}; curl -sf -m 10 -o /dev/null "$1/${base%%-*}.narinfo"; }
    foreign_apks() {
      local p=$1 apks drv out roots=/nix/var/nix/gcroots/phone-apks/$1 rooted=false
      apks=$(nix eval --json ".#arcanixConfigurations.$p" --apply '
        c: let sys = c._module.args.pkgs.stdenv.hostPlatform.system; in
        map (a: { drv = a.apk.drvPath; out = "${a.apk}"; })
          (builtins.filter (a: a.apk ? drvPath && a.apk.system != sys) c.config.android.packages)') \
        || { echo "its packages didn't evaluate"; return 1; }
      while read -r drv out; do
        [ -n "$drv" ] || continue
        served "$hestia_x86" "$out" && continue
        echo ">> $p: ${out#/nix/store/*-} isn't in hestia yet, building it here for $keeper to serve" >&2
        nix build --no-link --fallback --max-jobs "$jobs" --cores {{cores}} "$drv^*" >&2 \
          || { echo "${out#/nix/store/*-} isn't in hestia and didn't build here"; return 1; }
        # Rooted before the copy, as catch-up-record does: luna collects
        # garbage by itself when its disk runs low.
        $rooted || ssh_keeper "rm -rf $roots && mkdir -p $roots" \
          || { echo "${out#/nix/store/*-} isn't in hestia, and $keeper is out of reach"; return 1; }
        rooted=true
        ssh_keeper "ln -sfnT $out $roots/${out#/nix/store/}" || true
        if [ "$(hostname)" != "$keeper" ]; then
          nix copy --no-check-sigs --substitute-on-destination --to "ssh-ng://$keeper_ssh" "$out" >&2 \
            || { echo "${out#/nix/store/*-} isn't in hestia and didn't copy to $keeper"; return 1; }
        fi
        served "$keeper_cache" "$out" \
          || { echo "${out#/nix/store/*-} is on $keeper but its cache at $keeper_cache doesn't serve it"; return 1; }
      done < <(jq -r '.[] | "\(.drv) \(.out)"' <<<"$apks")
    }

    # arcanix-rebuild reaches the phone with plain `ssh` from PATH and takes
    # no ssh options, so keepalives go in through a wrapper there: on
    # 2027-01-01 the session went silent when the switch restarted the
    # phone's sshd and tailscaled, and sat for an hour and a half. The
    # timeout is for whatever else hangs; a big APK download takes minutes.
    mkdir "$tmp/ssh"
    printf '#!/bin/sh\nexec %q -o ServerAliveInterval=15 -o ServerAliveCountMax=4 "$@"\n' "$(command -v ssh)" > "$tmp/ssh/ssh"
    chmod +x "$tmp/ssh/ssh"
    phone_timeout=60m
    # arcanix-rebuild takes no build flags, so the cap goes in through NIX_CONFIG.
    for p in "${phones[@]}"; do
      echo ">> $p" >&2
      if ! why=$(foreign_apks "$p"); then
        echo ">> $p skipped: $why" >&2
        result[$p]="skipped: $why"; failed+=("$p"); continue
      fi
      rc=0
      PATH="$tmp/ssh:$PATH" NIX_CONFIG=$'max-jobs = '"$jobs"$'\ncores = {{cores}}' \
        timeout --kill-after=1m "$phone_timeout" \
        nix run .#arcanix-rebuild -- switch --flake ".#$p" --target-host "root@$(field "$p" 3)" \
        |& tee "$tmp/phone-$p.log" >&2 || rc=$?
      case $rc in
        0) result[$p]=deployed ;;
        124|137) result[$p]="FAILED: timed out after $phone_timeout"; failed+=("$p") ;;
        *) result[$p]="FAILED: $(grep -av '^\s*$' "$tmp/phone-$p.log" | tail -n1 | cut -c1-240)"; failed+=("$p") ;;
      esac
    done

    echo ">> summary" >&2
    for n in "${rest[@]}"; do printf '  %-10s %s\n' "$n" "${result[$n]:-not attempted}" >&2; done
    if [ ${#failed[@]} -gt 0 ]; then
      echo "failed: ${failed[*]}" >&2
      exit 1
    fi

# Which paths of a closure neither `caches` nor an upstream the hosts already use
# has a narinfo for; exits 1 if there are any. The caches default to luna's two
# hestia daemons, so this is how to tell whether hestia alone can serve a host:
# a green CI run or a working deploy can't, both have other places to fetch from.
# `just cache_coverage /nix/store/...-nixos-system-luna-...`
# `just cache_coverage $(readlink /run/current-system) http://localhost:37515`
cache_coverage path *caches:
    #!/usr/bin/env bash
    set -euo pipefail
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
    site=$(nix eval --json -f myLib/site.nix)
    hestia=$(jq -r '"http://\(.hestia.host).\(.tailnet_domain):\(.hestia.ports[])"' <<<"$site")
    read -ra caches <<<"{{caches}}"
    [ ${#caches[@]} -gt 0 ] || mapfile -t caches <<<"$hestia"
    ports=$(jq -r '.hestia.ports | map(tostring) | join("|")' <<<"$site")
    mapfile -t upstreams < <(nix config show --json \
      | jq -r '.substituters.value[] | sub("\\?.*"; "") | sub("/$"; "")' | sort -u \
      | grep -vE ":($ports)\$" | grep -vxF "$(printf '%s\n' "${caches[@]%/}")")

    # A path that isn't here: what an empty store would have to fetch for it.
    { nix path-info -r "{{path}}" 2>/dev/null \
      || nix build --dry-run --no-link --store "$tmp/store" "{{path}}" 2>&1 \
      | sed -n 's#^  \(/nix/store/\)#\1#p'; } | sort -u > "$tmp/left"
    total=$(wc -l < "$tmp/left")
    [ "$total" -gt 0 ] || { echo "no closure for {{path}}: not in the store, nor in any substituter" >&2; exit 2; }

    # Drops what $1 serves from $tmp/left. Anything but a 200 or a 404 is a cache
    # that didn't answer, which must not read as a hole in it.
    ask() {
      sed -E "s#^/nix/store/([a-z0-9]{32})-.*#url = \"$1/\1.narinfo\"\noutput = /dev/null#" "$tmp/left" > "$tmp/urls"
      curl --silent --parallel --parallel-max 32 --retry 3 --connect-timeout 10 \
        --write-out '%{http_code} %{url}\n' --config "$tmp/urls" > "$tmp/codes" || true
      if grep -qvE '^(200|404) ' "$tmp/codes"; then
        echo "$1 did not answer for every path:" >&2
        grep -m3 -vE '^(200|404) ' "$tmp/codes" >&2; exit 2
      fi
      sed -nE 's#^200 .*/([a-z0-9]{32})\.narinfo$#/nix/store/\1-#p' "$tmp/codes" > "$tmp/served"
      grep -vFf "$tmp/served" "$tmp/left" > "$tmp/next" || true
      mv "$tmp/next" "$tmp/left"
      printf '%6d  %s\n' "$(wc -l < "$tmp/served")" "$1" >&2
    }
    for url in "${caches[@]%/}" "${upstreams[@]}"; do
      [ ! -s "$tmp/left" ] || ask "$url"
    done

    cat "$tmp/left"
    missing=$(wc -l < "$tmp/left")
    echo "$missing of $total paths served by none of them" >&2
    [ "$missing" -eq 0 ]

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
# A wipe also takes a machine still running some other Linux (root ssh with the
# fleet keys): nixos-anywhere kexecs it into its installer first, a step it
# skips on the stick. kexec drops wifi, so that machine needs ethernet, and it
# can hang outright (callisto's Clevo went black and never came back): the stick
# is the reliable route.
#
# `just install ganymede`, `just install ganymede 192.168.178.50 disko`
install host addr="installer" mode="mount":
    #!/usr/bin/env bash
    set -euo pipefail
    case "{{mode}}" in mount|disko) ;; *) echo "mode must be mount or disko" >&2; exit 1 ;; esac
    just _patched
    cfg=".#nixosConfigurations.{{host}}.config"

    phases=disko,install
    [ "{{mode}}" = disko ] && phases=kexec,$phases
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
      # A wipe takes /etc/opnix-token with it; every host's op-secrets reads it,
      # so bring this machine's along and secrets render on first boot.
      install -D -m0640 /etc/opnix-token "$files/etc/opnix-token"
      # op-secrets fetches over the network, so a wifi-only host could never
      # render the PSK that gets it on the network. Render those few here.
      nix eval --json "$cfg.myNixOS.secrets" --apply \
        's: map (n: { inherit (s.${n}) reference path; }) (builtins.filter (n: builtins.substring 0 7 n == "wifiPsk") (builtins.attrNames s))' \
        | jq -r '.[] | "\(.reference) \(.path)"' | while read -r ref dest; do
          install -d -m0751 "$files$(dirname "$dest")"
          (umask 077; OP_SERVICE_ACCOUNT_TOKEN=$(cat /etc/opnix-token) op read "$ref" > "$files$dest")
          echo ">> pre-rendered $dest"
        done
      # Carry the old SSH host keys over if the disk still mounts: they're the
      # build pool's identity (ssh_host_ed25519_key.pub) and in every known_hosts.
      ssho=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null)
      # Only a nix-carrying target (the stick) can take the mount script; some
      # other Linux about to be kexec'd has no old NixOS disk to rescue keys from.
      mount=$(nix build --no-link --print-out-paths "$cfg.system.build.mountScript")
      if ssh "${ssho[@]}" "root@{{addr}}" 'command -v nix-store' >/dev/null \
        && NIX_SSHOPTS="${ssho[*]}" nix copy --to "ssh://root@{{addr}}" "$mount" \
        && ssh "${ssho[@]}" "root@{{addr}}" "$mount >/dev/null 2>&1 && ls /mnt/etc/ssh/ssh_host_ed25519_key >/dev/null"; then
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

# Take a host's nixos-facter hardware report into hosts/<host>/facter.json,
# probed on the host itself as root over the tailnet. USB is dropped: it's
# whatever happens to be plugged in that moment (luna's FPGA boards), so it
# churns, and facter only reads it to spot fingerprint readers.
# `just facter saturn mars`
facter +hosts:
    #!/usr/bin/env bash
    set -euo pipefail
    facter=$(nix build --no-link --print-out-paths -f "$(just _nixpkgs)" nixos-facter)
    # First contact takes the host key on trust: the tailnet already
    # authenticated the node, and a fresh install has a new key anyway.
    export NIX_SSHOPTS="-o StrictHostKeyChecking=accept-new"
    failed=()
    for h in {{hosts}}; do
      addr=$(nix eval --raw ".#deployTargets.$h.nixos.address")
      if ! ssh $NIX_SSHOPTS -o ConnectTimeout=5 "root@$addr" true 2>/dev/null; then
        echo ">> $h is offline, skipped" >&2; failed+=("$h"); continue
      fi
      nix copy --to "ssh-ng://root@$addr" "$facter"
      ssh $NIX_SSHOPTS "root@$addr" "$facter/bin/nixos-facter --log-level warn -o /dev/stdout" \
        | jq --sort-keys 'del(.hardware.usb)' > "hosts/$h/facter.json.tmp"
      mv "hosts/$h/facter.json.tmp" "hosts/$h/facter.json"
      echo ">> hosts/$h/facter.json"
    done
    [ ${#failed[@]} -eq 0 ] || { echo "skipped: ${failed[*]}" >&2; exit 1; }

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
#
# tack comes straight from its pin, not `nix run .#tack`: that evaluates the
# whole flake first, so one unreachable input (codeberg 504ing) or a patched
# tree not yet in the store stopped every pin from updating.
#
# A pin tack can't update (fetch error, patch no longer applying) stays at its
# old lock and the others still bump; the run only fails on anything else.
# Held-back pins are listed on stderr and, as `<pin>\t<reason>` lines, in
# $TACK_HELD_BACK when set (update.yml's streak tracking reads it).
update_pins *pins:
    #!/usr/bin/env bash
    set -uo pipefail
    export GITHUB_TOKEN="${GITHUB_TOKEN:-$(gh auth token 2>/dev/null || true)}"
    sys=$(nix eval --impure --raw --expr builtins.currentSystem)
    tack=$(nix build --no-link --print-out-paths -f .tack "tack.packages.$sys.tack") || exit 1
    log=$(mktemp)
    trap 'rm -f "$log"' EXIT
    "$tack/bin/tack" update {{pins}} 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}
    # A patch that stopped applying leaves its rejects behind; the reason
    # line already names the hunks.
    find .tack/patches -name '*.rej' -delete
    held=$(sed -nE 's/^([A-Za-z0-9_.-]+): FAILED: (.*)$/\1\t\2/p' "$log")
    [ -z "${TACK_HELD_BACK:-}" ] || printf '%s' "$held${held:+$'\n'}" > "$TACK_HELD_BACK"
    if [ "$rc" -ne 0 ] && [ -z "$held" ]; then
      echo "tack update failed (exit $rc) without naming a pin" >&2; exit "$rc"
    fi
    # The lock just changed, and anything evaluating the flake next needs the
    # new patched trees in the store.
    just _patched || exit 1
    if [ -n "$held" ]; then
      echo -e "\033[1;33mheld back at their old lock:\033[0m $(cut -f1 <<<"$held" | tr '\n' ' ')" >&2
    fi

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

# Bump every pinned source (tack pins, packages) in place. This is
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

# Run OpenTofu against the Cloudflare infra (`just tf plan`); `just deploy` applies it
tf *args:
    nix run .#infra -- {{args}}
