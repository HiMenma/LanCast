#!/usr/bin/env bash
# Build the LanCast Windows MyGo app (native UI shell + tray) and NSIS installer
# from macOS. Steps:
#   1. cross-compile the pure-Go CLI receiver (cmd/receiver, zero third-party deps)
#   2. bundle it as a MyGo platform resource (resources/windows-amd64/cli/receiver.exe)
#   3. run `go tool mygo build -platform windows/amd64` (installer included when
#      makensis is available on PATH or under work/tools/makensis)
#
# Usage: scripts/build-winapp.sh [--debug] [--skip-installer]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

DEBUG=0
SKIP_INSTALLER=0
for arg in "$@"; do
  case "$arg" in
    --debug) DEBUG=1 ;;
    --skip-installer) SKIP_INSTALLER=1 ;;
    *) echo "usage: $0 [--debug] [--skip-installer]" >&2; exit 2 ;;
  esac
done

echo "[1/3] Cross-compiling CLI receiver (pure Go stdlib)"
CGO_ENABLED=0 GOOS=windows GOARCH=amd64 go build -trimpath -ldflags "-s -w -H windowsgui" \
  -o build/windows/receiver.exe ./cmd/receiver
mkdir -p resources/windows-amd64/cli
cp build/windows/receiver.exe resources/windows-amd64/cli/receiver.exe

# Local makensis extracted under work/tools (e.g. brew fetch + tar, no global install).
NSIS_LOCAL="$ROOT/work/tools/makensis/makensis/3.13"
if [[ -x "$NSIS_LOCAL/bin/makensis" ]]; then
  export NSISDIR="$NSIS_LOCAL/share/nsis"
  export PATH="$NSIS_LOCAL/bin:$PATH"
fi
# Local osslsigncode (only needed on macOS when signing with certificates/code-signing.pfx).
OSSL_LOCAL="$ROOT/work/tools/osslsigncode/osslsigncode/2.17/bin"
if [[ -x "$OSSL_LOCAL/osslsigncode" ]]; then
  export PATH="$OSSL_LOCAL:$PATH"
fi
if [[ -f "$ROOT/certs/code-signing.pfx" ]]; then
  echo "Signing with certificates/code-signing.pfx (MYGO_WINDOWS_CERTIFICATE_PASSWORD must be set)"
fi
if ! command -v makensis >/dev/null 2>&1; then
  echo "WARNING: makensis not found; building without the Windows installer (-skip-installer)." >&2
  echo "         Install NSIS (e.g. brew install makensis) or extract a local copy under work/tools/makensis." >&2
  SKIP_INSTALLER=1
fi

OUT="build/mygo"
EXTRA=()
if [[ $DEBUG -eq 1 ]]; then
  OUT="build/mygo-debug"
  EXTRA+=(-debug)
fi
if [[ $SKIP_INSTALLER -eq 1 ]]; then
  EXTRA+=(-skip-installer)
fi
rm -rf "$OUT"

echo "[2/3] Building MyGo app for windows/amd64 -> $OUT"
go tool mygo generate >/dev/null
if [[ ${#EXTRA[@]} -gt 0 ]]; then
  go tool mygo build -platform windows/amd64 -o "$OUT" "${EXTRA[@]}"
else
  go tool mygo build -platform windows/amd64 -o "$OUT"
fi

echo "[3/3] Output files:"
find "$OUT/windows-amd64" -maxdepth 2 -type f ! -name '.mygo-files' -exec ls -lh {} \;
