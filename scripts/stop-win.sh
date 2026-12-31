#!/usr/bin/env bash
# Stop ONLY our deployed LanCast receiver (matched by exact executable path),
# unregister its scheduled task, and assert LanInputService is still Running.
# Firewall rules named LanCast-* are intentionally kept for normal app use.
set -euo pipefail

WIN_HOST="${WIN_HOST:-win-ai}"
TASK_NAME="${TASK_NAME:-LanCast-Receiver}"

PS=$(cat <<'PSEOF'
$ErrorActionPreference = 'Continue'
$dir = Join-Path $env:LOCALAPPDATA 'Programs\LanCast'
$exe = Join-Path $dir 'receiver.exe'
Get-ScheduledTask -TaskName 'LanCast-Receiver' -ErrorAction SilentlyContinue | Stop-ScheduledTask -ErrorAction SilentlyContinue
Get-CimInstance Win32_Process -Filter "Name = 'receiver.exe'" | Where-Object { $_.ExecutablePath -and $_.ExecutablePath.ToLowerInvariant() -eq $exe.ToLowerInvariant() } | ForEach-Object {
    Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
}
Start-Sleep -Milliseconds 500
Unregister-ScheduledTask -TaskName 'LanCast-Receiver' -Confirm:$false -ErrorAction SilentlyContinue
# Also clean temporary debug task/files created by earlier development probes if present.
Get-ScheduledTask -TaskName 'LanCast-Dbg' -ErrorAction SilentlyContinue | ForEach-Object {
    Unregister-ScheduledTask -TaskName 'LanCast-Dbg' -Confirm:$false -ErrorAction SilentlyContinue
}
$left = @(Get-CimInstance Win32_Process -Filter "Name = 'receiver.exe'" | Where-Object { $_.ExecutablePath -and $_.ExecutablePath.ToLowerInvariant() -eq $exe.ToLowerInvariant() })
$li = Get-Service LanInputService
$liProc = Get-CimInstance Win32_Service -Filter "Name='LanInputService'"
"receiver remaining: $($left.Count)"
"LanInputService: $($li.Status) PID=$($liProc.ProcessId)"
Remove-Item -LiteralPath $MyInvocation.MyCommand.Path -Force -ErrorAction SilentlyContinue
if ($left.Count -ne 0) { exit 3 }
if ($li.Status -ne 'Running') { exit 4 }
PSEOF
)

TMP_PS="$(mktemp -t lancast_stop).ps1"
printf '%s\n' "$PS" > "$TMP_PS"
ssh -o BatchMode=yes "$WIN_HOST" 'if not exist "%LOCALAPPDATA%\Programs\LanCast" mkdir "%LOCALAPPDATA%\Programs\LanCast"' >/dev/null 2>&1 || true
scp -q "$TMP_PS" "${WIN_HOST}:AppData/Local/Programs/LanCast/stop_tmp.ps1"
rm -f "$TMP_PS"
ssh -o BatchMode=yes "$WIN_HOST" "powershell -NoProfile -ExecutionPolicy Bypass -File C:\\Users\\Menma\\AppData\\Local\\Programs\\LanCast\\stop_tmp.ps1" 2>&1 | grep -v -E 'post-quantum|store now|upgraded|OpenSSH|^\*\*' || true
