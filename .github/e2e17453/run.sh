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
pip install -q protobuf grpcio-tools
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

hdiutil create -quiet -size 64m -fs APFS -volname RDE2E "$RUNNER_TEMP/rde2e.dmg"
hdiutil attach -quiet "$RUNNER_TEMP/rde2e.dmg"
HOME_DIR="$HOME/rd-e2e-home"
SHARED_DIR="/Users/Shared/rd-e2e"
VOL_DIR="/Volumes/RDE2E/rd-e2e"
TMP_SUB="/private/tmp/rd-e2e-sub"
mkdir -p "$HOME_DIR" "$SHARED_DIR" "$VOL_DIR" "$TMP_SUB"

"$BIN" --server > "$OUT/server-stdout.log" 2>&1 &
SPID=$!
for _ in $(seq 1 60); do
  nc -z 127.0.0.1 21118 2>/dev/null && break
  sleep 1
done
nc -z 127.0.0.1 21118 || { echo "direct server did not come up"; }

export SHOT_DIR="$OUT/shots" RESULTS="$OUT/results.json"
export CASES="[[\"home\",\"$HOME_DIR\",5242881],[\"shared\",\"$SHARED_DIR\",1048576],[\"volume\",\"$VOL_DIR\",1048576],[\"tmp-sub\",\"$TMP_SUB\",1048576],[\"home-again\",\"$HOME_DIR\",1048576]]"
python "$E/ctl.py" 2>&1 | tee "$OUT/ctl.log"

kill "$SPID" 2>/dev/null
sleep 2
cp -R "$HOME/Library/Logs/RustDesk" "$OUT/rustdesk-logs" 2>/dev/null
grep -rhE 'pasted to|paste|fsevent|clipboard|cliprdr|format|observ|panick|error' "$OUT/rustdesk-logs" 2>/dev/null | tail -80

{
  echo "### $LABEL"
  echo
  echo '```'
  cat "$OUT/sw_vers.txt"
  grep 'RESULT' "$OUT/ctl.log"
  echo '```'
} >> "$GITHUB_STEP_SUMMARY"
hdiutil detach -quiet /Volumes/RDE2E || true
