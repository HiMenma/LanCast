//go:build windows

package win

import (
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"syscall"
	"time"
)

// RunCLI runs the receiver command line: flag parsing, the self-tests and
// RunServer. Both cmd/receiver (the standalone receiver.exe) and the GUI app
// (when started with arguments) use it, so every e2e flag keeps working.
func RunCLI(args []string) int {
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
	_ = SetPerMonitorV2DPI()

	exe, _ := os.Executable()
	dataDir := filepath.Join(filepath.Dir(exe), "data")

	fs := flag.NewFlagSet("receiver", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	var (
		selfTestUI     = fs.Bool("self-test-ui", false, "render built-in test pattern and snapshot without network")
		selfTestDecode = fs.String("self-test-decode", "", "decode benchmark: path to Annex B stream file")
		selftestCodec  = fs.String("selftest-codec", "h264", "codec of --self-test-decode stream: h264|hevc")
		fullscreen     = fs.Bool("fullscreen", true, "fullscreen on the target monitor")
		windowed       = fs.Bool("windowed", false, "windowed mode")
		srcW           = fs.Int("src-w", 3420, "synthetic source width for self-test")
		srcH           = fs.Int("src-h", 2214, "synthetic source height for self-test")
		snapshotPath   = fs.String("snapshot-path", "", "backbuffer snapshot BMP path")
		statsPath      = fs.String("stats-json", filepath.Join(dataDir, "stats.json"), "stats json path")
		logPath        = fs.String("log", filepath.Join(dataDir, "receiver.log"), "log file path")
		tearing        = fs.Bool("tearing", false, "Present(0, ALLOW_TEARING)")
		listen         = fs.Bool("listen", true, "listen for incoming streams")
		tcpPort        = fs.Int("port", 47800, "TCP control port")
		udpPort        = fs.Int("udp-port", 47801, "UDP media port")
		discoveryPort  = fs.Int("discovery-port", 47802, "UDP discovery port")
		decoder        = fs.String("decoder", "auto", "decoder backend: auto|mf|ffmpeg")
		ffmpegPath     = fs.String("ffmpeg", "ffmpeg", "ffmpeg executable path")
		codecPref      = fs.String("codec", "auto", "codec preference: auto|h264|hevc")
		pin            = fs.String("pin", "", "fixed 6-digit pairing PIN (test mode)")
		autoAccept     = fs.Bool("auto-accept", false, "auto accept unpaired senders (test mode)")
		requirePair    = fs.Bool("require-pair", true, "require PIN pairing for unknown devices")
		snapshotAfter  = fs.Duration("snapshot-after", 0, "auto snapshot after this duration once streaming")
		exitAfter      = fs.Duration("exit-after", 0, "automatically exit after this duration (testing)")
		rendererMode   = fs.String("renderer", "layer", "unused on windows")
		hideHud        = fs.Bool("hide-hud", false, "unused on windows")
	)
	if err := fs.Parse(args); err != nil {
		if err == flag.ErrHelp {
			return 0
		}
		return 2
	}
	_ = rendererMode
	_ = hideHud
	_ = listen

	if *selfTestDecode != "" {
		return RunSelfTestDecode(DecodeSelfTestOptions{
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
	}

	if *selfTestUI {
		if *snapshotPath == "" {
			*snapshotPath = filepath.Join(dataDir, fmt.Sprintf("snap_%d.bmp", time.Now().UnixMilli()))
		}
		return RunSelfTestUI(SelfTestOptions{
			Fullscreen:   *fullscreen && !*windowed,
			SrcW:         *srcW,
			SrcH:         *srcH,
			SnapshotPath: *snapshotPath,
			StatsPath:    *statsPath,
			LogPath:      *logPath,
			Tearing:      *tearing,
		})
	}

	opts := ServerOptions{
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
	return RunServer(opts)
}
