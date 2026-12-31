#!/usr/bin/env bash
# Full Mac -> Windows 4K end-to-end acceptance (DESIGN.md §10.C).
# Deploys receiver, streams for DURATION seconds (default 25), polls stats.json
# every 2s via SSH, pulls backbuffer BMP, runs pure-Python pixel + FPS assertions,
# verifies LanInputService PID never changes, and stops our receiver + unregisters task.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WIN_HOST="${WIN_HOST:-win-ai}"
DURATION="${DURATION:-25}"
SNAPSHOT_AT="${SNAPSHOT_AT:-18}"
SOURCE="${SOURCE:-patternWindow}"   # patternWindow | synthetic | display
VARIANT="${VARIANT:-window}"        # window | synthetic (for pixel check geometry)
CODEC="${CODEC:-h264}"
PIN="${PIN:-246810}"
APP="$ROOT/build-release/Build/Products/Release/LanCast.app/Contents/MacOS/LanCast"
OUT_DIR="$ROOT/docs/verification"
mkdir -p "$OUT_DIR" "$ROOT/build/verify"

echo "[1/6] Pre-flight: LanInputService status/PID and clean receiver deploy"
LI_BEFORE_JSON=$(ssh -o BatchMode=yes "$WIN_HOST" "powershell -NoProfile -Command \"\$s=Get-Service LanInputService; \$p=(Get-CimInstance Win32_Service -Filter \\\"Name='LanInputService'\\\").ProcessId; Write-Output (\$s.Status.ToString() + '|' + \$p)\"" 2>/dev/null | tr -d '\r')
LI_STATUS_BEFORE="${LI_BEFORE_JSON%%|*}"
LI_PID_BEFORE="${LI_BEFORE_JSON##*|}"
echo "LanInputService before: $LI_STATUS_BEFORE PID=$LI_PID_BEFORE"
if [[ "$LI_STATUS_BEFORE" != "Running" ]]; then
    echo "ABORT: LanInputService not Running" >&2; exit 2
fi

(cd "$ROOT" && CGO_ENABLED=0 GOOS=windows GOARCH=amd64 go build -trimpath -ldflags "-s -w -H windowsgui" -o build/windows/receiver.exe ./cmd/receiver)
PIN="$PIN" CODEC=auto DECODER=auto "$ROOT/scripts/deploy-win.sh" > "$OUT_DIR/deploy_log.txt" 2>&1
# Verify PID of deployed receiver (Session 1 check)
RECV_PID_1=$(ssh -o BatchMode=yes "$WIN_HOST" "powershell -NoProfile -Command \"\$exe=Join-Path \$env:LOCALAPPDATA 'Programs\\LanCast\\receiver.exe'; (Get-CimInstance Win32_Process -Filter \\\"Name='receiver.exe'\\\" | Where-Object { \$_.ExecutablePath -eq \$exe } | Select-Object -First 1 -ExpandProperty ProcessId)\"" 2>/dev/null | tr -d '\r\n ')
echo "Receiver PID after deploy: $RECV_PID_1"

echo "[2/6] Start ${DURATION}s Mac -> $WIN_HOST stream (source=$SOURCE codec=$CODEC)"
rm -rf "$ROOT/work/e2e_accept_id"
caffeinate -dimsu -t $((DURATION + 20)) "$APP" \
    --e2e-send "${REMOTE_IP:-192.168.2.106}" --codec "$CODEC" --quality balanced \
    --pin "$PIN" --source "$SOURCE" --duration "$DURATION" --snapshot-at "$SNAPSHOT_AT" \
    --stats-out "$OUT_DIR/win_e2e_${CODEC}_latest.json" --data-dir "$ROOT/work/e2e_accept_id" \
    > "$OUT_DIR/e2e_sender_${CODEC}_${SOURCE}.log" 2>&1 &
MAC_PID=$!

echo "[3/6] Polling remote stats.json every 2s"
SAMPLES_JSONL="$ROOT/build/verify/stats_samples_${CODEC}.jsonl"
: > "$SAMPLES_JSONL"
t=0
while kill -0 "$MAC_PID" 2>/dev/null; do
    sleep 2
    t=$((t + 2))
    TMP_ST="$(mktemp -t lancast_st).json"
    if scp -q "${WIN_HOST}:AppData/Local/Programs/LanCast/data/stats.json" "$TMP_ST" 2>/dev/null; then
        python3 -c "
import json, sys
d = json.load(open('$TMP_ST'))
d['sampleAtSec'] = $t
print(json.dumps(d))
" >> "$SAMPLES_JSONL" || true
    fi
    rm -f "$TMP_ST"
done
wait "$MAC_PID" || true
echo "Mac sender finished"

echo "[4/6] Fetch final snapshot path, backbuffer BMP and post-checks"
FINAL_MAC_JSON="$OUT_DIR/win_e2e_${CODEC}_latest.json"
SNAP_PATH=$(python3 -c "import json; d=json.load(open('$FINAL_MAC_JSON')); print(d.get('snapshotPath') or '')")
if [[ -z "$SNAP_PATH" ]]; then
    # Fallback: latest snap_*.bmp in data dir
    SNAP_NAME=$(ssh -o BatchMode=yes "$WIN_HOST" "powershell -NoProfile -Command \"Get-ChildItem (Join-Path \$env:LOCALAPPDATA 'Programs\\LanCast\\data\\snap_*.bmp') | Sort-Object LastWriteTime -Descending | Select-Object -First 1 -ExpandProperty Name\"" 2>/dev/null | tr -d '\r\n')
    SNAP_REL="data/$SNAP_NAME"
else
    SNAP_NAME=$(python3 -c "import sys; p=sys.argv[1].replace(chr(92),'/'); print(p.rsplit('/',1)[-1])" "$SNAP_PATH")
    SNAP_REL="data/$SNAP_NAME"
fi
BMP_DEST="$OUT_DIR/snap_win_${CODEC}.bmp"
scp -q "${WIN_HOST}:AppData/Local/Programs/LanCast/$SNAP_REL" "$BMP_DEST"
sips -s format png "$BMP_DEST" --out "${BMP_DEST%.bmp}.png" >/dev/null

LI_AFTER_JSON=$(ssh -o BatchMode=yes "$WIN_HOST" "powershell -NoProfile -Command \"\$s=Get-Service LanInputService; \$p=(Get-CimInstance Win32_Service -Filter \\\"Name='LanInputService'\\\").ProcessId; Write-Output (\$s.Status.ToString() + '|' + \$p)\"" 2>/dev/null | tr -d '\r')
LI_PID_AFTER="${LI_AFTER_JSON##*|}"
RECV_PID_2=$(ssh -o BatchMode=yes "$WIN_HOST" "powershell -NoProfile -Command \"\$exe=Join-Path \$env:LOCALAPPDATA 'Programs\\LanCast\\receiver.exe'; (Get-CimInstance Win32_Process -Filter \\\"Name='receiver.exe'\\\" | Where-Object { \$_.ExecutablePath -eq \$exe } | Select-Object -First 1 -ExpandProperty ProcessId)\"" 2>/dev/null | tr -d '\r\n ')
echo "LanInputService after: $LI_AFTER_JSON; receiver PID now: $RECV_PID_2 (was $RECV_PID_1)"

python3 - "$SAMPLES_JSONL" "$OUT_DIR/win_e2e_stats.json" "$LI_PID_BEFORE" "$LI_PID_AFTER" <<'PYEOF'
import json, sys
src, dst, li_b, li_a = sys.argv[1:5]
samples = [json.loads(l) for l in open(src) if l.strip()]
# Filter samples that actually belong to our session (state == streaming)
streaming = [s for s in samples if s.get('state') == 'streaming']
obj = {
    "lanInputPidBefore": int(li_b or 0),
    "lanInputPidAfter": int(li_a or 0),
    "totalPolls": len(samples),
    "streamingPolls": len(streaming),
    "samples": samples,
}
with open(dst, "w") as f:
    json.dump(obj, f, indent=2)
PYEOF

echo "[5/6] Pixel + stability assertions"
python3 "$ROOT/scripts/verify-win-e2e.py" --bmp "$BMP_DEST" --stats-series "$OUT_DIR/win_e2e_stats.json" \
    --mode "$([[ "$SOURCE" == "display" ]] && echo desktop || echo pattern)" --variant "$VARIANT" \
    --out "$OUT_DIR/win_e2e_verify_${CODEC}_${SOURCE}.json"

echo "[6/6] Stop receiver and unregister scheduled task"
"$ROOT/scripts/stop-win.sh"
echo "E2E acceptance complete. Evidence in $OUT_DIR"
