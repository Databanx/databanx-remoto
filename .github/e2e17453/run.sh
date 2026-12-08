#!/bin/bash
# Usage: run.sh <rustdesk binary> <label>
set -uo pipefail
BIN="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
LABEL="$2"
E="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$E/../.." && pwd)"
OUT="$RUNNER_TEMP/e2e-out"
mkdir -p "$OUT/shots"
sw_vers | tee "$OUT/sw_vers.txt"

python3 -m venv "$RUNNER_TEMP/venv"
. "$RUNNER_TEMP/venv/bin/activate"
pip install -q protobuf grpcio-tools zstandard
export GEN_DIR="$RUNNER_TEMP/gen"
mkdir -p "$GEN_DIR"
python -m grpc_tools.protoc -I "$ROOT/libs/base/protos" --python_out="$GEN_DIR" message.proto

export RD_PASSWORD="e2e-$(openssl rand -hex 8)"
CFG="$HOME/Library/Preferences/com.carriez.RustDesk"
mkdir -p "$CFG"
printf 'password = "%s"\n' "$RD_PASSWORD" > "$CFG/RustDesk.toml"
cat > "$CFG/RustDesk2.toml" <<'EOF'
[options]
direct-server = "Y"
custom-rendezvous-server = "127.0.0.1"
EOF

ME="$(id -un)"
# A second local account: owns the ACL folder, and plays the attacker in the hijack case.
sudo dscl . -create /Users/rdother
sudo dscl . -create /Users/rdother UserShell /bin/bash
sudo dscl . -create /Users/rdother UniqueID 5501
sudo dscl . -create /Users/rdother PrimaryGroupID 20
sudo dscl . -create /Users/rdother NFSHomeDirectory /Users/rdother
ACL_DIR="/Users/rdother/drop"
sudo mkdir -p "$ACL_DIR"
sudo chown -R rdother:staff /Users/rdother
sudo chmod 755 /Users/rdother
sudo chmod 700 "$ACL_DIR"
sudo chmod +a "$ME allow list,add_file,search,add_subdirectory,delete_child,readattr,writeattr,readextattr,writeextattr,readsecurity,file_inherit,directory_inherit" "$ACL_DIR"
id rdother
ls -lde "$ACL_DIR"
# An SMB share served by this Mac and mounted over loopback. Its folder belongs to rdother (700), so
# this account gets FSEvents only for the mounted path, as for a share on another machine.
SMB_PW="e2e-$(openssl rand -hex 6)"
sudo mkdir -p /Users/rdother/smbshare/rd-e2e && sudo chown -R rdother:staff /Users/rdother/smbshare
sudo chmod 700 /Users/rdother/smbshare
sudo dscl . -passwd /Users/rdother "$SMB_PW"
sudo pwpolicy -u rdother -sethashtypes SMB-NT on
sudo dscl . -passwd /Users/rdother "$SMB_PW"
sudo defaults write /Library/Preferences/SystemConfiguration/com.apple.smb.server EnabledServices -array disk
sudo sharing -a /Users/rdother/smbshare -S rdsmb
sudo launchctl enable system/com.apple.smbd
sudo launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.smbd.plist 2>/dev/null
sudo launchctl kickstart -k system/com.apple.smbd
sleep 3
mkdir -p "$HOME/rdsmb"
SMB_DIR=""
if mount_smbfs "//rdother:$SMB_PW@127.0.0.1/rdsmb" "$HOME/rdsmb"; then
  SMB_DIR="$HOME/rdsmb/rd-e2e"
  mount | grep rdsmb
else
  echo "SMB mount failed, skipping the smb case"
fi
swiftc -O "$E/attackwatch.swift" -o /Users/Shared/rd-attackwatch && chmod 755 /Users/Shared/rd-attackwatch

hdiutil create -quiet -size 64m -fs APFS -volname RDE2E "$RUNNER_TEMP/rde2e.dmg"
hdiutil attach -quiet "$RUNNER_TEMP/rde2e.dmg"
hdiutil create -quiet -size 64m -fs ExFAT -volname RDEXFAT "$RUNNER_TEMP/rdexfat.dmg"
hdiutil attach -quiet "$RUNNER_TEMP/rdexfat.dmg"
hdiutil create -quiet -size 64m -fs APFS -volname RDNOOWN "$RUNNER_TEMP/rdnoown.dmg"
hdiutil attach -quiet -owners off "$RUNNER_TEMP/rdnoown.dmg"
mount | grep -E 'RDE2E|RDEXFAT|RDNOOWN'
for v in /Volumes/RDE2E /Volumes/RDEXFAT /Volumes/RDNOOWN; do
  touch "$v/.probe"
  stat -f "$ME sees %N uid=%u" "$v/.probe"
  sudo -u rdother stat -f "rdother sees %N uid=%u" "$v/.probe"
  rm -f "$v/.probe"
done
HOME_DIR="$HOME/rd-e2e-home"
SHARED_DIR="/Users/Shared/rd-e2e"
VOL_DIR="/Volumes/RDE2E/rd-e2e"
TMP_SUB="/private/tmp/rd-e2e-sub"
EXFAT_DIR="/Volumes/RDEXFAT/rd-e2e"
NOOWN_DIR="/Volumes/RDNOOWN/rd-e2e"
MULTI_DIR="/Users/Shared/rd-e2e-multi"
mkdir -p "$HOME_DIR" "$SHARED_DIR" "$VOL_DIR" "$TMP_SUB" "$EXFAT_DIR" "$NOOWN_DIR" "$MULTI_DIR"
mkdir -p "$HOME/Downloads/rd-e2e" "$HOME/Desktop/rd-e2e" "$HOME/Documents/rd-e2e"

swiftc -O "$E/evlog.swift" -o "$RUNNER_TEMP/evlog"
"$RUNNER_TEMP/evlog" > "$OUT/events.log" 2>&1 &
EVPID=$!
"$BIN" --server > "$OUT/server-stdout.log" 2>&1 &
SPID=$!
for _ in $(seq 1 60); do
  nc -z 127.0.0.1 21118 2>/dev/null && break
  sleep 1
done
nc -z 127.0.0.1 21118 || { echo "direct server did not come up"; }

export SHOT_DIR="$OUT/shots" RESULTS="$OUT/results.json"
export CASES="$(python3 - "$HOME_DIR" "$SHARED_DIR" "$VOL_DIR" "$TMP_SUB" "$ACL_DIR" "$EXFAT_DIR" "$NOOWN_DIR" "$MULTI_DIR" "$HOME" "${SMB_DIR:-}" <<'EOF'
import json, sys
home, shared, vol, tmp, acl, exfat, noown, multi, user_home, smb = sys.argv[1:]
one = lambda label, dest, size: {"label": label, "dest": dest, "files": [[f"rd-e2e-{label}.bin", size]]}
print(json.dumps([
    one("home", home, 5242881),
    one("shared", shared, 1048576),
    one("volume", vol, 1048576),
    one("tmp-sub", tmp, 1048576),
    one("acl", acl, 1048576),
    one("exfat", exfat, 1048576),
    one("noowners", noown, 1048576),
    {"label": "multi", "dest": multi, "files": [
        ["rd-e2e-dir", -1], ["rd-e2e-dir\\a.bin", 300001], ["rd-e2e-dir\\sub", -1],
        ["rd-e2e-dir\\sub\\b.bin", 70001], ["rd-e2e-c.bin", 1048576]]},
    dict(one("hijack", home, 1048576), attacker=True, linger=12),
    dict(one("hijack-exfat", home, 1048576), attacker=True, linger=12, evil="/Volumes/RDEXFAT/rd-evil"),
    dict(one("hijack-noown", home, 1048576), attacker=True, linger=12, evil="/Volumes/RDNOOWN/rd-evil"),
    one("downloads", f"{user_home}/Downloads/rd-e2e", 1048576),
    one("desktop", f"{user_home}/Desktop/rd-e2e", 1048576),
    one("documents", f"{user_home}/Documents/rd-e2e", 1048576),
] + ([one("smb", smb, 1048576)] if smb else []) + [
    {"label": "reverse", "kind": "reverse", "dest": "/Users/Shared/rd-e2e-src", "src": "/Users/Shared/rd-e2e-src"},
    {"label": "text", "kind": "text", "dest": "-"},
    one("home-again", home, 1048576),
]))
EOF
)"
python "$E/ctl.py" 2>&1 | tee "$OUT/ctl.log"

kill "$SPID" 2>/dev/null
kill "$EVPID" 2>/dev/null
sleep 2
cp -R "$HOME/Library/Logs/RustDesk" "$OUT/rustdesk-logs" 2>/dev/null
grep -rhE 'pasted to|paste|fsevent|clipboard|cliprdr|format|observ|panick|error|ignore|owned by' "$OUT/rustdesk-logs" 2>/dev/null | tail -80

{
  echo "### $LABEL"
  echo
  echo '```'
  cat "$OUT/sw_vers.txt"
  grep 'RESULT' "$OUT/ctl.log"
  echo '```'
} >> "$GITHUB_STEP_SUMMARY"
cp "$OUT/attacker.log" "$OUT/attacker.txt" 2>/dev/null
for v in RDE2E RDEXFAT RDNOOWN; do hdiutil detach -quiet "/Volumes/$v" || true; done
umount "$HOME/rdsmb" 2>/dev/null || true
