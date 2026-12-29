#!/usr/bin/env bash
# Switches the door off, now and after a restart. It deletes nothing.
# With the word "delete" it then also deletes the door's own files.
# The last line begins with OFF, DELETED or STOPPED. Nothing else means success.
set -euo pipefail

label=tools.bounded.hello-door
folder="$HOME/Library/Application Support/hello-door"
start_file="$HOME/Library/LaunchAgents/$label.plist"
domain="gui/$(id -u)"
result='STOPPED: unexpected error'

stop() {
  result="STOPPED: $*"
  exit 1
}

main() {
  trap 'echo "$result"' EXIT
  PATH="$PATH:/usr/bin:/bin:/usr/sbin:/sbin"

  case "$#:${1-}" in
    0: | 1:delete) ;;
    *) stop 'usage: off.sh [delete]' ;;
  esac
  command -v nc >/dev/null || stop 'nc is missing'
  launchctl print "$domain" >/dev/null 2>&1 || stop 'this user is not logged in on the screen'
  launchctl disable "$domain/$label" || stop 'it could not be kept from starting again'
  launchctl bootout "$domain/$label" >/dev/null 2>&1 || true

  local _
  for _ in $(seq 100); do
    launchctl print "$domain/$label" >/dev/null 2>&1 || break
    sleep 0.1
  done
  ! launchctl print "$domain/$label" >/dev/null 2>&1 || stop 'the door is still loaded'
  ! nc -z 127.0.0.1 47022 >/dev/null 2>&1 || stop 'something still listens on port 47022'
  result='OFF: hello-door is stopped and stays off; its files are kept'

  if [ "${1-}" = delete ]; then
    result='STOPPED: the door is off, but not all files are deleted'
    rm -f "$start_file" "$folder/program" "$folder/door-key" "$folder/log"
    [ ! -d "$folder" ] || rmdir "$folder"
    result='DELETED: hello-door is off and its files are gone'
  fi
}

main "$@"
