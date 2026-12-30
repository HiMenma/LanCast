// Package decoderapi defines the decoder interface shared between the
// cross-platform receiver pipeline (testable with mocks on macOS) and the
// Windows platform implementations (MF MFT and FFmpeg pipe backends).
package decoderapi

import "time"

// DecodedFrame is one decoded picture ready for rendering.
type DecodedFrame struct {
	// TexNV12 is an ID3D11Texture2D* (NV12) on Windows. It is valid until
	// Release is called.
	TexNV12 uintptr
	// SRVY / SRVUV are D3D11 shader resource views (plane 0 R8, plane 1 R8G8)
	// for the decoded texture when IsGPU is true.
	SRVY, SRVUV uintptr
	// Width/Height are the visible (cropped) display dimensions.
	Width, Height int
	// TexW/TexH are the full texture dimensions (may be larger due to
	// decoder padding; sampling must clamp to Width/Height).
	TexW, TexH int
	FrameID    uint32
	PtsUs      uint64
	IsGPU      bool
	DecodeMs   float64
	// Release returns the frame's texture/buffer to the decoder pool.
	CompleteAt time.Time
	DecodedAt  time.Time
	Release    func()
}

// Decoder decodes Annex B access units. Decode is synchronous and returns
// 0..n frames produced by this input.
type Decoder interface {
	Decode(annexB []byte, isIDR bool, frameID uint32, ptsUs uint64) ([]*DecodedFrame, error)
	// FlushAndReset discards decoder state after a broken reference chain or
	// codec change; the next frame must be an IDR.
	FlushAndReset() error
	Close() error
}
