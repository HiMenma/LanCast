#!/usr/bin/env bash
# Deploy the pure-Go Windows receiver to win-ai and start it in Session 1.
# Never touches LanInput or ports 42051/5353; only stops receiver.exe at our exact path.
set -euo pipefail

WIN_HOST="${WIN_HOST:-win-ai}"
REMOTE_DIR="${REMOTE_DIR:-C:\\Users\\Menma\\AppData\\Local\\Programs\\LanCast}"
TASK_NAME="${TASK_NAME:-LanCast-Receiver}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXE="${1:-$ROOT/build/windows/receiver.exe}"
AUTO_ACCEPT="${AUTO_ACCEPT:-0}"
PIN="${PIN:-}"
CODEC="${CODEC:-auto}"
DECODER="${DECODER:-auto}"
EXIT_AFTER="${EXIT_AFTER:-}"

if [[ ! -f "$EXE" ]]; then
    (cd "$ROOT" && CGO_ENABLED=0 GOOS=windows GOARCH=amd64 go build -trimpath -ldflags "-s -w -H windowsgui" -o build/windows/receiver.exe ./cmd/receiver)
    EXE="$ROOT/build/windows/receiver.exe"
fi

LOCAL_SHA=$(shasum -a 256 "$EXE" | awk '{print $1}')
echo "local sha256: $LOCAL_SHA"

# Guard: LanInputService must be Running before we do anything.
LI_BEFORE=$(ssh -o BatchMode=yes "$WIN_HOST" "powershell -NoProfile -Command \"(Get-Service LanInputService).Status\"" 2>/dev/null | tr -d '\r\n ')
if [[ "$LI_BEFORE" != "Running" ]]; then
    echo "ABORT: LanInputService status is '$LI_BEFORE' (expected Running); refusing to proceed" >&2
    exit 2
fi

# Install dir aligned with the MyGo app's windows.installDirName ("LanCast"):
# %LOCALAPPDATA%\Programs\LanCast\receiver.exe
ssh -o BatchMode=yes "$WIN_HOST" 'if not exist "%LOCALAPPDATA%\Programs\LanCast" mkdir "%LOCALAPPDATA%\Programs\LanCast"' >/dev/null 2>&1 || true
scp -q "$EXE" "${WIN_HOST}:AppData/Local/Programs/LanCast/receiver_new.exe"

# Build remote PowerShell deploy script locally (avoids nested ssh quoting issues).
PS=$(cat <<PSEOF
\$ErrorActionPreference = 'Stop'
\$dir = Join-Path \$env:LOCALAPPDATA 'Programs\LanCast'
\$data = Join-Path \$dir 'data'
New-Item -ItemType Directory -Force -Path \$data | Out-Null
\$newExe = Join-Path \$dir 'receiver_new.exe'
\$exe = Join-Path \$dir 'receiver.exe'
\$actual = (Get-FileHash -Algorithm SHA256 \$newExe).Hash.ToLowerInvariant()
if (\$actual -ne '${LOCAL_SHA}') { throw "SHA256 mismatch: \$actual" }

# Only stop processes whose Path equals our exact receiver.exe path.
Get-CimInstance Win32_Process -Filter "Name = 'receiver.exe'" | Where-Object { \$_.ExecutablePath -eq \$exe } | ForEach-Object {
    Stop-Process -Id \$_.ProcessId -Force -ErrorAction SilentlyContinue
}
Start-Sleep -Milliseconds 300
Move-Item -Force \$newExe \$exe

# Remove ONLY auto-created Windows-Firewall prompt Block rules whose program
# filter is exactly our deployed receiver.exe path (created when nobody clicked
# the Windows Security Alert for receiver.exe). Never touch LanInput or others.
Get-NetFirewallRule -Direction Inbound -Action Block -ErrorAction SilentlyContinue | Where-Object { \$_.DisplayName -eq 'receiver.exe' } | ForEach-Object {
    \$app = \$_ | Get-NetFirewallApplicationFilter
    if (\$app.Program -and \$app.Program.ToLowerInvariant() -eq \$exe.ToLowerInvariant()) {
        Remove-NetFirewallRule -Name \$_.Name
    }
}
# Scoped firewall rules for our binary + ports (Private profile).
foreach (\$rule in @(
    @{Name='LanCast-TCP-47800'; Proto='TCP'; Port=47800},
    @{Name='LanCast-UDP-47801'; Proto='UDP'; Port=47801},
    @{Name='LanCast-UDP-47802'; Proto='UDP'; Port=47802}
)) {
    Get-NetFirewallRule -DisplayName \$rule.Name -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    New-NetFirewallRule -DisplayName \$rule.Name -Direction Inbound -Action Allow -Program \$exe -Protocol \$rule.Proto -LocalPort \$rule.Port -Profile Private -RemoteAddress LocalSubnet | Out-Null
}

\$argsList = @('--listen', '--stats-json', (Join-Path \$data 'stats.json'), '--log', (Join-Path \$data 'receiver.log'), '--codec', '${CODEC}', '--decoder', '${DECODER}')
if ('${AUTO_ACCEPT}' -eq '1') { \$argsList += '--auto-accept' }
if ('${PIN}' -ne '') { \$argsList += @('--pin', '${PIN}') }
if ('${EXIT_AFTER}' -ne '') { \$argsList += @('--exit-after', '${EXIT_AFTER}') }

\$argString = (\$argsList | ForEach-Object {
    if (\$_ -match '\s') { '"' + \$_ + '"' } else { \$_ }
}) -join ' '

\$action = New-ScheduledTaskAction -Execute \$exe -Argument \$argString -WorkingDirectory \$dir
\$principal = New-ScheduledTaskPrincipal -UserId ([Environment]::UserName) -LogonType Interactive -RunLevel Limited
\$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero)
Register-ScheduledTask -TaskName '${TASK_NAME}' -Action \$action -Principal \$principal -Settings \$settings -Force | Out-Null
Start-ScheduledTask -TaskName '${TASK_NAME}'
Start-Sleep -Seconds 3

\$procs = Get-CimInstance Win32_Process -Filter "Name = 'receiver.exe'" | Where-Object { \$_.ExecutablePath -eq \$exe }
\$procs | Select-Object ProcessId, SessionId, ExecutablePath | Format-Table -AutoSize | Out-String | Write-Output
\$li = Get-Service LanInputService
\$liProc = Get-CimInstance Win32_Service -Filter "Name='LanInputService'"
"LanInputService: \$(\$li.Status) PID=\$(\$liProc.ProcessId)"
PSEOF
)

TMP_PS="$(mktemp -t lancast_deploy).ps1"
printf '%s\n' "$PS" > "$TMP_PS"
scp -q "$TMP_PS" "${WIN_HOST}:AppData/Local/Programs/LanCast/deploy_tmp.ps1"
rm -f "$TMP_PS"
ssh -o BatchMode=yes "$WIN_HOST" "powershell -NoProfile -ExecutionPolicy Bypass -File C:\\Users\\Menma\\AppData\\Local\\Programs\\LanCast\\deploy_tmp.ps1" 2>&1 | grep -v -E 'post-quantum|store now|upgraded|OpenSSH|^\*\*' || true
