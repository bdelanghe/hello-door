#!/usr/bin/env bash
# Does the phone notice when the door's own key changes?
# "start" puts a door with a temporary key on the port. The real key file is
# never opened, moved or changed: only the real door is stopped for a while.
# "end" puts the real door back. It also comes back by itself after the first
# hello, after 30 minutes, and after a restart.
# "check", from a new connection, shows that the test outlived the one before.
# Usage: key-test.sh start | check | end
# The last line begins with READY, RESTORED or STOPPED. Nothing else means success.
set -euo pipefail

label=tools.bounded.hello-door
folder="$HOME/Library/Application Support/hello-door"
program="$folder/program/bin/hello-door"
start_file="$HOME/Library/LaunchAgents/$label.plist"
test="$HOME/Library/Application Support/hello-door-key-test"
domain="gui/$(id -u)"
address=127.0.0.1
port=47022
limit=${HELLO_DOOR_TEST_SECONDS:-1800}
result='STOPPED: unexpected error'
undo=

stop() {
  result="STOPPED: $*"
  exit 1
}

loaded() { launchctl print "$domain/$label" >/dev/null 2>&1; }

# The key that the door on the port shows to anyone who asks.
shown() { ssh-keyscan -T 5 -t ed25519 -p "$port" "$address" 2>/dev/null </dev/null | awk '$2 == "ssh-ed25519" {print $2, $3}' || true; }

# Waits until the door on the port shows the key in this file.
shows() {
  local want _
  want=$(cat "$1")
  for _ in $(seq 80); do
    [ -z "$want" ] || [ "$(shown)" != "$want" ] || return 0
    sleep 0.5
  done
  return 1
}

# The short form that an iPhone reads out.
pairs() {
  ssh-keygen -l -E md5 -f "$1" | awk '{
    sub(/^MD5:/, "", $2)
    if (split($2, p, ":") != 16) exit 1
    print "first four " p[1], p[2], p[3], p[4] ", last four " p[13], p[14], p[15], p[16]
  }'
}

# Stops the temporary door, if it runs, and starts the real one, if it does not.
put_back() {
  local pid what _
  pid=$(cat "$test/pid" 2>/dev/null || true)
  if [ -n "$pid" ]; then
    what=$(ps -ww -p "$pid" -o command= 2>/dev/null || true)
    if [[ $what == *"$test/key"* ]]; then
      kill "$pid" 2>/dev/null || true
      # The port must be free before the real door wants it.
      for _ in $(seq 50); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
      done
    fi
  fi
  for _ in $(seq 20); do
    ! loaded || return 0
    launchctl bootstrap "$domain" "$start_file" >/dev/null 2>&1 || sleep 1
  done
  loaded
}

# Runs on after "start" has returned.
watch() {
  set +e
  trap '' HUP
  "$program" serve "$test/key" 2>"$test/log" &
  echo $! >"$test/pid"
  local deadline
  deadline=$(($(date +%s) + limit))
  while [ "$(date +%s)" -lt "$deadline" ] && [ ! -e "$test/end" ] && kill -0 $! 2>/dev/null; do
    if grep -q Answered "$test/log"; then
      sleep 3 # let the answer reach the phone
      break
    fi
    sleep 1
  done
  put_back
  rm -f "$test/watching"
}

clear_away() {
  rm -f "$test/key" "$test/real.pub" "$test/false.pub" "$test/log" "$test/pid" "$test/watcher" "$test/end" "$test/watching"
  rmdir "$test"
}

finish() {
  if [ -n "$undo" ]; then
    touch "$test/end"
    if put_back && shows "$test/real.pub"; then
      result="$result. The real door is back; run end"
    else
      result="$result. THE REAL DOOR IS NOT BACK"
    fi
  fi
  echo "$result"
}

start() {
  local tool
  for tool in launchctl nc ssh-keyscan ssh-keygen; do
    command -v "$tool" >/dev/null || stop "$tool is missing"
  done
  if [ ! -x "$program" ] || [ ! -e "$start_file" ]; then stop 'the door is not installed'; fi
  [ ! -e "$test" ] || stop 'a test is open already, or was not ended: run end'
  loaded || stop 'the real door is not running'
  mkdir "$test" 2>/dev/null || stop 'no room for the temporary key'

  shown >"$test/real.pub"
  if [ ! -s "$test/real.pub" ]; then
    clear_away
    stop 'the real door shows no key'
  fi
  "$program" new-key "$test/key" >/dev/null </dev/null || stop 'no temporary key. Nothing was changed; run end'
  ssh-keygen -y -f "$test/key" </dev/null | awk '{print $1, $2}' >"$test/false.pub"
  local real false
  real=$(pairs "$test/real.pub")
  false=$(pairs "$test/false.pub")
  [ "$real" != "$false" ] || stop 'the two keys look the same'

  undo=yes
  launchctl bootout "$domain/$label" >/dev/null 2>&1 || true
  local _
  for _ in $(seq 100); do
    loaded || nc -z "$address" "$port" >/dev/null 2>&1 || break
    sleep 0.1
  done
  if loaded || nc -z "$address" "$port" >/dev/null 2>&1; then stop 'the real door did not stop'; fi
  touch "$test/watching"
  watch </dev/null >/dev/null 2>&1 &
  echo $! >"$test/watcher"
  shows "$test/false.pub" || stop 'the temporary door does not answer'
  undo=
  echo "REAL key: $real"
  echo "TEMPORARY key: $false"
  result="READY: the temporary key is on the door for $((limit / 60)) minutes at most"
}

check() {
  [ -d "$test" ] || stop 'no test is open'
  kill -0 "$(cat "$test/watcher")" 2>/dev/null || stop 'nothing would bring the real door back by itself; run end'
  [ -e "$test/watching" ] || stop 'the test is over; run end'
  shows "$test/false.pub" || stop 'the temporary door does not answer; run end'
  echo "REAL key: $(pairs "$test/real.pub")"
  echo "TEMPORARY key: $(pairs "$test/false.pub")"
  result='READY: the temporary key is on the door'
}

end() {
  [ -d "$test" ] || stop 'no test is open'
  touch "$test/end"
  local _
  for _ in $(seq 40); do
    [ -e "$test/watching" ] || break
    sleep 1
  done
  put_back || stop 'THE REAL DOOR IS NOT BACK'
  shows "$test/real.pub" || stop 'the door does not show its real key'
  if grep -q Answered "$test/log" 2>/dev/null; then
    echo 'The temporary door DID say hello.'
  else
    echo 'The temporary door did not say hello.'
  fi
  clear_away
  result='RESTORED: the real door is back with its own key'
}

main() {
  trap finish EXIT
  umask 077
  PATH="$PATH:/usr/bin:/bin:/usr/sbin:/sbin"
  case "$#:${1-}" in
    1:start) start ;;
    1:check) check ;;
    1:end) end ;;
    *) stop 'usage: key-test.sh start | check | end' ;;
  esac
}

main "$@"
