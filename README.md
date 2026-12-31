# LanCast — Low-Latency LAN Screen Streaming (Mac → Windows 4K / Mac → Mac)

[English](README.md) | [简体中文](README.zh-CN.md)

A 4K low-latency LAN screen casting tool:
- **Mac sender**: ScreenCaptureKit capture + VideoToolbox hardware encoding (HEVC Main / H.264 High) + custom UDP fragmentation / RS-FEC / AES-128-GCM / TCP control and pairing.
- **Windows 4K receiver (pure Go standard library, zero third-party dependencies)**: cross-compiled from Mac (`syscall.SyscallN` / `NewLazyDLL` calling Win32/COM), MF H.264 MFT (DXVA GPU path) or optional FFmpeg `d3d11va` pipeline decoding, D3D11 fullscreen PerMonitorV2 rendering (Mitchell-Netravali scaling + BT.709 + pure black letterbox + backbuffer BMP self-screenshot).
- **Mac → Mac receiver (same `.app` as the sender)**: SwiftUI Liquid Glass main window + VideoToolbox hardware decoding + `AVSampleBufferDisplayLayer` (`DisplayImmediately`, no `controlTimebase`) fullscreen/window rendering + HUD.

## Contents

- [Measured Performance](#measured-performance)
- [Architecture](#architecture)
- [Build and Test](#build-and-test)
- [Windows: MyGo Desktop App (GUI + Tray + Installer) and CLI Coexistence](#windows-mygo-desktop-app-gui--tray--installer-and-cli-coexistence)
- [Windows CLI-Only Receiver Deployment and One-Command Verification (scripts/)](#windows-cli-only-receiver-deployment-and-one-command-verification-scripts)
- [Mac App Usage and Permissions](#mac-app-usage-and-permissions)
- [Keyboard Shortcuts](#keyboard-shortcuts)
- [UI and Real Device Screenshots](#ui-and-real-device-screenshots)
- [Measuring Glass-to-Glass Latency with a 240fps Phone Slow-Motion Camera (G2G)](#measuring-glass-to-glass-latency-with-a-240fps-phone-slow-motion-camera-g2g)
- [Troubleshooting](#troubleshooting)
- [Known Limits and One-Time Manual Steps](#known-limits-and-one-time-manual-steps)

---

## Measured Performance

Test environment:
- Sending Mac: Apple M3, macOS 27.3.1, built-in display backing pixels 3420×2214 @ 60Hz (height not a multiple of 16).
- Receiving Windows (SSH `win-ai`, 192.168.2.106): Win11 Pro, AMD RX 6750 GRE 12GB, physical output **3840×2160 @ 60Hz**, DPI **168 (175%, PerMonitorV2)**, CPU Ryzen 5 5600X, Wi-Fi 6E (1.2 Gbps link).
- Clocks on both ends sync via TCP `PING`/`PONG` + `ClockSync`; latency figures are **software pipeline** (capture PTS → receiver render complete; the purely local "frame reassembly complete → on screen" segment is reported separately as `completeToPresentP50Ms`).

### 1. Milestone 0 Benchmarks (see `docs/BENCHMARK.md`)
| Item | Measured result |
|---|---|
| Mac SCK capture + VT HEVC `speedPrio=true` | 56.5 fps, steady-state encode latency P50 **13.1 ms** / P95 **24.6 ms**, average bitrate 10.9 Mbps |
| Mac SCK capture + VT H.264 `speedPrio=true` | 56.7 fps, steady-state P50 **28.1 ms** / P95 **50.7 ms** |
| Windows FFmpeg `d3d11va` pipeline decode 4K HEVC | bare HEVC frame-level look-ahead; feeding 60fps yields only **37.3 fps**, P50 **123.5 ms** (`+nobuffer` breaks HEVC reference frames and cannot be used) |
| Windows MF H.264 MFT (DXVA GPU path) | `burst 341 fps`, 60fps realtime 5s feed **59.8 fps**, per-frame Decode average **2.67 ms**, P95 **4.63 ms** |

**Default choices**: Mac→Windows `auto` = **H.264 High + MF MFT**; Mac→Mac `auto` = **HEVC + VT hardware decode**.

### 2. Mac → Windows 4K 25-Second End-to-End Acceptance (`patternWindow` clarity test pattern)
Evidence: `docs/verification/win_e2e_verify_h264_patternWindow.json`, `docs/verification/win_e2e_h264.json`, BMP `docs/verification/snap_win_h264.bmp` (not tracked, regenerable), PNG `docs/screenshots/win_e2e_4k_pattern.png`.

| Metric | Measured value |
|---|---|
| Duration / streaming FPS | 25 seconds continuous, sending **58.0 fps** (`framesSent=1431`) |
| Receiver steady-state `decodeFps` | **mean 57.0 fps** (20s steady window), `state` stays `streaming` throughout, **no process restart** |
| Client size / DPI / Session | `clientW=3840, clientH=2160, dpiForWindow=168`, Session 1 |
| End-to-end software pipeline latency (latest window P50) | **22~26 ms** (realtime steady-state P50 typically 22.2~24.5 ms, P95 about 25~39 ms, affected by Wi-Fi jitter) |
| Purely local segment (packet complete → on screen) | P50 **~0.5 ms** (same machine, excludes capture/encode/MFT internal buffering) |
| Letterbox pixels | Left/right pillarbox mean **RGB(0.0, 0.0, 0.0)**, max **0** (thresholds ≤1 / ≤3) |
| Left/right letterbox symmetry error | **1 px** (threshold ≤2 px) |
| Aspect ratio error | **0.000%** (threshold <0.5%) |
| 200px square scaled size | measured width **195 px**, expected **195.1 px** (error 0.05%) |
| Color blocks and edge white markers | White/black/red/green/blue/gray 6 color block center means all match BT.709 expectations; right/bottom 4px white markers R=255 |
| `LanInputService` | `Running` before and after the test, PID **4932 → 4932** (never restarted or stopped) |

> Real desktop SCK capture (`--source display`, screen content constantly changing): Windows decodes **58.0 fps**, pipeline P50 **22.1 ms**, 0 dropped frames, screenshot `docs/screenshots/win_e2e_desktop_4k.png` (taken before the `colorSpaceName` fix, current build has corrected color; on a static desktop SCK drops to ~30 fps automatically as a system power-saving behavior).

### 3. Mac → Mac Local Loopback (127.0.0.1, HEVC hardware decode)
Evidence: `docs/verification/mac_loopback_clean.json`, `docs/verification/mac_loopback_loss03.json`, screenshots `docs/screenshots/loopback_clean.png` and `loopback_loss03.png`.

| Scenario | Send FPS | Receiver decode FPS | HW decode | Decode time avg | Pipeline P50 / P95 | Loss recovery |
|---|---:|---:|---|---:|---|---|
| Lossless baseline 10 s (`--simulate-loss 0`) | 58.00 | **58.00** | Yes (VT) | 0.96 ms | **5.02 ms / 5.52 ms** | — |
| **0.3% simulated loss 15 s** | 58.00 | **58.00** | Yes (VT) | 0.95 ms | **5.03 ms / 6.04 ms** | 93 packets deliberately dropped: **RS-FEC recovered 66 fragments** + **NACK retransmitted 33 packets** (`retxCount=33`), triggered 2 IDR requests and recovered from all, no persistent stall |

---

## Architecture

```
                        ┌────────────── Mac sender (LanCast.app) ─────────────┐
  Display / Window /    │ ScreenCaptureKit (sRGB+BT.709 NV12) → frame slots   │
  system picker         │   (never drops an encoded P-frame)                  │
                        │ VideoToolbox HEVC/H.264 HW encode (RealTime, no B-  │
                        │   frames, AVCC→AnnexB)                              │
                        └──────────────┬──────────────────────────────────────┘
                                       │ Annex B frames
              ┌────────────────────────▼──────────────────────────┐
              │ SenderCore: RS-FEC (GF256 0x11d, K=12, P:2/IDR:3)  │
              │ AES-128-GCM (4B salt || 8B packetSeq, AAD=40B hdr) │
              │ Token-bucket Pacer + burst shaping → UDP :47801    │
              │   (1392B packets)                                  │
              └────────────────────────┬──────────────────────────┘
                                       │ UDP 1392B fixed packet (40B hdr + 1336B block + 16B tag)
   TCP :47800 control channel          │ Reverse: NACK / IDR_REQ (UDP + TCP redundancy) / PONG
  (HELLO/PIN/AUTH/ACCEPT/STATS/ ──────┤
   PING/PONG/SNAPSHOT/CLOCK_SYNC)      │
                        ┌──────────────▼───────────────────────────────────────┐
                        │ Windows receiver receiver.exe (pure Go stdlib, zero │
                        │ third-party deps)                                    │
                        │ UDP reassembly + RS-FEC recovery + NACK + 6ms frame  │
                        │ deadline + NEED_IDR                                  │
                        │ ┌─ MF H.264 MFT (DXVA GPU) ── default, ~58-60fps, ~2.7ms
                        │ └─ FFmpeg d3d11va pipeline ── fallback (high latency, not default)
                        │ D3D11 fullscreen PMv2: Mitchell scaling + BT.709 + pure black bars
                        └──────────────────────────────────────────────────────┘

  Mac → Mac: same LanCast.app; receiver uses VTDecompressionSession (HW HEVC/H.264)
             → AVSampleBufferDisplayLayer (resizeAspect, DisplayImmediately, no controlTimebase)
```

The wire format, RS-FEC generator matrix, nonce/HKDF derivation, and reassembly/NACK/IDR state machine are implemented in both Go (`internal/`) and Swift (`mac/LanCastCore/`), and verified byte-identical in both directions against the same golden vectors `testdata/protocol_vectors.json`.

---

## Build and Test

### 1. Go (local Mac + Windows cross-compile)
```bash
# Unit tests and race detector (protocol header/control frames/RS-FEC/golden vectors/crypto/Aspect-Fit/reassembly and NACK/IDR state machine)
go test ./...
go test -race ./internal/...

# Windows cross-compile and static checks (zero third-party dependencies)
GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go vet ./...
CGO_ENABLED=0 GOOS=windows GOARCH=amd64 go build -trimpath \
  -ldflags "-s -w -H windowsgui" -o build/windows/receiver.exe ./cmd/receiver
```
You can also use `make test`, `make vet-win`, `make build-win`, `make build-mac`.

### 2. macOS App and XCTest
```bash
# Pure-logic cross-language golden vectors and loopback unit tests (XCTest, 9 items)
swift test --package-path mac/LanCastCore

# Debug / Release App build (this project uses a hand-written xcodeproj, no xcodegen)
xcodebuild -project mac/LanCast.xcodeproj -scheme LanCast -configuration Debug \
  -derivedDataPath build build
xcodebuild -project mac/LanCast.xcodeproj -scheme LanCast -configuration Release \
  -derivedDataPath build-release build
# Outputs:
#   build/Build/Products/Debug/LanCast.app
#   build-release/Build/Products/Release/LanCast.app
```

---

## Windows: MyGo Desktop App (GUI + Tray + Installer) and CLI Coexistence

The Windows side has two usage modes that share the same decode/render/protocol kernel (`internal/win`):

| Mode | Entry point | Description |
|---|---|---|
| **MyGo desktop App (recommended for end users)** | Installed `LanCast.exe` (**double-click with no arguments**) | MyGo native UI (D3D11 drawing, no WebView2 needed) + notification-area tray icon and menu, open-at-login, single instance, preferences store, install/uninstall and signed auto-update |
| **Standalone CLI receiver (automation/deployment)** | `receiver.exe`, or `LanCast.exe <arguments>` | Any command-line argument makes `LanCast.exe` behave exactly like the original CLI (`--self-test-ui`, `--exit-after`, `--auto-accept`, `--pin`, `--windowed` and all others are kept) |

### 1. GUI Features
- **Main window**: device name, LAN IP, 6-digit pairing PIN (auto-generated on first run and persisted), live connection state (Not Connected / Waiting for Cast / Pairing / Casting with decoder and `fps · Mbps`), "Start Receiving / Stop Receiving" button.
- **First-run guide**: the window shows "Open LanCast on your Mac, choose to cast to this device, then enter the pairing code."
- **Settings**: TCP control port (default 47800), UDP media port (default 47801), 6-digit pairing code, fullscreen/windowed mode, open at login (MyGo `App.SetOpenAtLogin`). "Save and Apply" validates ports and PIN, writes to MyGo preferences store (`%APPDATA%\LanCast\preferences.json`), and restarts the receiver kernel.
- **Tray**: separate colored tray icon (dev builds automatically use the cyan `art/app-dev.ico` / `art/tray-dev.png`), menu with current status, "Start/Stop Receiving", "Show Main Window", "Quit LanCast"; shares the same kernel state as the main window. Closing the main window only hides to the tray; the process and receiving keep running.
- **Video display window**: created on demand (desktop is not covered when idle), topmost in fullscreen mode, automatically hidden when casting ends or "Stop Receiving" is clicked.
- **Single instance**: guaranteed by MyGo `RequestSingleInstanceLock`; double-clicking again does not start a second process competing for the port, but brings the existing window to the front.
- **Internationalization**: UI strings go through MyGo catalogs (`locales/en.json` is the source language, English fallback; `locales/zh-Hans.json` is Simplified Chinese), so the UI has no Chinese residue when the system is English.

### 2. Building the Installer (cross-build on Mac)
Prerequisites (MyGo official requirements): Go 1.27+; `mygo.config.ts` is evaluated by **Node.js 22.6+** (or Bun); building the Windows installer needs **NSIS 3 (`makensis`)**. The `mygo` CLI is pinned as a `tool` dependency in `go.mod` (`v1.0.0-beta.19`); no global MyGo installation is needed.

```bash
make icons          # generate app icons, art/app.ico, art/app-dev.ico, art/tray*.png and .syso
make build-winapp   # cross-compile CLI receiver → bundle as MyGo platform resource → go tool mygo build
# Output directory: build/mygo/windows-amd64/
#   LanCast.exe                        main executable (icon from art/app.ico, includes PerMonitorV2 manifest)
#   lancast-setup-1.0.0-amd64.exe      NSIS installer (per-user, no admin required)
#   cli/receiver.exe                   CLI receiver bundled as an app resource
#   lancast-1.0.0-windows-amd64.tar.gz auto-update archive (generated when MYGO_UPDATER_PRIVATE_KEY is set)
#   update-windows-amd64.json          signed update manifest (same condition)
#   install.ps1                        one-click install script

make build-winapp-debug  # dev build (with MyGo automation inspector, icons art/app-dev.ico / tray-dev.png)
```

If you do not want a global `brew install makensis` (or `osslsigncode`), download the Homebrew bottles and extract them into the workspace-local `work/tools/` directory (`scripts/build-winapp.sh` detects them automatically and exports `NSISDIR`/`PATH`):
```bash
brew fetch makensis osslsigncode   # download only to brew cache, no global install
# extract the bottle tar.gz into work/tools/makensis and work/tools/osslsigncode (see paths in scripts/build-winapp.sh)
```
If `makensis` is unavailable, the script degrades to `-skip-installer` and prints a notice; `mygo dev` **does not forward arguments to the app**, so to test CLI branches such as `--self-test-ui`, run the built `LanCast.exe` (or `receiver.exe`).

### 3. Installation, Update Sync and Uninstall
- **Install location**: `%LOCALAPPDATA%\Programs\LanCast\` (aligned with `windows.installDirName = "LanCast"`; also compatible with `scripts/deploy-win.sh` deploying the pure CLI `receiver.exe` to the same path). The installer creates a Start Menu shortcut and a "Settings → Apps" uninstall entry; the desktop shortcut is checked by default (silent install `/S` does not create a desktop shortcut).
- **How the CLI is installed and updated together with the App**:
  - The MyGo app resource contains `cli\receiver.exe`; the `customInstall` macro in `installer/installer.nsh` copies it to `$INSTDIR\receiver.exe` during install (the NSIS script lives in the version-controlled `installer/` directory, not the ignored `build/`).
  - Auto-update only replaces app files and does not re-run NSIS macros; therefore the app also runs `syncBundledCLI()` on every launch, syncing `cli\receiver.exe` from resources over `$INSTDIR\receiver.exe` (skips writing when content matches), so the CLI next to it never goes stale after updates.
  - The installer script path is pointed to `installer/installer.nsh` by `windows.installerInclude`; if the path does not exist, `mygo build` fails immediately.
- **Uninstall**: run `$INSTDIR\Uninstall.exe` (or "Settings → Apps → Uninstall"). `customUnInstall` deletes `receiver.exe`, `%APPDATA%\LanCast` (preferences, pairing identity, logs) and `%LOCALAPPDATA%\LanCast`; the MyGo uninstaller removes the install directory, Start Menu shortcut, registry uninstall entry and open-at-login Run entry (verified after `/S` silent uninstall that none of the above remain).

### 4. Code Signing and Auto-Update
- **Code signing**: put the Authenticode certificate at `certs/code-signing.pfx` (`certs/` is gitignored; the path can be overridden by the `LANCAST_WINDOWS_CERT` environment variable), and set the password environment variable:
  ```bash
  export MYGO_WINDOWS_CERTIFICATE_PASSWORD='your-pfx-password'
  make build-winapp
  ```
  MyGo automatically signs `LanCast.exe`, the unsigned `cli\receiver.exe` in resources, the installer and the uninstaller together. On macOS signing uses `osslsigncode`, on Windows it uses `signtool`; without a pfx file the build is unsigned (SmartScreen may warn on first run). `certs/` is not under `resources/`, so the certificate file itself is not bundled into the app or installer.
- **Auto-update**: uses the `updates` config in `mygo.config.ts` (`publicKey` and sample `url` already configured).
  - **Before release you must change `updates.url` to a real HTTPS update directory** (or to `github: "owner/repo"`), and keep the private key generated by `mygo keygen` outside the repo (e.g. `~/Library/Application Support/mygo/update-keys/mygo-update.key`).
  - Pass the private key via environment variable during build to generate the signed update archive and manifest: `export MYGO_UPDATER_PRIVATE_KEY="$(cat /path/to/mygo-update.key)"`.
  - The app embeds the MyGo `updater` plugin: it checks periodically in the background, and the "Check for Updates" button at the bottom of the main window checks manually; the update window is drawn with the native UI.

---

## Windows CLI-Only Receiver Deployment and One-Command Verification (`scripts/`)

The pure CLI `receiver.exe` has **zero third-party Go dependencies and is statically linked**; the Windows side needs no Go, Python or runtime libraries. The scripts deploy it from Mac over SSH (for development acceptance and headless environments).

### One-command deploy to `win-ai` and start listening on the physical desktop (Session 1)
```bash
PIN=246810 ./scripts/deploy-win.sh
# Optional environment variables:
#   WIN_HOST=win-ai      (SSH alias, default win-ai)
#   PIN=246810           (fixed 6-digit test pairing code; if unset the receiver generates a random code shown in dialog/log, or uses a paired trusted peer)
#   CODEC=auto|h264|hevc DECODER=auto|mf|ffmpeg
#   AUTO_ACCEPT=1        (testing only: accept without PIN)
```
Script safety constraints:
- Asserts `LanInputService` is `Running` before running; when stopping processes it **only matches the exact path** `%LOCALAPPDATA%\Programs\LanCast\receiver.exe`.
- After deployment it registers the scheduled task `LanCast-Receiver` with `New-ScheduledTaskPrincipal -LogonType Interactive` to launch into Session 1 (actually displayed on the physical monitor); logs and `stats.json` live in `%LOCALAPPDATA%\Programs\LanCast\data\`.
- Cleanup only removes the `Block` inbound rule created by the Windows security prompt for our exact `receiver.exe` path, and ensures these three inbound rules exist (`Private` profile + `LocalSubnet`):
  - `LanCast-TCP-47800`, `LanCast-UDP-47801`, `LanCast-UDP-47802`.

### Stop the receiver and clean up the scheduled task
```bash
./scripts/stop-win.sh
```
Stops only our `receiver.exe` by exact path, unregisters the `LanCast-Receiver` scheduled task, and asserts `LanInputService` is still `Running`. **The three `LanCast-*` firewall rules are kept** so you can later double-click or cast from the App on the LAN; to remove them:
```powershell
Remove-NetFirewallRule -DisplayName 'LanCast-*'
```

### Windows receiver command-line flags (manual run)
| Flag | Description |
|---|---|
| `--port 47800 --udp-port 47801 --discovery-port 47802` | TCP control, UDP media, UDP discovery ports (avoiding 42051/5353) |
| `--decoder auto\|mf\|ffmpeg` | Decoder backend preference (default `auto`: H.264 uses MF, HEVC uses FFmpeg) |
| `--codec auto\|h264\|hevc` | Codec preference (`auto` prefers H.264) |
| `--pin 246810` | Fixed 6-digit pairing PIN (for testing) |
| `--auto-accept` | Auto-accept unpaired devices (off by default) |
| `--windowed` / `--fullscreen` | Windowed / fullscreen mode (fullscreen by default) |
| `--tearing` | Disable vsync and use `Present(0, ALLOW_TEARING)` (off by default) |
| `--stats-json <path>` `--log <path>` | Stats JSON (atomically rewritten every 500ms) and log path |
| `--self-test-ui` | Network-free self-test: renders the built-in test pattern and writes a backbuffer BMP and `stats.json` |
| `--self-test-decode <annexb file>` | Offline decode throughput self-test (with `--selftest-codec h264\|hevc --decoder mf\|ffmpeg --snapshot-path ...`) |

### Reproducing the 25-second end-to-end acceptance
```bash
make e2e-win          # equivalent to SOURCE=patternWindow VARIANT=window ./scripts/verify-win-e2e.sh
```
The script automatically: asserts `LanInputService` status → cross-compiles and deploys → streams for 25s pulling `stats.json` every 2s → pulls back the backbuffer BMP and converts to PNG → pure-Python zero-dependency pixel assertions (`scripts/verify-win-e2e.py`, parsing 32-bit BMP directly with `struct`) + steady-state FPS assertion → `./scripts/stop-win.sh` cleanup.

---

## Mac App Usage and Permissions

### 1. Screen Recording permission (TCC) vs. "System Picker" selection
- **Direct local screen/window/test-pattern capture** requires Screen Recording (TCC) permission:
  - The first time you click "Start Casting" in the `.app`, macOS asks "LanCast requests to record this computer's screen"; if it does not appear or is denied, click "Grant Screen Recording" in the UI, or manually enable `LanCast.app` in **System Settings → Privacy & Security → Screen Recording**, then restart the app.
  - When running the binary directly from the Xcode debug command line, the TCC subject may be the terminal (e.g. Terminal / herdr). Launching the `.app` with `open -na build/Build/Products/Release/LanCast.app` ensures the subject is LanCast itself.
- **"Choose with System Picker"** calls the native `SCContentSharingPicker`: it uses per-session system content selection authorization, **usually without permanently enabling Screen Recording in System Settings**, letting the user pick which screen/window/app each time. Either approach works.
- **Local Network permission**: macOS 15+ requests Local Network permission for UDP broadcast discovery and connecting to LAN IPs; please allow it (`NSLocalNetworkUsageDescription` is set in Info.plist).

### 2. Mac → Windows usage
1. Run `./scripts/deploy-win.sh` from the Mac against the Windows PC (or use a `receiver.exe` deployed by other means listening on `47800`).
2. Open LanCast.app → choose "Cast Screen".
3. Click `win-ai` in the device list (auto-discovered via UDP broadcast), or type `192.168.2.106` in the IP field and click "Connect".
4. If the receiver asks for pairing on first connection: the receiver shows a 6-digit PIN on the Windows screen log / `data` directory or in a prompt; enter the 6-digit pairing code in the pairing dialog on the Mac (for testing both ends can also use the same fixed PIN, e.g. `246810`). Fingerprints are remembered by both ends after pairing succeeds.
5. Choose quality (Clear 100M / Balanced 60M / Saver 35M) and codec (Auto / HEVC / H.264; for Windows, Auto or H.264 is recommended; HEVC on Windows without the Microsoft HEVC extension can only go through the slower FFmpeg pipeline).
6. Click "Start Casting". The bottom shows live `FPS · Mbps · encode ms · RTT ms · pipeline latency P50 ms`.

### 3. Mac → Mac usage
1. Open the same `LanCast.app` on the receiving Mac → switch to "Receive Cast".
2. It shows the local LAN IP (click to copy); enable "Allow Paired Devices to Connect Automatically" to let paired devices skip the PIN.
3. On the sending Mac, choose this Mac under "Cast Screen" (or type its IP), enter the 6-digit pairing code shown in the receiver window, and click "Accept & Cast".
4. The receiver shows the picture fullscreen (or windowed) with a pure black background on the selected display; after 3 seconds without mouse movement, the cursor and HUD hide automatically.

### 4. Automation self-test flags (command line)
`.app/Contents/MacOS/LanCast` supports these flags (suitable for scripted acceptance):
- `--loopback --duration 10 --snapshot-at 7 --simulate-loss 0.003 --codec hevc --pin 246810 --stats-out a.json --snapshot-out a.png`: full Mac→Mac handshake/PIN/UDP/FEC/crypto/hardware-decode loopback self-test.
- `--e2e-send <host> --source display|patternWindow|synthetic --codec h264 --duration 25 --snapshot-at 18 --stats-out out.json`: sender only, to the specified receiver.
- `--preview-state sender|sending|receiver|pairing|settings --tone dark|light --style tinted|clear --window-only shot.png`: screenshot a fake-data UI state and exit.
- `--hide-hud`: hide the HUD during receive tests so it does not affect pixel assertions.

---

## Keyboard Shortcuts

| Shortcut | Context | Behavior |
|---|---|---|
| `Esc` | Mac receiver fullscreen window | Exit fullscreen back to windowed (or reveal the HUD), **without disconnecting** |
| `Ctrl + Option + Esc` | Mac receiver window | Disconnect this cast and return to the "Receive Cast" listening page |
| `Cmd + Q` | Mac App | Quit the app (gracefully stops sending/receiving sessions) |
| `Mouse move` | Fullscreen receiving | Hide cursor and floating HUD after 3 seconds of inactivity |

---

## UI and Real Device Screenshots

The main window is SwiftUI Liquid Glass (macOS 26+ `.glassEffect(.regular)` on the container itself; macOS 15~25 falls back to `NSVisualEffectView`), strictly following 4 font sizes (25 Bold / 21 Bold / 13.5 Semibold / 11.5 Medium), a single warm amber accent, no Bento cards, and a locked `NSAppearance` (the dark tinted panel does not wash out when the system switches to light mode).

- Dark Tinted: `docs/screenshots/ui/sending_dark_tinted.png`, `sender_dark_tinted.png`, `receiver_dark_tinted.png`, `pairing_dark_tinted.png`, `settings_dark_tinted.png`
- Light Tinted: `docs/screenshots/ui/sender_light_tinted.png`, `receiver_light_tinted.png`, `pairing_light_tinted.png`, `settings_light_tinted.png`
- Dark Clear variants and "dark tinted stays dark under a light system appearance" check: `docs/screenshots/ui/sender_dark_under_light_system.png` (the test script does not change the user's global system appearance)
- Windows 4K backbuffer capture: `docs/screenshots/win_e2e_4k_pattern.png` (3840×2160, test pattern + Chinese text + color bars/blocks/grayscale, 251px pure black symmetric letterbox on both sides)
- Windows MyGo App captures: `docs/screenshots/winapp_gui_waiting_zh.png` (Chinese UI, device name/IP/PIN, amber theme, all settings visible), `docs/screenshots/winapp_gui_stream_4k.png` (App kernel receiving 3840×2160 backbuffer), `docs/screenshots/winapp_gui_desktop_stream.png` (fullscreen topmost cast window popped by the GUI covering the desktop, hidden automatically when the session ends), `docs/screenshots/winapp_exe_icon.png` (installed `LanCast.exe`, `Uninstall.exe` and installer extracted icons match)
- Mac→Mac loopback decode captures: `docs/screenshots/loopback_clean.png`, `docs/screenshots/loopback_loss03.png`

![Windows 4K backbuffer acceptance screenshot](docs/screenshots/win_e2e_4k_pattern.png)
![Mac dark tinted casting UI](docs/screenshots/ui/sending_dark_tinted.png)
![Mac light tinted pairing UI](docs/screenshots/ui/pairing_light_tinted.png)

---

## Measuring Glass-to-Glass Latency with a 240fps Phone Slow-Motion Camera (G2G)

The software pipeline P50 only measures "capture PTS → decode on screen" and excludes display pixel response and camera shutter. To measure real **Glass-to-Glass** latency:
1. Open a **large millisecond-refresh timer on the Mac screen** (e.g. a stopwatch web page, or the `TestPatternWindow` clock; when casting to Windows with `--source display`, the whole desktop is captured).
2. Start casting on the Mac and place the win-ai monitor and the Mac screen **side by side in the same field of view** (both showing the same millisecond timer).
3. Fix the phone (iPhone slow motion 240fps) on a stand aimed at both screens and record for 10~20 seconds.
4. Frame-by-frame playback (240fps is about 4.17 ms per frame): read the difference between the two timers at the same moment, or compare the frame index of a digit transition: `latency ms ≈ (Windows transition frame − Mac transition frame) × 4.167 ms`. Take the P50 over several runs as the measured G2G latency.

---

## Troubleshooting

1. **Device list is empty / devices not discovered**:
   - Check that both ends are on the same LAN/VLAN (UDP broadcast `47802` does not cross subnets), that macOS allows Local Network permission, and that Windows Firewall allows the `LanCast-*` rules.
   - If broadcast does not work, type the receiver IP in the IP field on "Cast Screen" and click "Connect" (TCP 47800, no UDP broadcast needed).
2. **"no-common-codec" right after connecting**:
   - The sender chose HEVC, but the receiver was started with `--decoder mf` (win-ai has no Microsoft HEVC extension, so MF has no HEVC CLSID). Switch back to Auto or H.264.
3. **Windows picture looks gray, greenish or color-shifted**:
   - Confirm you are on the latest build (fixed P3 color shift from missing `SCK colorSpaceName` and the `CODECAPI_AVLowLatencyMode` VT_BOOL bug). If a custom capture source shifts colors, check whether it wrote YUV with BT.601 coefficients while decoding assumes BT.709.
   - Color range check: input NV12 should be TV (limited, Y 16~235 / UV 16~240), the D3D11 backbuffer is `B8G8R8A8_UNORM` (not sRGB), the shader converts limited→full, letterbox `ClearColor=(0,0,0,1)`.
4. **Windows side does not respond at all (connection timeout)**:
   - Use `Get-ScheduledTask -TaskName LanCast-Receiver` to confirm the task is running; `Get-Process` to confirm the process has `SessionId == 1` and `Path` is `%LOCALAPPDATA%\Programs\LanCast\receiver.exe`.
   - On first connection, if the Windows security alert is left unanswered, the system automatically creates a `Block` rule with the same name overriding `Allow`; re-running `./scripts/deploy-win.sh` removes only the Block rule tied to our exact `receiver.exe` path.
   - Check `%LOCALAPPDATA%\Programs\LanCast\data\receiver.log` and `lastError` in `stats.json`.
5. **Frame rate drops to 30 fps**: ScreenCaptureKit does not emit new frames on a static desktop without screen changes (system power saving); drag a window or play dynamic content and it returns to ~58 fps. Use a Release build for casting to Windows (Debug `-Onone` makes Swift packetization/FEC much slower).

---

## Known Limits and One-Time Manual Steps

### Known limits
- The first release is **video only (no audio return)**, fixed max **60 fps**, no keyboard/mouse return (Windows-side input is handled by local LanInput or other tools, no interference).
- Mac receiver rendering defaults to `AVSampleBufferDisplayLayer` (hardware decode direct output, pure black bars); the Metal Mitchell renderer is a later enhancement (marked "Later" in Settings).
- Windows HEVC decoding depends on the FFmpeg pipeline backend (latency ~120 ms, throughput ~37 fps), only as a compatibility option when the Microsoft HEVC extension is not installed; for daily Mac→Win use the default `auto` (H.264 High + MF MFT).
- Pairing PIN verification keeps the designed `HMAC(PINKey, transcript)` protocol (the PIN digits are an in-the-loop human confirmation rather than a brute-force entropy source; the 6-digit PIN is only a connection confirmation code, 30 wrong attempts lock for 60 seconds); intended for non-adversarial LAN use, public deployment needs an additional auth layer.
- `captureToPresentP50Ms/P95Ms` in `stats.json` are estimated from network clock sync, affected by Wi-Fi RTT and crystal drift between the two ends, with a few milliseconds of jitter.

### One-time manual steps for the user
1. **Mac Screen Recording permission (TCC)**: when using `LanCast.app` to capture the screen in a non-terminal environment for the first time, click "Allow" in the system prompt (or enable `LanCast` in System Settings → Privacy & Security → Screen Recording); "Choose with System Picker" works with per-session authorization. Allow Local Network on first LAN connection.
2. **First-run Windows firewall prompt**: if Windows shows a "Windows Security Alert" asking about network access for `receiver.exe` or `LanCast.exe`, check "Private networks" and click "Allow access" (`deploy-win.sh` pre-creates `Private + LocalSubnet` inbound rules, so normally this does not appear again).
3. **Install the MyGo Windows App (optional)**: you can also run `make build-winapp` on the Mac to produce `build/mygo/windows-amd64/lancast-setup-*.exe`, copy it to Windows, double-click to install and launch LanCast from the Start Menu (no arguments = GUI, starts listening automatically and shows the local PIN). Before the first official release you still need to change `updates.url` in `mygo.config.ts` to a real HTTPS update source (or configure the `github` repo), and provide `certs/code-signing.pfx` with `MYGO_WINDOWS_CERTIFICATE_PASSWORD` for signing (it still works without them, only SmartScreen warns on first run).
4. **Optional: MF hardware HEVC decoding on win-ai in the future** requires installing the official "HEVC Video Extensions" from the Microsoft Store (one-time manual install; after that enable `--decoder mf` and `--codec hevc`).

### License

MIT License (see [LICENSE](./LICENSE)). No GPL code is used; the D3D11 shaders, RS-FEC and protocol implementation are all written independently.
