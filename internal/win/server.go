//go:build windows

package win

import "time"

// ServerOptions configures the Windows receiver server.
type ServerOptions struct {
	TCPPort       int
	UDPPort       int
	DiscoveryPort int
	Fullscreen    bool
	DecoderPref   string // auto|mf|ffmpeg
	FFmpegPath    string
	CodecPref     string // auto|h264|hevc
	Pin           string
	AutoAccept    bool
	RequirePair   bool
	SnapshotAfter time.Duration
	StatsPath     string
	LogPath       string
	Tearing       bool
	ExitAfter     time.Duration

	// DataDir overrides where identity.json, peers.json and default stats/log
	// files live. Empty keeps the CLI default: the directory of StatsPath, or
	// <exe dir>/data.
	DataDir string
	// LazyWindow defers creating the video display window until a sender starts
	// streaming (GUI shell mode). The display window is hidden between sessions
	// and closing it ends the current session instead of quitting the kernel.
	LazyWindow bool
}

// KernelStatus is a snapshot of the receiver kernel state for the GUI shell.
type KernelStatus struct {
	Running       bool
	State         string // starting|waiting|pairing|streaming|stopped|error
	DeviceName    string
	LocalIP       string
	Fingerprint   string
	Pin           string
	TCPPort       int
	UDPPort       int
	DiscoveryPort int
	Fullscreen    bool
	PeerName      string
	PeerIP        string
	DecoderPath   string
	LastError     string
	DecodeFps     float64
	RxMbps        float64
	FramesDecoded uint64
}
