//go:build windows

package win

import "time"

// ServerOptions configures the Windows receiver server.
type ServerOptions struct {
	TCPPort       int
	UDPPort       int
	DiscoveryPort int
	Fullscreen    bool
	DecoderPref   string
	FFmpegPath    string
	CodecPref     string
	Pin           string
	AutoAccept    bool
	RequirePair   bool
	SnapshotAfter time.Duration
	StatsPath     string
	LogPath       string
	Tearing       bool
}

// RunServer is implemented in server_impl.go (placeholder until wired).
func RunServer(opts ServerOptions) int {
	_ = opts
	return 1
}
