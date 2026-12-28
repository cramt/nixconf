# One pass of catch-up.service: see modules/services/catch-up.nix.
# Environment: URL (luna's catch-up vhost), HOST, CONFIRM_TIMEOUT (seconds).
profile=/nix/var/nix/profiles/system

# Two lines, the record and the system to go back to. Exists exactly while an
# activation is unconfirmed, so finding one at startup means the last run died
# half way (power cut, crash). `just deploy` waits for it to go before it
# switches this host itself.
attempt=$STATE_DIRECTORY/attempt
# The last attempt that was rolled back, same format. Never tried again.
failed=$STATE_DIRECTORY/failed

current() { readlink -f "$profile"; }
record() { curl -fs --max-time 10 "$URL/records/$HOST"; }

activate() {
  nix-env -p "$profile" --set "$1" || return 1
  # A deploy-rs profile brings its own activation, which also fixes up
  # systemd-boot's default entry. A system from `nh os switch` has none, which
  # is why activate-rs can't do this: its rollback runs the previous
  # generation's deploy-rs-activate. 900 s is deploy.nix's activationTimeout.
  if [ -x "$1/deploy-rs-activate" ]; then
    PROFILE=$profile timeout 900 "$1/deploy-rs-activate"
  else
    timeout 900 "$1/bin/switch-to-configuration" switch
  fi
}

confirm() {
  local deadline=$((SECONDS + CONFIRM_TIMEOUT))
  while ((SECONDS < deadline)); do
    if curl -fs --max-time 10 -o /dev/null "$URL/nix-cache-info"; then return 0; fi
    sleep 2
  done
  return 1
}

roll_back() {
  local tried prev
  { read -r tried; read -r prev; } < "$attempt"
  case "$(current)" in
    "${tried#* }" | "$prev")
      echo "rolling back to $prev" >&2
      # --set, not --rollback: systemd-boot boots the newest generation, so
      # the good system has to become that.
      activate "$prev" || echo "activating $prev exited non-zero" >&2
      mv "$attempt" "$failed"
      exit 1
      ;;
    *)
      echo "someone switched this host meanwhile, leaving it alone"
      rm "$attempt"
      ;;
  esac
}

if [ -e "$attempt" ]; then
  echo "the last attempt was interrupted" >&2
  roll_back
fi

# No record, or luna out of reach: nothing to do until the next run.
wanted=$(record) || exit 0
if ! [[ $wanted =~ ^[0-9]+\ /nix/store/[a-z0-9]{32}-[A-Za-z0-9+._?=-]+$ ]]; then
  echo "malformed record: $wanted" >&2
  exit 1
fi
at=${wanted%% *}
new=${wanted#* }

# Every switch (deploy, nh, rollback) replaces the profile symlink, so its
# mtime is when someone last decided what this host runs. Only a deploy
# started after that may change it.
superseded() { [ "$(current)" = "$new" ] || [ "$at" -le "$(stat -c %Y "$profile")" ]; }
if superseded; then exit 0; fi

# Stays a failed unit until a newer deploy replaces the record.
if [ -e "$failed" ] && [ "$(head -n1 "$failed")" = "$wanted" ]; then
  echo "$new was rolled back here before, not trying again" >&2
  exit 1
fi

echo "catching up to $new"
# Unsigned paths, vouched for by luna's TLS certificate. From luna only: it
# holds the whole closure, and an ordinary substitution could turn into a build.
nix --extra-experimental-features nix-command copy --no-check-sigs --from "$URL" "$new"

printf '%s\n%s\n' "$wanted" "$(current)" > "$attempt.new"
sync "$attempt.new"
mv "$attempt.new" "$attempt"
sync "$STATE_DIRECTORY"

# The copy can take hours. `just deploy` withdraws the record first and looks
# for the attempt second, so checking in the opposite order here means one of
# the two always sees the other.
if [ "$(record)" != "$wanted" ] || superseded; then
  echo "superseded while fetching"
  rm "$attempt"
  exit 0
fi

if activate "$new" && confirm; then
  rm -f "${attempt:?}" "${failed:?}"
  echo "caught up to $new"
else
  echo "$new failed to activate, or cut this host off from $URL" >&2
  roll_back
fi
