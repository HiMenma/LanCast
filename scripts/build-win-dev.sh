#!/bin/bash
# Build the dev-icon variant of the Windows receiver (art/app-dev.ico).
# Go links every *.syso in the package directory and -overlay does not apply to
# .syso inputs, so we build from a throwaway package dir carrying the dev resource.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

if [ ! -f art/app-dev.ico ]; then
  echo "missing art/app-dev.ico — run: python3 scripts/make-icons.py" >&2
  exit 1
fi

DEV_SYSO="build/windows/rsrc_dev_windows_amd64.syso"
if [ ! -f "$DEV_SYSO" ]; then
  python3 scripts/make-win-syso.py art/app-dev.ico "$DEV_SYSO"
fi

TMP="cmd/receiver-dev-build"
rm -rf "$TMP"
trap 'rm -rf "$ROOT/$TMP"' EXIT
mkdir -p "$TMP"
cp cmd/receiver/main.go "$TMP/main.go"
cp "$DEV_SYSO" "$TMP/rsrc_windows_amd64.syso"

mkdir -p build/windows
CGO_ENABLED=0 GOOS=windows GOARCH=amd64 go build -trimpath -ldflags "-s -w -H windowsgui" \
  -o build/windows/receiver-dev.exe "./$TMP"
echo "built build/windows/receiver-dev.exe with art/app-dev.ico"
