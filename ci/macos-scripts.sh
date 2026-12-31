#!/usr/bin/env bash
# Runs the macOS scripts on Linux, in a throwaway home, with a small stand-in
# for launchctl. It shows the order of the steps and the last lines, not macOS.
# Usage: ci/macos-scripts.sh COMMIT (one that GitHub already has)
set -euo pipefail

commit=$1
work=$(mktemp -d)
export HOME="$work/home" STATE="$work/state"
mkdir -p "$HOME/Library/Application Support" "$STATE" "$work/bin"
folder="$HOME/Library/Application Support/hello-door"
start_file="$HOME/Library/LaunchAgents/tools.bounded.hello-door.plist"
cleanup() {
  local status=$?
  if [ "$status" != 0 ] && [ -e "$work/out" ]; then
    # Shown beside the failed check, where no log has to be opened.
    echo "::error::$(tail -n 25 "$work/out" | cut -c1-300 | awk '{printf "%s%%0A", $0}')"
  fi
  [ ! -e "$STATE/pid" ] || kill "$(cat "$STATE/pid")" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

cat >"$work/bin/launchctl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
  print) [[ $2 != */tools.* ]] || [ -e "$STATE/pid" ] ;;
  enable) rm -f "$STATE/disabled" ;;
  disable) touch "$STATE/disabled" ;;
  bootstrap)
    [ ! -e "$STATE/disabled" ]
    mapfile -t part < <(grep -oP '^    <string>\K[^<]*' "$3")
    part=("${part[@]//&amp;/\&}")
    part=("${part[@]//\/bin\/wait4path/test -d}") # macOS only
    log=$(grep -oP 'StandardErrorPath</key><string>\K[^<]*' "$3")
    "${part[@]}" 2>"$log" >/dev/null </dev/null &
    echo $! >"$STATE/pid"
    ;;
  bootout)
    [ -e "$STATE/pid" ]
    kill "$(cat "$STATE/pid")"
    rm "$STATE/pid"
    ;;
esac
STUB
chmod +x "$work/bin/launchctl"
export PATH="$work/bin:$PATH"

ends() { # expected start of the last line, then the command
  local want=$1 last
  shift
  "$@" >"$work/out" 2>&1 || true
  cat "$work/out"
  last=$(tail -n 1 "$work/out")
  [[ $last == "$want"* ]] || {
    echo "FAIL: wanted $want" >&2
    exit 1
  }
}

ssh-keygen -q -t ed25519 -N '' -C '' -f "$work/phone"
read -r kind key <"$work/phone.pub"
install() { bash -s "$@" <macos/install.sh; }

ends 'STOPPED: usage' install "$commit"
ends 'STOPPED: not an ed25519' install "$commit" ssh-rsa AAAA
# One check per line: set -e ignores a failure on the left of &&.
[ ! -e "$folder" ]
[ ! -e "$start_file" ]

ends 'INSTALLED: ' install "$commit" "$kind" "$key"
said=$(ssh -F /dev/null -p 47022 -i "$work/phone" -o IdentitiesOnly=yes -o IdentityAgent=none \
  -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  -o ConnectTimeout=10 hello@127.0.0.1 hello)
[ "$said" = 'Hello. The door works.' ]
ends 'STOPPED: the door is already loaded' install "$commit" "$kind" "$key"

off="$folder/program/bin/hello-door-off"
ends 'STOPPED: usage' bash "$off" remove
ends 'OFF: ' bash "$off"
[ -e "$STATE/disabled" ]
[ -e "$start_file" ]
[ -e "$folder/door-key" ]
ends 'OFF: ' bash "$off"
ends 'STOPPED: there already' install "$commit" "$kind" "$key"
cp "$off" "$work/off"
ends 'DELETED: ' bash "$work/off" delete
[ ! -e "$start_file" ]
[ ! -e "$folder" ]
ends 'DELETED: ' bash "$work/off" delete

# Something else on the port: nothing may be written.
nc -lk 127.0.0.1 47022 >/dev/null &
other=$!
sleep 1
ends 'STOPPED: something listens' install "$commit" "$kind" "$key"
kill "$other"
[ ! -e "$folder" ]
[ ! -e "$start_file" ]
echo 'ok: the macOS scripts say what they did'
