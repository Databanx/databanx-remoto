#!/bin/bash
# Reproduction harness for rustdesk/rustdesk#17489 on a GitHub-hosted macOS runner.
# The user --server logs "initial config sync from root failed" when it reaches the
# root service's _service socket but never gets Data::SyncConfig(Some(..)) back.
set -u

SCENARIO="$1"
case "$(uname -m)" in arm64) ARCH=aarch64 ;; *) ARCH=x86_64 ;; esac
WORK="${RUNNER_TEMP:-/tmp}/r17489"
OUT="$WORK/out"
mkdir -p "$WORK/dl" "$WORK/state" "$OUT"
UID_=$(id -u)
APP=/Applications/RustDesk.app
SVC_LABEL=com.carriez.RustDesk_service
AGT_LABEL=com.carriez.RustDesk_server
DAEMON_PLIST=/Library/LaunchDaemons/$SVC_LABEL.plist
AGENT_PLIST=/Library/LaunchAgents/$AGT_LABEL.plist
USER_PREFS="$HOME/Library/Preferences/com.carriez.RustDesk"
ROOT_PREFS=/var/root/Library/Preferences/com.carriez.RustDesk
USER_LOGS="$HOME/Library/Logs/RustDesk"
ROOT_LOGS=/var/root/Library/Logs/RustDesk
SUMMARY="$OUT/summary.txt"
echo "1970-01-01 00:00:00" >"$WORK/state/mark"

step() { echo; echo "=================== $(date +%T) $*"; }

dmg_of() {
  local v=$1 f="$WORK/dl/rustdesk-$1-$ARCH.dmg"
  [ -f "$f" ] || curl -fsSL --retry 3 -o "$f" \
    "https://github.com/rustdesk/rustdesk/releases/download/$v/rustdesk-$v-$ARCH.dmg"
  echo "$f"
}

app_version() {
  /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null
}

# Finder-style install: the old bundle goes to the Trash, the new one is copied by the user.
copy_app() {
  local v=$1 dmg mnt
  dmg=$(dmg_of "$v")
  mnt="$WORK/mnt-$v"
  mkdir -p "$mnt"
  hdiutil attach -readonly -nobrowse -mountpoint "$mnt" "$dmg" >/dev/null
  if [ -e "$APP" ]; then
    mkdir -p "$HOME/.Trash"
    sudo mv "$APP" "$HOME/.Trash/RustDesk-$(app_version)-$(date +%s).app"
  fi
  ditto "$mnt/RustDesk.app" "$APP"
  hdiutil detach "$mnt" -force >/dev/null
  echo "installed app version: $(app_version)"
}

write_user_prefs() {
  mkdir -p "$USER_PREFS"
  # Keep the peer off the public rendezvous server (AGENTS.md e2e rules).
  {
    echo "[options]"
    echo "direct-server = 'Y'"
    echo "custom-rendezvous-server = '127.0.0.1'"
    [ "${AUTO_UPDATE:-}" = Y ] && echo "allow-auto-update = 'Y'"
  } >"$USER_PREFS/RustDesk2.toml"
}

# What install.scpt does, plus the agent load the GUI performs after it.
install_services() {
  sudo "$APP/Contents/MacOS/service" --write-plists
  sudo mkdir -p "$ROOT_PREFS"
  sudo cp -f "$USER_PREFS/RustDesk.toml" "$ROOT_PREFS/" 2>/dev/null || true
  sudo cp -f "$USER_PREFS/RustDesk2.toml" "$ROOT_PREFS/" 2>/dev/null || true
  sudo launchctl bootout system/$SVC_LABEL 2>/dev/null || true
  sudo launchctl bootstrap system "$DAEMON_PLIST"
  launchctl bootstrap gui/"$UID_" "$AGENT_PLIST" 2>/dev/null ||
    sudo launchctl bootstrap gui/"$UID_" "$AGENT_PLIST"
}

logfiles() {
  sudo find "$USER_LOGS" "$ROOT_LOGS" -type f -name '*.log' 2>/dev/null | sort
}

# flexi_logger renames rCURRENT on every start, so select lines by timestamp, not offset.
snap() {
  date '+%Y-%m-%d %H:%M:%S' >"$WORK/state/mark"
}

newlines() {
  local f tag mark
  mark=$(cat "$WORK/state/mark" 2>/dev/null)
  logfiles | while read -r f; do
    tag=$(echo "$f" | sed -e "s|$HOME|~|" -e 's|/Library/Logs/RustDesk||')
    sudo cat "$f" | awk -v m="$mark" -v t="$tag" 'substr($0, 2, 19) >= m { print "[" t "] " $0 }'
  done
}

report() {
  local label=$1 new="$WORK/state/new-$1.txt"
  echo "::group::[$label] processes and sockets"
  echo "app version: $(app_version)"
  ps -axo pid,ppid,user,lstart,command | grep -i '[R]ustDesk' | grep -v repro.sh
  echo "-- launchd service"
  sudo launchctl print system/$SVC_LABEL 2>/dev/null | grep -E '^[[:space:]]*(state|pid|program|last exit code|runs) = '
  echo "-- launchd agent"
  launchctl print gui/"$UID_"/$AGT_LABEL 2>/dev/null | grep -E '^[[:space:]]*(state|pid|program|last exit code|runs) = '
  echo "-- unix sockets"
  sudo lsof -U 2>/dev/null | grep -E 'ipc_service|RustDesk-' | awk '{print $1, $2, $3, $NF}' | sort -u
  ls -la /tmp/RustDesk-service /tmp/RustDesk-"$UID_" 2>/dev/null
  echo "::endgroup::"
  newlines >"$new"
  cp "$new" "$OUT/"
  echo "::group::[$label] new log lines (filtered)"
  grep -E 'sync|ipc_service|Rejected|ipc server|start --server|Configuration|root-update|Update|tries|Username|panick|error|ERROR|WARN|occupied|takeover|server not started|try start server' "$new" | grep -vE 'test nat|api/|STUN|IPv6|Heartbeat|TCP proxy' | head -400
  echo "::endgroup::"
  local starts fail timed ok conn rej skip cfgrej
  starts=$(grep -c 'tries of ipc service connection: 30' "$new")
  fail=$(grep -c 'initial config sync from root failed' "$new")
  timed=$(grep -c 'timed out waiting .* for initial config sync' "$new")
  ok=$(grep -cE 'sync config from root|root config is empty' "$new")
  conn=$(grep -c 'failed to connect to ipc_service' "$new")
  rej=$(grep -c 'Rejected unauthorized connection on protected service-scoped IPC' "$new")
  skip=$(grep -c 'skipped config sync' "$new")
  cfgrej=$(grep -c 'Configuration sync rejected' "$new")
  local clientrej mainrej
  clientrej=$(grep -c 'Rejected service sync client' "$new")
  mainrej=$(grep -c 'Rejected Unix main IPC connection' "$new")
  echo "RESULT $SCENARIO [$label] console=$(stat -f '%u' /dev/console) locked=$(screen_locked) version=$(app_version) server_starts=$starts initial_sync_failed=$fail timed_out_3s=$timed synced_log=$ok connect_failed=$conn root_rejected=$rej skipped=$skip sync_rejected=$cfgrej sync_client_rejected=$clientrej main_ipc_rejected=$mainrej" |
    tee -a "$SUMMARY"
  snap
}

screen_locked() {
  ioreg -n Root -d1 2>/dev/null | grep -cE 'CGSSessionScreenIsLocked"=(Yes|true)'
}

console_state() {
  echo "console: $(stat -f '%Su(%u) mode=%Sp ctime=%Sc' /dev/console) locked=$(screen_locked)"
  who
}

# Apply a real macOS session event, then check what a fresh --server sees.
natural_trigger() {
  local name=$1
  shift
  step "trigger: $name"
  console_state
  snap
  "$@"
  echo "trigger command exit: $?"
  for i in 1 2 3 4 5; do sleep 2; console_state | head -1; done
  restart_server
  sleep 25
  report "$name-server-restart"
  sleep 30
  console_state
  restart_server
  sleep 25
  report "$name-server-restart-later"
}

require_password_on_lock() {
  defaults write com.apple.screensaver askForPassword -int 1
  defaults write com.apple.screensaver askForPasswordDelay -int 0
  sudo defaults write /Library/Preferences/com.apple.screensaver askForPassword -int 1
  sudo defaults write /Library/Preferences/com.apple.screensaver askForPasswordDelay -int 0
}

lock_keystroke() {
  osascript -e 'tell application "System Events" to keystroke "q" using {control down, command down}'
}

fus_login_window() {
  local cgs="/System/Library/CoreServices/Menu Extras/User.menu/Contents/Resources/CGSession"
  if [ -x "$cgs" ]; then
    "$cgs" -suspend
  else
    echo "CGSession not present on this image"
    return 1
  fi
}

display_sleep() {
  pmset displaysleepnow
}

wake_display() {
  caffeinate -u -t 3
}

wait_ready() {
  local i
  for i in $(seq 1 60); do
    if [ -S /tmp/RustDesk-service/ipc_service ] && [ -S /tmp/RustDesk-"$UID_"/ipc ]; then
      echo "sockets ready after ${i}s"
      return 0
    fi
    sleep 1
  done
  echo "sockets not ready after 60s"
  return 1
}

restart_server() {
  launchctl kickstart -k gui/"$UID_"/$AGT_LABEL 2>/dev/null ||
    sudo launchctl kickstart -k gui/"$UID_"/$AGT_LABEL
}

restart_service() {
  sudo launchctl kickstart -k system/$SVC_LABEL
}

wait_version() {
  local want=$1 limit=$2 i
  for i in $(seq 1 "$limit"); do
    if [ "$(app_version)" = "$want" ] && ! pgrep -f 'RustDesk --update' >/dev/null; then
      echo "version $want in place after ${i}s"
      return 0
    fi
    sleep 1
  done
  echo "version is $(app_version) after ${limit}s"
  return 1
}

base_install() {
  local v=$1
  step "install $v with services"
  write_user_prefs
  copy_app "$v"
  install_services
  wait_ready
  sleep 25
  report "install-$v"
}

step "environment"
sw_vers
uname -a
echo "uid=$UID_ user=$(id -un) console=$(stat -f '%Su(%u)' /dev/console)"
launchctl print gui/"$UID_" 2>/dev/null | head -5

case "$SCENARIO" in
fresh153)
  base_install 1.5.3
  for n in 1 2 3; do
    step "restart --server #$n"
    restart_server
    sleep 25
    report "server-restart-$n"
  done
  for n in 1 2; do
    step "restart service then --server #$n"
    restart_service
    sleep 3
    restart_server
    sleep 25
    report "service-restart-$n"
  done
  ;;
drag150to153)
  base_install 1.5.0
  step "replace the bundle with 1.5.3 while services keep running"
  copy_app 1.5.3
  sleep 10
  report "after-drag-no-restart"
  for n in 1 2; do
    step "restart --server #$n (root service still the 1.5.0 process)"
    restart_server
    sleep 25
    report "drag-server-restart-$n"
  done
  step "open the 1.5.3 GUI"
  open "$APP" || true
  sleep 30
  report "drag-gui-open"
  step "restart the root service, then --server"
  restart_service
  sleep 3
  restart_server
  sleep 25
  report "drag-service-restart"
  ;;
cliupdate150to153)
  base_install 1.5.0
  step "update 1.5.0 -> 1.5.3 through 1.5.0's --update <dmg> (runs 1.5.3 update.scpt)"
  dmg=$(dmg_of 1.5.3)
  sudo "$APP/Contents/MacOS/RustDesk" --update "$dmg" 2>&1 | tail -20
  wait_version 1.5.3 240
  sleep 30
  report "after-cli-update"
  for n in 1 2; do
    step "restart --server #$n"
    restart_server
    sleep 25
    report "cli-server-restart-$n"
  done
  ;;
console153)
  # The root service only accepts a non-root _service peer whose uid owns /dev/console.
  base_install 1.5.3
  console_uid=$(stat -f '%u' /dev/console)
  for owner in 0 502; do
    step "/dev/console owned by uid $owner (login window / another user's desktop), restart --server"
    snap
    sudo chown "$owner" /dev/console
    stat -f 'console owner now %Su(%u)' /dev/console
    restart_server
    sleep 25
    report "console-$owner-server-restart"
    step "restart the root service too, while /dev/console is still uid $owner"
    restart_service
    sleep 3
    restart_server
    sleep 25
    report "console-$owner-service-restart"
    step "give /dev/console back to uid $console_uid, restart --server"
    sudo chown "$console_uid" /dev/console
    stat -f 'console owner now %Su(%u)' /dev/console
    restart_server
    sleep 25
    report "console-restored-after-$owner"
  done
  ;;
badroot150 | badroot153 | badroot154)
  v="1.5.${SCENARIO#badroot15}"
  base_install "$v"
  ROOT2="$ROOT_PREFS/RustDesk2.toml"
  sudo cp -p "$ROOT2" "$WORK/root2.bak"
  echo "::group::valid root RustDesk2.toml"
  sudo cat "$ROOT2"
  echo "::endgroup::"
  show_root2() {
    echo "root RustDesk2.toml now: $(sudo stat -f '%z bytes, mtime=%Sm' "$ROOT2")"
    sudo head -c 200 "$ROOT2" | od -c | head -4
  }
  restore_root2() {
    sudo cp -p "$WORK/root2.bak" "$ROOT2"
  }
  corrupt_root2() {
    local kind=$1 size
    size=$(sudo stat -f '%z' "$WORK/root2.bak")
    case "$kind" in
    garbage) printf 'this is not toml = = [\n' | sudo tee "$ROOT2" >/dev/null ;;
    nul) sudo dd if=/dev/zero of="$ROOT2" bs="$size" count=1 2>/dev/null ;;
    truncated) sudo head -c $((size / 2)) "$WORK/root2.bak" | sudo tee "$ROOT2" >/dev/null ;;
    badutf8) printf '\377\376[options]\n' | sudo tee "$ROOT2" >/dev/null ;;
    empty) sudo truncate -s 0 "$ROOT2" ;;
    esac
    sudo chmod 600 "$ROOT2"
  }
  for kind in garbage nul truncated badutf8 empty; do
    step "root RustDesk2.toml: $kind, restart --server"
    corrupt_root2 "$kind"
    show_root2
    restart_server
    sleep 25
    report "$kind-server-restart"
    show_root2
    if [ "$kind" = garbage ]; then
      step "recovery attempt: restart the root service, then --server"
      restart_service
      sleep 3
      restart_server
      sleep 25
      report "$kind-service-restart"
      show_root2
      step "recovery attempt: run a root --server for 45s, as the login-window agent does after a reboot"
      sudo "$APP/Contents/MacOS/RustDesk" --server >/dev/null 2>&1 &
      sleep 45
      sudo pkill -f '^/Applications/RustDesk.app/Contents/MacOS/RustDesk --server$' -U 0 || true
      sleep 2
      show_root2
      restart_server
      sleep 25
      report "$kind-after-root-server"
    fi
    step "restore the valid root RustDesk2.toml, restart --server"
    restore_root2
    restart_server
    sleep 25
    report "$kind-restored"
  done
  ;;
fresh154)
  base_install 1.5.4
  for n in 1 2 3; do
    step "restart --server #$n"
    restart_server
    sleep 25
    report "server-restart-$n"
  done
  for n in 1 2; do
    step "restart service then --server #$n"
    restart_service
    sleep 3
    restart_server
    sleep 25
    report "service-restart-$n"
  done
  ;;
cliupdate153to154 | cliupdate150to154)
  from=${SCENARIO#cliupdate}
  from=${from%to154}
  from="${from:0:1}.${from:1:1}.${from:2:1}"
  base_install "$from"
  step "update $from -> 1.5.4 through --update <dmg>"
  dmg=$(dmg_of 1.5.4)
  sudo "$APP/Contents/MacOS/RustDesk" --update "$dmg" 2>&1 | tail -20
  wait_version 1.5.4 240
  sleep 30
  report "after-cli-update"
  for n in 1 2; do
    step "restart --server #$n"
    restart_server
    sleep 25
    report "cli-server-restart-$n"
  done
  ;;
drag153to154)
  base_install 1.5.3
  step "replace the bundle with 1.5.4 while services keep running"
  copy_app 1.5.4
  for n in 1 2; do
    step "restart --server #$n (root service still the 1.5.3 process)"
    restart_server
    sleep 25
    report "drag-server-restart-$n"
  done
  step "open the 1.5.4 GUI"
  open "$APP" || true
  sleep 30
  report "drag-gui-open"
  step "restart the root service, then --server"
  restart_service
  sleep 3
  restart_server
  sleep 25
  report "drag-service-restart"
  ;;
guifirst153 | guifirst154)
  v="1.5.${SCENARIO#guifirst15}"
  base_install "$v"
  step "stop --server, open the GUI so it hosts the server in-process"
  launchctl bootout gui/"$UID_"/$AGT_LABEL 2>/dev/null ||
    sudo launchctl bootout gui/"$UID_"/$AGT_LABEL
  sleep 3
  open "$APP"
  sleep 30
  report "gui-only"
  step "start the --server agent while the GUI holds the main IPC"
  launchctl bootstrap gui/"$UID_" "$AGENT_PLIST" 2>/dev/null ||
    sudo launchctl bootstrap gui/"$UID_" "$AGENT_PLIST"
  sleep 30
  report "agent-after-gui"
  sleep 30
  report "agent-after-gui-later"
  step "restart --server"
  restart_server
  sleep 25
  report "agent-restart"
  ;;
console154)
  base_install 1.5.4
  console_uid=$(stat -f '%u' /dev/console)
  step "/dev/console owned by uid 0, restart --server"
  sudo chown 0 /dev/console
  restart_server
  sleep 25
  report "console-0-server-restart"
  step "give /dev/console back to uid $console_uid, restart --server"
  sudo chown "$console_uid" /dev/console
  restart_server
  sleep 25
  report "console-restored"
  ;;
natural-lock)
  base_install 1.5.3
  require_password_on_lock
  natural_trigger lock-keystroke lock_keystroke
  ;;
natural-displaysleep)
  base_install 1.5.3
  require_password_on_lock
  natural_trigger display-sleep display_sleep
  natural_trigger display-wake wake_display
  ;;
natural-screensaver)
  base_install 1.5.3
  require_password_on_lock
  natural_trigger screensaver open -a ScreenSaverEngine
  ;;
natural-fus)
  base_install 1.5.3
  natural_trigger fus-login-window fus_login_window
  ;;
autoupdate150)
  AUTO_UPDATE=Y base_install 1.5.0
  step "wait for the 1.5.0 root service to auto-update"
  for i in $(seq 1 48); do
    v=$(app_version)
    [ "$v" != 1.5.0 ] && ! pgrep -f 'rustdesk_update.sh' >/dev/null && break
    sleep 10
  done
  echo "version after wait: $(app_version)"
  sleep 30
  report "after-auto-update"
  for n in 1 2; do
    step "restart --server #$n"
    restart_server
    sleep 25
    report "auto-server-restart-$n"
  done
  ;;
*)
  echo "unknown scenario $SCENARIO"
  exit 2
  ;;
esac

step "collect"
mkdir -p "$OUT/user-logs" "$OUT/root-logs"
cp -R "$USER_LOGS/." "$OUT/user-logs/" 2>/dev/null || true
sudo cp -R "$ROOT_LOGS/." "$OUT/root-logs/" 2>/dev/null || true
sudo cp /var/log/rustdesk_service.out /var/log/rustdesk_service.err "$OUT/" 2>/dev/null || true
sudo find /tmp -maxdepth 2 -name 'rustdesk_root_update.log' -exec cp {} "$OUT/" \; 2>/dev/null || true
sudo chown -R "$(id -u):$(id -g)" "$OUT"
echo "::group::summary"
cat "$SUMMARY"
echo "::endgroup::"
