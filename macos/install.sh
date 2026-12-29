#!/usr/bin/env bash
# Builds the door from one commit and starts it at login, for this user only.
# Usage: install.sh COMMIT ssh-ed25519 KEY
# The last line begins with INSTALLED or STOPPED. Nothing else means success.
set -euo pipefail

label=tools.bounded.hello-door
folder="$HOME/Library/Application Support/hello-door"
start_file="$HOME/Library/LaunchAgents/$label.plist"
domain="gui/$(id -u)"
address=127.0.0.1
port=47022
result='STOPPED: unexpected error'
started=
stage=

say() { echo "hello-door install: $*"; }

stop() {
  result="STOPPED: $*"
  exit 1
}

finish() {
  if [ -n "$started" ]; then
    launchctl disable "$domain/$label" || result="$result. It may start again at login"
    launchctl bootout "$domain/$label" || true
    if launchctl print "$domain/$label" >/dev/null 2>&1; then
      result="$result. It may still be running: use hello-door-off"
    else
      result="$result. Switched off again, files kept"
    fi
  fi
  [ -z "$stage" ] || rm -rf "$stage"
  echo "$result"
}

main() {
  trap finish EXIT
  umask 077
  PATH="$PATH:/usr/bin:/bin:/usr/sbin:/sbin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:$HOME/.nix-profile/bin"

  [ $# = 3 ] || stop 'usage: install.sh COMMIT ssh-ed25519 KEY'
  local commit=$1 phone_key="$2 $3"
  [[ $commit =~ ^[0-9a-f]{40}$ ]] || stop 'the commit must be 40 characters'
  [[ $phone_key =~ ^ssh-ed25519\ AAAAC3[A-Za-z0-9+/]{62}$ ]] || stop 'not an ed25519 public key'

  # Look before touching anything.
  local tool
  for tool in launchctl nix-build nc ssh ssh-keygen; do
    command -v "$tool" >/dev/null || stop "$tool is missing"
  done
  launchctl print "$domain" >/dev/null 2>&1 || stop 'this user is not logged in on the screen'
  ! launchctl print "$domain/$label" >/dev/null 2>&1 || stop 'the door is already loaded'
  if [ -e "$folder" ] || [ -L "$folder" ]; then stop "there already: $folder"; fi
  if [ -e "$start_file" ] || [ -L "$start_file" ]; then stop "there already: $start_file"; fi
  ! nc -z "$address" "$port" >/dev/null 2>&1 || stop "something listens on port $port"
  say 'checks passed, building and testing'

  stage=$(mktemp -d)
  # The nix language, not the shell, reads the names in this line.
  # shellcheck disable=SC2016
  nix-build -E '{ commit, phoneKey }: import "${fetchTarball "https://github.com/bdelanghe/hello-door/archive/${commit}.tar.gz"}/package.nix" { inherit phoneKey; }' \
    --argstr commit "$commit" --argstr phoneKey "$phone_key" \
    -o "$stage/program" >/dev/null </dev/null || stop 'the build or its tests failed'
  local built
  built=$(readlink "$stage/program")
  say "built $built"

  mkdir -p "$HOME/Library/LaunchAgents"
  mkdir "$folder"
  # This link also keeps nix from cleaning the program away.
  nix-store --realise "$built" --add-root "$folder/program" >/dev/null
  local print
  print=$("$folder/program/bin/hello-door" new-key "$folder/door-key" </dev/null) ||
    stop 'the program does not run here'

  # At login the nix store may not be there yet, so the start waits for it.
  cat >"$start_file" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/sh</string>
    <string>-c</string>
    <string>/bin/wait4path /nix/store &amp;&amp; exec "\$@"</string>
    <string>hello-door</string>
    <string>$folder/program/bin/hello-door</string>
    <string>serve</string>
    <string>$folder/door-key</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>ProcessType</key><string>Background</string>
  <key>StandardErrorPath</key><string>$folder/log</string>
</dict>
</plist>
PLIST
  chmod 0644 "$start_file"

  started=yes
  launchctl enable "$domain/$label"
  launchctl bootstrap "$domain" "$start_file" || stop 'macOS did not start it'
  local _
  for _ in $(seq 100); do
    grep -q "listening on $address:$port" "$folder/log" 2>/dev/null && break
    sleep 0.1
  done
  grep -q "listening on $address:$port" "$folder/log" || stop 'it does not listen'

  # A stranger's key must be refused, by this door and no other.
  ssh-keygen -q -t ed25519 -N '' -C '' -f "$stage/stranger" </dev/null
  echo "[$address]:$port $(ssh-keygen -y -f "$folder/door-key" </dev/null)" >"$stage/known"
  if ssh -F /dev/null -p "$port" -i "$stage/stranger" -o IdentitiesOnly=yes \
    -o IdentityAgent=none -o BatchMode=yes -o StrictHostKeyChecking=yes \
    -o UserKnownHostsFile="$stage/known" -o GlobalKnownHostsFile=/dev/null \
    -o ConnectTimeout=10 "hello@$address" hello </dev/null >"$stage/out" 2>&1; then
    stop 'a strange key was let in'
  fi
  grep -q 'Permission denied' "$stage/out" || stop 'the door did not answer as it should'
  say 'a strange key was refused'
  say "door key fingerprint: $print"

  started=
  result="INSTALLED: hello-door $commit listens on $address:$port"
}

main "$@"
