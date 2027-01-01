package stream

import (
	"encoding/binary"
	"sort"
	"sync"
	"time"

	"lancast/internal/crypto"
	"lancast/internal/fec"
	"lancast/internal/protocol"
)

// Frame is a fully reassembled Annex B access unit.
type Frame struct {
	FrameID    uint32
	PTS        uint64
	IsIDR      bool
	Data       []byte
	CompleteAt time.Time
}

// ReceiverStats is a snapshot of receiver-side counters.
type ReceiverStats struct {
	DuplicateOrRetxPkts uint64
	AuthFailPkts        uint64
	FecRecovered        uint64
	FecParityPkts       uint64
	FramesReceived      uint64
	FramesDropped       uint64
	IdrRequests         uint64
	IdrRecoveries       uint64
	NackSentPkts        uint64
	NackBatches         uint64
	WaitingForIDR       bool
	LastCompletedFrame  uint32
}

// ReceiverConfig configures a media Receiver.
type ReceiverConfig struct {
	Key              [16]byte
	Salt             [4]byte
	Epoch            uint32
	FrameDeadline    time.Duration // default 12ms (must exceed sender burst spread + jitter)
	IDRThrottle      time.Duration // default 200ms
	IDRFrameDeadline time.Duration // default 30ms (large IDR bursts)
	OnFrame          func(*Frame)
	OnNack           func(seqs []uint64)
	OnIDRReq         func(requestID uint64)
	OnFrameDropped   func(frameID uint32)
}

type frameState struct {
	id           uint32
	pts          uint64
	isIDR        bool
	total        int
	k            int
	m            int
	firstArrival time.Time
	blocks       map[int][]byte         // global data pos -> 1336B block
	parity       map[int]map[int][]byte // group -> parity index p -> 1336B block
}

type missingEntry struct {
	firstMissing time.Time
	nackTimes    []time.Time // timestamps of NACKs sent for this packetSeq
	count        int
	frameID      uint32
}

// Receiver implements the media-plane receive path: replay protection,
// AES-GCM authentication, per-frame reassembly, immediate per-group RS
// recovery, zero-wait frame release, NACK gap feedback, frame deadlines and
// the NEED_IDR state machine.
type Receiver struct {
	mu     sync.Mutex
	cfg    ReceiverConfig
	replay *ReplayWindow
	stats  ReceiverStats

	frames map[uint32]*frameState
	dead   map[uint32]struct{} // completed or dropped frame IDs; late packets are ignored

	waitingIDR         bool
	lastIDRReq         time.Time
	lastIDRReqID       uint64
	idrReqCounter      uint64
	lastIDRFrameID     uint32
	lastHealthyFrameID uint32
	pendingCopies      int
	nextCopyAt         time.Time

	highest        uint64
	highestFrameID uint32 // frame that owns packetSeq == highest
	missing        map[uint64]*missingEntry
}

// NewReceiver creates a Receiver.
func NewReceiver(cfg ReceiverConfig) *Receiver {
	if cfg.FrameDeadline <= 0 {
		cfg.FrameDeadline = protocol.DefaultFrameDeadlineMs * time.Millisecond
	}
	if cfg.FrameDeadline > protocol.MaxFrameDeadlineMs*time.Millisecond {
		cfg.FrameDeadline = protocol.MaxFrameDeadlineMs * time.Millisecond
	}
	if cfg.IDRThrottle <= 0 {
		cfg.IDRThrottle = protocol.DefaultIDRThrottleMs * time.Millisecond
	}
	if cfg.IDRFrameDeadline <= 0 {
		cfg.IDRFrameDeadline = protocol.DefaultIDRFrameDeadlineMs * time.Millisecond
	}
	return &Receiver{
		cfg:     cfg,
		replay:  NewReplayWindow(),
		frames:  make(map[uint32]*frameState),
		dead:    make(map[uint32]struct{}),
		missing: make(map[uint64]*missingEntry),
	}
}

// HandlePacket processes one received 1392-byte UDP media datagram.
func (r *Receiver) HandlePacket(pkt []byte, now time.Time) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if len(pkt) != protocol.PacketSize {
		return
	}
	hdr, err := protocol.DecodeHeader(pkt[:protocol.HeaderSize])
	if err != nil {
		return
	}
	if r.cfg.Epoch != 0 && hdr.Epoch != r.cfg.Epoch {
		return
	}
	if !r.replay.Mark(hdr.PacketSeq) {
		r.stats.DuplicateOrRetxPkts++
		return
	}
	r.trackSeq(hdr.PacketSeq, hdr.FrameID, now)
	hdr, block, err := crypto.Open(r.cfg.Key, r.cfg.Salt, pkt)
	if err != nil {
		r.stats.AuthFailPkts++
		return
	}
	switch hdr.PktType {
	case protocol.PktVideoData:
		r.handleData(hdr, block[:], now)
	case protocol.PktFECParity:
		r.stats.FecParityPkts++
		r.handleParity(hdr, block[:], now)
	default:
		// Control packets from the sender are not part of the media path.
	}
}

func (r *Receiver) markDead(id uint32) {
	r.dead[id] = struct{}{}
	if len(r.dead) > 128 {
		for d := range r.dead {
			if d+64 < id {
				delete(r.dead, d)
			}
		}
	}
}

func (r *Receiver) getFrame(hdr protocol.Header, now time.Time) *frameState {
	k := int(hdr.FECK)
	s := int(hdr.TotalDataShards)
	m := int(hdr.FECM)
	if k < 1 || k > 254 || s < 1 || m > 16 {
		return nil
	}
	if _, ok := r.dead[hdr.FrameID]; ok {
		return nil
	}
	if fs, ok := r.frames[hdr.FrameID]; ok {
		if fs.k != k || fs.total != s || fs.m != m {
			return nil
		}
		return fs
	}
	if len(r.frames) >= protocol.MaxFramesInFlight {
		// Evict the oldest (smallest frameID) incomplete frame.
		var oldest uint32
		first := true
		for id := range r.frames {
			if first || id < oldest {
				oldest = id
				first = false
			}
		}
		if !first {
			delete(r.frames, oldest)
			r.dropMissingForFrame(oldest)
			r.markDead(oldest)
			r.stats.FramesDropped++
			if r.cfg.OnFrameDropped != nil {
				r.cfg.OnFrameDropped(oldest)
			}
			r.enterNeedIDR(now)
		}
	}
	fs := &frameState{
		id:           hdr.FrameID,
		pts:          hdr.PTSUs,
		isIDR:        hdr.IsIDR(),
		total:        s,
		k:            k,
		m:            m,
		firstArrival: now,
		blocks:       make(map[int][]byte, s),
		parity:       make(map[int]map[int][]byte),
	}
	r.frames[hdr.FrameID] = fs
	return fs
}

func (r *Receiver) handleData(hdr protocol.Header, block []byte, now time.Time) {
	fs := r.getFrame(hdr, now)
	if fs == nil {
		return
	}
	k := int(hdr.FECK)
	g := int(hdr.FECGroup)
	start := g * k
	if start >= fs.total {
		return
	}
	kAct := fs.total - start
	if kAct > k {
		kAct = k
	}
	if int(hdr.ShardIndex) >= kAct {
		return
	}
	pos := start + int(hdr.ShardIndex)
	if _, exists := fs.blocks[pos]; exists {
		return
	}
	fs.blocks[pos] = append([]byte(nil), block...)
	r.tryRecoverGroup(fs, g, now)
	r.checkComplete(fs, now)
}

func (r *Receiver) handleParity(hdr protocol.Header, block []byte, now time.Time) {
	fs := r.getFrame(hdr, now)
	if fs == nil {
		return
	}
	k := int(hdr.FECK)
	g := int(hdr.FECGroup)
	start := g * k
	if start >= fs.total {
		return
	}
	kAct := fs.total - start
	if kAct > k {
		kAct = k
	}
	p := int(hdr.ShardIndex) - kAct
	if p < 0 || p >= fs.m {
		return
	}
	if fs.parity[g] == nil {
		fs.parity[g] = make(map[int][]byte)
	}
	if _, exists := fs.parity[g][p]; exists {
		return
	}
	fs.parity[g][p] = append([]byte(nil), block...)
	r.tryRecoverGroup(fs, g, now)
	r.checkComplete(fs, now)
}

func (r *Receiver) tryRecoverGroup(fs *frameState, g int, now time.Time) {
	start := g * fs.k
	if start >= fs.total {
		return
	}
	kAct := fs.total - start
	if kAct > fs.k {
		kAct = fs.k
	}
	missing := 0
	for j := 0; j < kAct; j++ {
		if _, ok := fs.blocks[start+j]; !ok {
			missing++
		}
	}
	if missing == 0 {
		return
	}
	shards := make(map[int][]byte, kAct)
	for j := 0; j < kAct; j++ {
		if b, ok := fs.blocks[start+j]; ok {
			shards[j] = b
		}
	}
	for p := 0; p < fs.m; p++ {
		if b, ok := fs.parity[g][p]; ok {
			shards[kAct+p] = b
		}
	}
	if len(shards) < kAct {
		return
	}
	gen, err := fec.NewGenerator(fs.k, fs.m)
	if err != nil {
		return
	}
	rec, err := gen.Recover(kAct, fs.m, shards, protocol.ShardSize)
	if err != nil {
		return
	}
	for j := 0; j < kAct; j++ {
		if _, ok := fs.blocks[start+j]; !ok {
			fs.blocks[start+j] = append([]byte(nil), rec[j]...)
			r.stats.FecRecovered++
		}
	}
}

func (r *Receiver) checkComplete(fs *frameState, now time.Time) {
	if len(fs.blocks) < fs.total {
		return
	}
	// All data shards are present: assemble in global order immediately.
	var frameData []byte
	for pos := 0; pos < fs.total; pos++ {
		blk, ok := fs.blocks[pos]
		if !ok || len(blk) != protocol.ShardSize {
			return
		}
		n := int(binary.BigEndian.Uint16(blk[0:2]))
		if n > protocol.ShardPayload {
			delete(r.frames, fs.id)
			r.dropMissingForFrame(fs.id)
			r.markDead(fs.id)
			r.stats.FramesDropped++
			if r.cfg.OnFrameDropped != nil {
				r.cfg.OnFrameDropped(fs.id)
			}
			r.enterNeedIDR(now)
			return
		}
		frameData = append(frameData, blk[2:2+n]...)
	}
	delete(r.frames, fs.id)
	r.markDead(fs.id)
	// Packets of this frame that were lost before FEC recovery are no longer
	// worth requesting.
	r.dropMissingForFrame(fs.id)
	r.stats.FramesReceived++
	r.stats.LastCompletedFrame = fs.id

	// Any older incomplete frame can never be used now; drop it and mark the
	// reference chain broken.
	for id := range r.frames {
		if id < fs.id {
			delete(r.frames, id)
			r.dropMissingForFrame(id)
			r.markDead(id)
			r.stats.FramesDropped++
			if r.cfg.OnFrameDropped != nil {
				r.cfg.OnFrameDropped(id)
			}
			r.enterNeedIDR(now)
		}
	}
	if fs.isIDR {
		r.lastIDRFrameID = fs.id
	}
	if r.waitingIDR && !fs.isIDR {
		r.dropMissingForFrame(fs.id)
		r.stats.FramesDropped++
		if r.cfg.OnFrameDropped != nil {
			r.cfg.OnFrameDropped(fs.id)
		}
		// Keep re-requesting the IDR at the configured throttle interval while
		// non-IDR frames are being discarded: if an earlier request or its IDR
		// was lost, waiting for the next periodic GOP keyframe would stall
		// decoding for seconds.
		r.enterNeedIDR(now)
		return
	}
	if r.cfg.OnFrame != nil {
		r.cfg.OnFrame(&Frame{
			FrameID:    fs.id,
			PTS:        fs.pts,
			IsIDR:      fs.isIDR,
			Data:       frameData,
			CompleteAt: now,
		})
	}
}

// OnDecodeResult is called by the decoder pipeline after a frame submitted via
// OnFrame has been decoded (ok=true) or failed (ok=false). A successful IDR
// decode while waiting for an IDR leaves the NEED_IDR state.
func (r *Receiver) OnDecodeResult(frameID uint32, ok bool, now time.Time) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if ok {
		if !frameLessThan(frameID, r.lastHealthyFrameID) {
			r.lastHealthyFrameID = frameID
		}
		if r.waitingIDR && frameID == r.lastIDRFrameID {
			r.waitingIDR = false
			r.stats.IdrRecoveries++
		}
		return
	}
	if r.lastHealthyFrameID != 0 && frameLessThan(frameID, r.lastHealthyFrameID) {
		return
	}
	r.enterNeedIDR(now)
}

func frameLessThan(a, b uint32) bool {
	return b-a < 0x80000000 && a != b
}

func (r *Receiver) enterNeedIDR(now time.Time) {
	r.waitingIDR = true
	if r.lastIDRReq.IsZero() || now.Sub(r.lastIDRReq) >= r.cfg.IDRThrottle {
		r.lastIDRReq = now
		r.idrReqCounter++
		r.lastIDRReqID = r.idrReqCounter
		r.stats.IdrRequests++
		if r.cfg.OnIDRReq != nil {
			r.cfg.OnIDRReq(r.lastIDRReqID)
		}
		// Schedule the redundant second copy 2 ms later.
		r.pendingCopies = 1
		r.nextCopyAt = now.Add(2 * time.Millisecond)
	}
}

// Tick drives time-based logic: frame deadlines, the redundant IDR request
// copy and NACK batching. Call it every 1-2 ms.
func (r *Receiver) Tick(now time.Time) {
	r.mu.Lock()
	defer r.mu.Unlock()
	var expired []uint32
	for id, fs := range r.frames {
		dl := r.cfg.FrameDeadline
		if fs.isIDR && r.cfg.IDRFrameDeadline > dl {
			dl = r.cfg.IDRFrameDeadline
		}
		if now.Sub(fs.firstArrival) > dl {
			expired = append(expired, id)
		}
	}
	sort.Slice(expired, func(i, j int) bool { return expired[i] < expired[j] })
	for _, id := range expired {
		if _, ok := r.frames[id]; !ok {
			continue
		}
		delete(r.frames, id)
		r.dropMissingForFrame(id)
		r.markDead(id)
		r.stats.FramesDropped++
		if r.cfg.OnFrameDropped != nil {
			r.cfg.OnFrameDropped(id)
		}
		r.enterNeedIDR(now)
	}
	if r.pendingCopies > 0 && !now.Before(r.nextCopyAt) {
		if r.cfg.OnIDRReq != nil {
			r.cfg.OnIDRReq(r.lastIDRReqID)
		}
		r.pendingCopies--
		r.nextCopyAt = now.Add(2 * time.Millisecond)
	}
	if seqs := r.buildNack(now); len(seqs) > 0 {
		r.stats.NackSentPkts += uint64(len(seqs))
		r.stats.NackBatches++
		if r.cfg.OnNack != nil {
			r.cfg.OnNack(seqs)
		}
	}
}

func (r *Receiver) trackSeq(seq uint64, frameID uint32, now time.Time) {
	if seq == 0 {
		return
	}
	if r.highest == 0 {
		r.highest = seq
		r.highestFrameID = frameID
		return
	}
	if seq > r.highest {
		gap := seq - r.highest
		if gap > 1 && gap <= 512 {
			// Missing packets belong to the frame that owned the last seen seq:
			// a lost frame tail is only noticed when the next frame's first
			// packet arrives, and attributing it to the new frame would keep
			// NACKing packets of a frame that is already dead.
			owner := r.highestFrameID
			if owner == 0 {
				owner = frameID
			}
			for s := r.highest + 1; s < seq; s++ {
				r.missing[s] = &missingEntry{firstMissing: now, frameID: owner}
			}
		}
		r.highest = seq
		r.highestFrameID = frameID
		return
	}
	delete(r.missing, seq)
}

// dropMissingForFrame forgets pending NACK candidates of a completed or
// dropped frame so retransmissions are never requested for dead frames.
func (r *Receiver) dropMissingForFrame(id uint32) {
	for s, e := range r.missing {
		if e.frameID == id {
			delete(r.missing, s)
		}
	}
}

func (r *Receiver) buildNack(now time.Time) []uint64 {
	const (
		minRetryInterval = 2 * time.Millisecond  // at most one NACK per packet every 2 ms
		window           = 10 * time.Millisecond // and at most 2 NACKs per packet in any 10 ms
		maxPerWindow     = 2
		maxTotal         = 4
		giveUpAfter      = 100 * time.Millisecond
		maxBatch         = 32
	)
	var seqs []uint64
	for s, e := range r.missing {
		if _, dead := r.dead[e.frameID]; dead {
			delete(r.missing, s)
			continue
		}
		if now.Sub(e.firstMissing) > giveUpAfter {
			delete(r.missing, s)
			continue
		}
		if e.count >= maxTotal {
			continue
		}
		n := len(e.nackTimes)
		if n > 0 && now.Sub(e.nackTimes[n-1]) < minRetryInterval {
			continue
		}
		if n >= maxPerWindow && now.Sub(e.nackTimes[n-maxPerWindow]) < window {
			continue
		}
		seqs = append(seqs, s)
	}
	sort.Slice(seqs, func(i, j int) bool { return seqs[i] < seqs[j] })
	if len(seqs) > maxBatch {
		seqs = seqs[:maxBatch]
	}
	for _, s := range seqs {
		e := r.missing[s]
		e.nackTimes = append(e.nackTimes, now)
		e.count++
	}
	return seqs
}

// Stats returns a copy of the receiver counters.
func (r *Receiver) Stats() ReceiverStats {
	r.mu.Lock()
	defer r.mu.Unlock()
	s := r.stats
	s.WaitingForIDR = r.waitingIDR
	return s
}

// WaitingForIDR reports whether the receiver is dropping non-IDR frames while
// waiting for an IDR frame.
func (r *Receiver) WaitingForIDR() bool { return r.waitingIDR }

// HighestSeq returns the highest packet sequence number seen so far.
func (r *Receiver) HighestSeq() uint64 { return r.replay.Highest() }
