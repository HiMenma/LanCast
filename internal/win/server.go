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
}
