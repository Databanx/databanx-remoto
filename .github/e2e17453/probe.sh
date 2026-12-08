#!/bin/bash
# Can this runner drive a Finder paste? Copies a real file, pastes it with Cmd+V.
set -x
sw_vers
id
launchctl managername
echo "probe $(date)" > /tmp/probe-src.txt
mkdir -p /Users/Shared/probe "$HOME/probe-home"
osascript -e 'set the clipboard to (POSIX file "/tmp/probe-src.txt")'
osascript -e 'clipboard info'
for dest in /Users/Shared/probe "$HOME/probe-home"; do
  osascript - "$dest" <<'EOF'
on run argv
  set dest to item 1 of argv
  tell application "Finder"
    activate
    close every window
    open (POSIX file dest as alias)
  end tell
  delay 2
  tell application "System Events"
    tell process "Finder" to set frontmost to true
    delay 0.5
    keystroke "v" using command down
  end tell
end run
EOF
  echo "osascript exit $?"
  sleep 3
  ls -la "$dest"
done
mkdir -p "$RUNNER_TEMP/probe"
screencapture -x "$RUNNER_TEMP/probe/screen.png"; echo "screencapture exit $?"
