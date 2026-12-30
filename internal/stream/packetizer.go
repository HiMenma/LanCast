package stream

import (
	"errors"
	"fmt"

	"lancast/internal/fec"
	"lancast/internal/protocol"
)

// Packetized is one plaintext media packet ready to be encrypted and sent.
type Packetized struct {
	Header protocol.Header
	Block  [protocol.ShardSize]byte
}

// BuildFramePackets splits one Annex B frame into fixed 1332-byte shards,
// pads each into a 1336-byte block ([validLen u16 BE][data][zero padding]),
// computes per-group Reed-Solomon parity shards (m parity per group) and
// returns the packets in interleaved round-robin order across FEC groups so
// that a short burst loss is spread over different groups.
//
// Packet sequence numbers are assigned sequentially starting at seqStart.
// k is the base group size, mP / mIDR the parity shard count for P / IDR
// frames. Interleaving order: for round r in [0, k+m): for each group g:
//   - if r < k_g: data shard r of group g
//   - else if r-k_g < m: parity shard r-k_g of group g
func BuildFramePackets(frameID uint32, ptsUs uint64, isIDR bool, annexB []byte, epoch uint32, k, mP, mIDR int, seqStart uint64) ([]Packetized, error) {
	if k < 1 || k > 254 || mP < 0 || mIDR < 0 || k+maxInt(mP, mIDR) > fec.MaxShards {
		return nil, errors.New("stream: invalid FEC parameters")
	}
	if len(annexB) == 0 {
		return nil, errors.New("stream: empty frame")
	}
	if len(annexB) > protocol.ShardPayload*protocol.MaxDataShards {
		return nil, errors.New("stream: frame too large")
	}
	s := (len(annexB) + protocol.ShardPayload - 1) / protocol.ShardPayload
	if s < 1 {
		s = 1
	}
	if s > protocol.MaxDataShards {
		return nil, fmt.Errorf("stream: %d shards exceed limit", s)
	}
	m := mP
	if isIDR {
		m = mIDR
	}
	groups := (s + k - 1) / k
	// Data blocks per position.
	dataBlocks := make([][protocol.ShardSize]byte, s)
	for pos := 0; pos < s; pos++ {
		start := pos * protocol.ShardPayload
		end := start + protocol.ShardPayload
		if end > len(annexB) {
			end = len(annexB)
		}
		blk, err := protocol.PutBlock(annexB[start:end])
		if err != nil {
			return nil, err
		}
		dataBlocks[pos] = blk
	}
	// Parity blocks per group.
	gen, err := fec.NewGenerator(k, m)
	if err != nil {
		return nil, err
	}
	type groupInfo struct {
		g    int
		kAct int
	}
	gs := make([]groupInfo, groups)
	parity := make([][][protocol.ShardSize]byte, groups)
	for g := 0; g < groups; g++ {
		start := g * k
		kAct := s - start
		if kAct > k {
			kAct = k
		}
		gs[g] = groupInfo{g: g, kAct: kAct}
		shards := make([][]byte, kAct)
		for j := 0; j < kAct; j++ {
			shards[j] = dataBlocks[start+j][:]
		}
		par := gen.EncodeGroup(shards, protocol.ShardSize)
		parity[g] = make([][protocol.ShardSize]byte, m)
		for p := 0; p < m; p++ {
			copy(parity[g][p][:], par[p])
		}
	}
	var out []Packetized
	seq := seqStart
	baseFlags := uint16(0)
	if isIDR {
		baseFlags |= protocol.FlagIsIDR
	}
	mk := func(g, shardIndex int, pktType byte, flags uint16, blk [protocol.ShardSize]byte) Packetized {
		h := protocol.Header{
			Version:         protocol.Version,
			PktType:         pktType,
			Flags:           flags,
			Epoch:           epoch,
			PacketSeq:       seq,
			FrameID:         frameID,
			PayloadLen:      protocol.ShardSize,
			FECGroup:        uint8(g),
			ShardIndex:      uint8(shardIndex),
			FECK:            uint8(k),
			FECM:            uint8(m),
			TotalDataShards: uint16(s),
			PTSUs:           ptsUs,
		}
		seq++
		return Packetized{Header: h, Block: blk}
	}
	for r := 0; r < k+m; r++ {
		for _, gi := range gs {
			if r < gi.kAct {
				pos := gi.g*k + r
				flags := baseFlags
				if pos == s-1 {
					flags |= protocol.FlagEndOfFrame
				}
				out = append(out, mk(gi.g, r, protocol.PktVideoData, flags, dataBlocks[pos]))
			} else if p := r - gi.kAct; p < m {
				out = append(out, mk(gi.g, gi.kAct+p, protocol.PktFECParity, baseFlags, parity[gi.g][p]))
			}
		}
	}
	return out, nil
}

func maxInt(a, b int) int {
	if a > b {
		return a
	}
	return b
}
