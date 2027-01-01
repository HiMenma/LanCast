// Package protocol defines LanCast's wire format shared by the Swift sender /
// receiver and the Go receiver: the fixed 40-byte UDP header, fixed 1336-byte
// encrypted shard block layout, TCP control frames and handshake JSON types.
// All multi-byte integers are big-endian (network byte order).
package protocol

import (
	"encoding/binary"
	"errors"
	"fmt"
)

const (
	Magic       = "LCST"
	Version     = 1
	HeaderSize  = 40
	ShardPayload = 1332 // max Annex B bytes per data shard
	ShardSize   = 1336   // fixed RS shard / encrypted block size
	GCMTagSize  = 16
	PacketSize  = HeaderSize + ShardSize + GCMTagSize // 1392

	DefaultControlPort = 47800
	DefaultMediaPort   = 47801
	DefaultDiscoveryPort = 47802

	DefaultFECGroupSize = 12 // K
	DefaultFECParityP   = 2  // M for P frames
	DefaultFECParityIDR = 3  // M for IDR frames

	// Receiver frame-reassembly deadlines, measured from a frame's first packet
	// arrival to its last data shard. The sender spreads a frame's burst over at
	// most DefaultPacingSpreadPMs (P) / DefaultPacingSpreadIDRMs (IDR), so the
	// deadline must leave enough headroom above that spread for Wi-Fi jitter and
	// one NACK round trip; otherwise every jitter spike becomes a dropped frame
	// and a NEED_IDR cascade.
	DefaultFrameDeadlineMs    = 12
	MaxFrameDeadlineMs        = 20
	DefaultIDRFrameDeadlineMs = 30
	DefaultIDRThrottleMs      = 200

	// Sender per-frame burst spread caps (see stream/pacer.go and
	// SenderCore.pacingIntervalNs). A frame is sent at the token-bucket rate
	// max(bitrate*1.3, 5 Mbps) unless that would spread it past the cap; the
	// caps stay below the 16.7 ms frame interval so pacing never builds a
	// sender-side frame backlog.
	DefaultPacingSpreadPMs   = 6
	DefaultPacingSpreadIDRMs = 12

	RetxRingSize           = 4096
	ReplayWindowSize       = 4096
	MaxFramesInFlight      = 16
	MaxDataShards          = 65535
)

// UDP packet types.
const (
	PktVideoData byte = 1
	PktFECParity byte = 2
	PktNACK      byte = 3
	PktIDRReq    byte = 4
	PktPing      byte = 5
	PktPong      byte = 6
)

// Header flag bits (u16). bit3 "retransmitted" is intentionally NOT defined:
// retransmissions resend the cached ciphertext verbatim, so flags can never be
// changed after encryption (the AAD must stay byte-identical). The receiver
// detects duplicates by packetSeq in its replay window.
const (
	FlagIsIDR      uint16 = 1 << 0
	FlagEndOfFrame uint16 = 1 << 1
)

// Header is the fixed 40-byte UDP header, also used verbatim as AES-GCM AAD.
type Header struct {
	Version         uint8  // offset 4
	PktType         uint8  // offset 5
	Flags           uint16 // offset 6..7
	Epoch           uint32 // offset 8..11
	PacketSeq       uint64 // offset 12..19
	FrameID         uint32 // offset 20..23 (requestID for PktIDRReq)
	PayloadLen      uint16 // offset 24..25 (always ShardSize=1336 for encrypted packets)
	FECGroup        uint8  // offset 26
	ShardIndex      uint8  // offset 27
	FECK            uint8  // offset 28
	FECM            uint8  // offset 29 (actual parity shards for this group)
	TotalDataShards uint16 // offset 30..31
	PTSUs           uint64 // offset 32..39
}

// Encode writes the header into a 40-byte array.
func (h Header) Encode() [HeaderSize]byte {
	var b [HeaderSize]byte
	copy(b[0:4], Magic)
	b[4] = h.Version
	b[5] = h.PktType
	binary.BigEndian.PutUint16(b[6:8], h.Flags)
	binary.BigEndian.PutUint32(b[8:12], h.Epoch)
	binary.BigEndian.PutUint64(b[12:20], h.PacketSeq)
	binary.BigEndian.PutUint32(b[20:24], h.FrameID)
	binary.BigEndian.PutUint16(b[24:26], h.PayloadLen)
	b[26] = h.FECGroup
	b[27] = h.ShardIndex
	b[28] = h.FECK
	b[29] = h.FECM
	binary.BigEndian.PutUint16(b[30:32], h.TotalDataShards)
	binary.BigEndian.PutUint64(b[32:40], h.PTSUs)
	return b
}

// DecodeHeader parses and validates a 40-byte header.
func DecodeHeader(b []byte) (Header, error) {
	var h Header
	if len(b) < HeaderSize {
		return h, errors.New("protocol: short header")
	}
	if string(b[0:4]) != Magic {
		return h, errors.New("protocol: bad magic")
	}
	h.Version = b[4]
	if h.Version != Version {
		return h, fmt.Errorf("protocol: unsupported version %d", h.Version)
	}
	h.PktType = b[5]
	h.Flags = binary.BigEndian.Uint16(b[6:8])
	h.Epoch = binary.BigEndian.Uint32(b[8:12])
	h.PacketSeq = binary.BigEndian.Uint64(b[12:20])
	h.FrameID = binary.BigEndian.Uint32(b[20:24])
	h.PayloadLen = binary.BigEndian.Uint16(b[24:26])
	h.FECGroup = b[26]
	h.ShardIndex = b[27]
	h.FECK = b[28]
	h.FECM = b[29]
	h.TotalDataShards = binary.BigEndian.Uint16(b[30:32])
	h.PTSUs = binary.BigEndian.Uint64(b[32:40])
	return h, nil
}

// IsIDR reports whether the isKeyFrame flag is set.
func (h Header) IsIDR() bool { return h.Flags&FlagIsIDR != 0 }

// EndOfFrame reports whether the endOfFrame flag is set.
func (h Header) EndOfFrame() bool { return h.Flags&FlagEndOfFrame != 0 }

// GroupDataShards returns k_g = min(K, S - g*K) for group g.
func (h Header) GroupDataShards() int {
	k := int(h.FECK)
	s := int(h.TotalDataShards)
	start := int(h.FECGroup) * k
	if start >= s {
		return 0
	}
	rem := s - start
	if rem < k {
		return rem
	}
	return k
}

// GlobalDataPos returns the frame-global data shard index for a data packet:
// pos = fecGroup*fecK + shardIndex.
func (h Header) GlobalDataPos() int {
	return int(h.FECGroup)*int(h.FECK) + int(h.ShardIndex)
}

// NumGroups returns ceil(S/K).
func (h Header) NumGroups() int {
	k := int(h.FECK)
	if k <= 0 {
		return 0
	}
	return (int(h.TotalDataShards) + k - 1) / k
}

// PutBlock lays out a control/video payload inside the fixed 1336-byte block:
// [0:2] validLen BE, [2:2+validLen] data, rest zero padding.
func PutBlock(data []byte) ([ShardSize]byte, error) {
	var blk [ShardSize]byte
	if len(data) > ShardPayload {
		return blk, fmt.Errorf("protocol: payload %d exceeds %d", len(data), ShardPayload)
	}
	binary.BigEndian.PutUint16(blk[0:2], uint16(len(data)))
	copy(blk[2:], data)
	return blk, nil
}

// MustPutBlock is PutBlock for callers that already know the size fits.
func MustPutBlock(data []byte) [ShardSize]byte {
	blk, err := PutBlock(data)
	if err != nil {
		panic(err)
	}
	return blk
}

// BlockData extracts the valid payload from a decrypted 1336-byte block.
func BlockData(blk []byte) ([]byte, error) {
	if len(blk) < ShardSize {
		return nil, errors.New("protocol: short block")
	}
	n := int(binary.BigEndian.Uint16(blk[0:2]))
	if n > ShardPayload {
		return nil, fmt.Errorf("protocol: invalid validLen %d", n)
	}
	return blk[2 : 2+n], nil
}

// EncodeNACK encodes a list of missing packet sequence numbers.
func EncodeNACK(seqs []uint64) []byte {
	out := make([]byte, 8*len(seqs))
	for i, s := range seqs {
		binary.BigEndian.PutUint64(out[i*8:], s)
	}
	return out
}

// DecodeNACK parses a NACK payload.
func DecodeNACK(b []byte) []uint64 {
	n := len(b) / 8
	out := make([]uint64, n)
	for i := 0; i < n; i++ {
		out[i] = binary.BigEndian.Uint64(b[i*8:])
	}
	return out
}

// EncodeU64 encodes a single big-endian uint64 control payload (IDR_REQ, PING).
func EncodeU64(v uint64) []byte {
	b := make([]byte, 8)
	binary.BigEndian.PutUint64(b, v)
	return b
}

// DecodeU64 decodes a single big-endian uint64 control payload.
func DecodeU64(b []byte) (uint64, error) {
	if len(b) < 8 {
		return 0, errors.New("protocol: short u64 payload")
	}
	return binary.BigEndian.Uint64(b[:8]), nil
}
