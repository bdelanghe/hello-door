#!/usr/bin/env bash
# Knocks on the real program with the real OpenSSH client, on this machine
# only, with throwaway keys. Run it in CI, not on a machine someone uses.
set -euo pipefail

work=$(mktemp -d)
door=
cleanup() {
  [ -z "$door" ] || kill "$door" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

ssh-keygen -q -t ed25519 -N '' -C '' -f "$work/phone"
ssh-keygen -q -t ed25519 -N '' -C '' -f "$work/stranger"
HELLO_DOOR_PHONE_KEY=$(cat "$work/phone.pub") cargo build --locked --release
bin=target/release/hello-door

"$bin" new-key "$work/door-key" >/dev/null
"$bin" serve "$work/door-key" 2>"$work/log" &
door=$!
for _ in $(seq 50); do
  grep -q listening "$work/log" && break
  sleep 0.1
done
grep -q listening "$work/log"

address='[127.0.0.1]:47022'
echo "$address $(ssh-keygen -y -f "$work/door-key")" >"$work/known"
echo "$address $(cut -d' ' -f1,2 "$work/stranger.pub")" >"$work/known-changed"

knock() { # key, known-hosts file, then ssh arguments
  local key=$1 known=$2
  shift 2
  timeout 30 ssh -F /dev/null -p 47022 -i "$key" -o IdentitiesOnly=yes \
    -o IdentityAgent=none -o BatchMode=yes -o StrictHostKeyChecking=yes \
    -o UserKnownHostsFile="$known" -o GlobalKnownHostsFile=/dev/null \
    "$@"
}

refused() { # name, text that must appear, then knock arguments
  local name=$1 text=$2 status=0
  shift 2
  knock "$@" >"$work/out" 2>"$work/err" </dev/null || status=$?
  if [ "$status" = 0 ] || [ "$status" = 124 ]; then
    echo "FAIL: $name was allowed, or left hanging" >&2
    exit 1
  fi
  if ! grep -q "$text" "$work/err" || [ -s "$work/out" ]; then
    echo "FAIL: $name was refused for another reason" >&2
    cat "$work/err" >&2
    exit 1
  fi
  echo "ok: $name refused"
}

said=$(knock "$work/phone" "$work/known" hello@127.0.0.1 hello)
[ "$said" = 'Hello. The door works.' ]
echo 'ok: the phone key hears hello'

refused 'another key' 'Permission denied' "$work/stranger" "$work/known" hello@127.0.0.1 hello
refused 'another name' 'Permission denied' "$work/phone" "$work/known" root@127.0.0.1 hello
refused 'another command' 'exec request failed' "$work/phone" "$work/known" hello@127.0.0.1 id
refused 'a shell' 'shell request failed' "$work/phone" "$work/known" -T hello@127.0.0.1
refused 'sftp' 'subsystem request failed' "$work/phone" "$work/known" -s hello@127.0.0.1 sftp
refused 'a forward' 'open failed' "$work/phone" "$work/known" -W 127.0.0.1:22 hello@127.0.0.1
refused 'a terminal' 'PTY allocation request failed' "$work/phone" "$work/known" -tt hello@127.0.0.1
refused 'a forward back' 'remote port forwarding failed' "$work/phone" "$work/known" -N \
  -o ExitOnForwardFailure=yes -R 127.0.0.1:47023:127.0.0.1:22 hello@127.0.0.1
refused 'a changed door key' 'IDENTIFICATION HAS CHANGED' "$work/phone" "$work/known-changed" hello@127.0.0.1 hello

# The log holds known events only, never what the caller sent.
events='KeyAccepted|KeyRefused|Answered|WordRefused|ShellRefused|TerminalRefused|SubsystemRefused'
if grep -Ev "^hello-door: (listening on 127\.0\.0\.1:47022|$events)\$" "$work/log"; then
  echo 'FAIL: unexpected log line' >&2
  exit 1
fi
for event in ${events//|/ }; do
  grep -q "^hello-door: $event\$" "$work/log" || {
    echo "FAIL: $event was not logged" >&2
    exit 1
  }
done
echo 'ok: the log is complete and clean'
