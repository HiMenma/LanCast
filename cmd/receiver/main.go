//go:build windows

// Command receiver is the LanCast Windows receiver (pure Go standard library).
package main

import (
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"syscall"
	"time"

	"lancast/internal/win"
)

func main() {
	// Debug aid: when LANCAST_STDERR is set, route Go runtime/panic output
	// (which normally vanishes in a windowsgui binary) into that file.
	if p := os.Getenv("LANCAST_STDERR"); p != "" {
		if f, err := os.OpenFile(p, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644); err == nil {
			setStdHandle := syscall.NewLazyDLL("kernel32.dll").NewProc("SetStdHandle")
			setStdHandle.Call(0xFFFFFFF4, f.Fd()) // STD_ERROR_HANDLE = -12
			setStdHandle.Call(0xFFFFFFF5, f.Fd()) // STD_OUTPUT_HANDLE = -11
		}
	}
	runtime.LockOSThread()
	// PerMonitorV2 must be active before any window/GDI call.
	pmv2 := win.SetPerMonitorV2DPI()

	exe, _ := os.Executable()
	dataDir := filepath.Join(filepath.Dir(exe), "data")

	var (
		selfTestUI     = flag.Bool("self-test-ui", false, "render built-in test pattern and snapshot without network")
		selfTestDecode = flag.String("self-test-decode", "", "decode benchmark: path to Annex B stream file")
		selftestCodec  = flag.String("selftest-codec", "h264", "codec of --self-test-decode stream: h264|hevc")
		fullscreen     = flag.Bool("fullscreen", true, "fullscreen on the target monitor")
		windowed       = flag.Bool("windowed", false, "windowed mode")
		srcW           = flag.Int("src-w", 3420, "synthetic source width for self-test")
		srcH           = flag.Int("src-h", 2214, "synthetic source height for self-test")
		snapshotPath   = flag.String("snapshot-path", "", "backbuffer snapshot BMP path")
		statsPath      = flag.String("stats-json", filepath.Join(dataDir, "stats.json"), "stats json path")
		logPath        = flag.String("log", filepath.Join(dataDir, "receiver.log"), "log file path")
		tearing        = flag.Bool("tearing", false, "Present(0, ALLOW_TEARING)")
		listen         = flag.Bool("listen", true, "listen for incoming streams")
		tcpPort        = flag.Int("port", 47800, "TCP control port")
		udpPort        = flag.Int("udp-port", 47801, "UDP media port")
		discoveryPort  = flag.Int("discovery-port", 47802, "UDP discovery port")
		decoder        = flag.String("decoder", "auto", "decoder backend: auto|mf|ffmpeg")
		ffmpegPath     = flag.String("ffmpeg", "ffmpeg", "ffmpeg executable path")
		codecPref      = flag.String("codec", "auto", "codec preference: auto|h264|hevc")
		pin            = flag.String("pin", "", "fixed 6-digit pairing PIN (test mode)")
		autoAccept     = flag.Bool("auto-accept", false, "auto accept unpaired senders (test mode)")
		requirePair    = flag.Bool("require-pair", true, "require PIN pairing for unknown devices")
		snapshotAfter  = flag.Duration("snapshot-after", 0, "auto snapshot after this duration once streaming")
		exitAfter      = flag.Duration("exit-after", 0, "automatically exit after this duration (testing)")
		rendererMode   = flag.String("renderer", "layer", "unused on windows")
		hideHud        = flag.Bool("hide-hud", false, "unused on windows")
	)
	flag.Parse()
	_ = rendererMode
	_ = hideHud
	_ = listen

	if *selfTestDecode != "" {
		code := win.RunSelfTestDecode(win.DecodeSelfTestOptions{
			File:         *selfTestDecode,
			Codec:        *selftestCodec,
			Decoder:      *decoder,
			FFmpegPath:   *ffmpegPath,
			SrcW:         *srcW,
			SrcH:         *srcH,
			SnapshotPath: *snapshotPath,
			StatsPath:    *statsPath,
			LogPath:      *logPath,
		})
		os.Exit(code)
	}

	if *selfTestUI {
		if *snapshotPath == "" {
			*snapshotPath = filepath.Join(dataDir, fmt.Sprintf("snap_%d.bmp", time.Now().UnixMilli()))
		}
		code := win.RunSelfTestUI(win.SelfTestOptions{
			Fullscreen:   *fullscreen && !*windowed,
			SrcW:         *srcW,
			SrcH:         *srcH,
			SnapshotPath: *snapshotPath,
			StatsPath:    *statsPath,
			LogPath:      *logPath,
			Tearing:      *tearing,
		})
		os.Exit(code)
	}

	_ = pmv2
	opts := win.ServerOptions{
		TCPPort:       *tcpPort,
		UDPPort:       *udpPort,
		DiscoveryPort: *discoveryPort,
		Fullscreen:    *fullscreen && !*windowed,
		DecoderPref:   *decoder,
		FFmpegPath:    *ffmpegPath,
		CodecPref:     *codecPref,
		Pin:           *pin,
		AutoAccept:    *autoAccept,
		RequirePair:   *requirePair,
		SnapshotAfter: *snapshotAfter,
		StatsPath:     *statsPath,
		LogPath:       *logPath,
		Tearing:       *tearing,
		ExitAfter:     *exitAfter,
	}
	os.Exit(win.RunServer(opts))
}
