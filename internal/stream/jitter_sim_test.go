package stream

import (
	"bytes"
	"container/heap"
	"math"
	"math/rand"
	"sort"
	"testing"
	"time"

	"lancast/internal/protocol"
)

// This file simulates the full media path locally (no win-ai needed):
// 60 fps frame cadence -> per-frame burst pacing -> a FIFO Wi-Fi link with
// serialization, jitter, MAC retry stalls and loss -> the real Receiver
// (reassembly, FEC, NACK, deadlines, NEED_IDR) -> simulated sender feedback
// (NACK retransmit, IDR_REQ forces the next frame to be an IDR).
//
// It is the regression harness for the jitter -> deadline miss -> NEED_IDR
// cascade: with the old 4 ms burst cap + 6 ms frame deadline the receiver
// drops frames and requests IDRs on a lossless-but-jittery channel, while the
// tuned pacing caps + 12 ms deadline recover cleanly.

type simConfig struct {
	bitrateBps  float64
	maxSpreadP  time.Duration // max spread of one P frame burst
	maxSpreadID time.Duration // max spread of one IDR frame burst

	frameDeadline    time.Duration
	idrFrameDeadline time.Duration
	idrThrottle      time.Duration

	linkBps    float64       // serialization rate of the Wi-Fi link
	jitterMean time.Duration // per-packet exponential jitter mean
	macRetryP  float64       // probability of a MAC retry / HOL stall
	lossP      float64
	fbDelay    time.Duration // receiver->sender feedback propagation delay
	cadenceJit time.Duration // capture/encode cadence jitter
}

type simResult struct {
	framesEmitted int
	framesDropped uint64
	idrRequests   uint64
	nackBatches   uint64
	fecRecovered  uint64
	corrupt       int
	latencyP50    time.Duration // P-frame sendStart -> reassembled
	latencyP95    time.Duration
}

type simPkt struct {
	at      time.Time
	wire    []byte
	frameID uint32
	isData  bool
}

type pktHeap []simPkt

func (h pktHeap) Len() int            { return len(h) }
func (h pktHeap) Less(i, j int) bool  { return h[i].at.Before(h[j].at) }
func (h pktHeap) Swap(i, j int)       { h[i], h[j] = h[j], h[i] }
func (h *pktHeap) Push(x interface{}) { *h = append(*h, x.(simPkt)) }
func (h *pktHeap) Pop() interface{} {
	old := *h
	n := len(old)
	x := old[n-1]
	*h = old[:n-1]
	return x
}

type simFeedback struct {
	at       time.Time
	isIDRReq bool
	reqID    uint64
	seqs     []uint64
}

type fbHeap []simFeedback

func (h fbHeap) Len() int            { return len(h) }
func (h fbHeap) Less(i, j int) bool  { return h[i].at.Before(h[j].at) }
func (h fbHeap) Swap(i, j int)       { h[i], h[j] = h[j], h[i] }
func (h *fbHeap) Push(x interface{}) { *h = append(*h, x.(simFeedback)) }
func (h *fbHeap) Pop() interface{} {
	old := *h
	n := len(old)
	x := old[n-1]
	*h = old[:n-1]
	return x
}

type simTrack struct {
	sendStart  time.Time
	completeAt time.Time
	isIDR      bool
}

func runSim(t *testing.T, cfg simConfig, seed int64, seconds int) simResult {
	t.Helper()
	rng := rand.New(rand.NewSource(seed))
	const fps = 60
	frameDur := time.Second / fps
	totalFrames := seconds * fps
	base := time.Unix(10000, 0)

	var res simResult
	var emitted []uint32
	originals := map[uint32][]byte{}
	track := map[uint32]*simTrack{}
	pktQ := &pktHeap{}
	fbQ := &fbHeap{}
	curNow := base

	rcv := NewReceiver(ReceiverConfig{
		Key:              testKey,
		Salt:             testSalt,
		Epoch:            1,
		FrameDeadline:    cfg.frameDeadline,
		IDRThrottle:      cfg.idrThrottle,
		IDRFrameDeadline: cfg.idrFrameDeadline,
		OnFrame: func(f *Frame) {
			emitted = append(emitted, f.FrameID)
			if tr, ok := track[f.FrameID]; ok {
				tr.completeAt = f.CompleteAt
			}
			if orig, ok := originals[f.FrameID]; !ok || !bytes.Equal(orig, f.Data) {
				res.corrupt++
			}
		},
		OnNack: func(seqs []uint64) {
			res.nackBatches++
			heap.Push(fbQ, simFeedback{at: curNow.Add(cfg.fbDelay + time.Duration(rng.Intn(400))*time.Microsecond), seqs: append([]uint64(nil), seqs...)})
		},
		OnIDRReq: func(id uint64) {
			res.idrRequests++
			heap.Push(fbQ, simFeedback{at: curNow.Add(cfg.fbDelay + time.Duration(rng.Intn(400))*time.Microsecond), isIDRReq: true, reqID: id})
		},
	})

	seq := uint64(1)
	ring := map[uint64][]byte{}
	type ringInfo struct {
		frameID uint32
		isData  bool
	}
	ringMeta := map[uint64]ringInfo{}
	forceIDR := false
	lastForced := time.Time{}
	seenReqIDs := map[uint64]bool{}
	senderFree := base
	linkFree := base
	linkBytesPerSec := cfg.linkBps / 8
	ser := time.Duration(float64(protocol.PacketSize) / linkBytesPerSec * float64(time.Second))
	rate := math.Max(cfg.bitrateBps*1.3, 5_000_000)
	naturalInterval := time.Duration(float64(protocol.PacketSize) / (rate / 8) * float64(time.Second))

	enqueueOnLink := func(sendAt time.Time, w []byte, frameID uint32, isData bool) {
		if sendAt.Before(linkFree) {
			sendAt = linkFree
		}
		linkFree = sendAt.Add(ser)
		arr := linkFree
		if rng.Float64() < cfg.macRetryP {
			// 802.11 retry / aggregation stall: this packet and every later
			// one wait for the retry.
			retry := time.Duration(1500+rng.Intn(4500)) * time.Microsecond
			linkFree = linkFree.Add(retry)
			arr = arr.Add(retry)
		}
		if cfg.jitterMean > 0 {
			arr = arr.Add(time.Duration(rng.ExpFloat64() * float64(cfg.jitterMean)))
		}
		heap.Push(pktQ, simPkt{at: arr, wire: w, frameID: frameID, isData: isData})
	}

	sendFrame := func(id uint32, start time.Time, isIDR bool, size int) {
		data := make([]byte, size)
		rng.Read(data)
		originals[id] = data
		pkts, err := BuildFramePackets(id, uint64(id)*16667, isIDR, data, 1, 12, 2, 3, seq)
		if err != nil {
			t.Fatal(err)
		}
		seq += uint64(len(pkts))
		wires := sealPackets(t, pkts)
		n := len(pkts)
		spread := cfg.maxSpreadP
		if isIDR {
			spread = cfg.maxSpreadID
		}
		interval := naturalInterval
		if n > 1 {
			if capInterval := spread / time.Duration(n-1); interval > capInterval {
				interval = capInterval
			}
		} else {
			interval = 0
		}
		if start.Before(senderFree) {
			start = senderFree
		}
		track[id] = &simTrack{sendStart: start, isIDR: isIDR}
		for i, w := range wires {
			isData := pkts[i].Header.PktType == protocol.PktVideoData
			ring[pkts[i].Header.PacketSeq] = w
			ringMeta[pkts[i].Header.PacketSeq] = ringInfo{frameID: id, isData: isData}
			if rng.Float64() < cfg.lossP {
				continue
			}
			enqueueOnLink(start.Add(time.Duration(i)*interval), w, id, isData)
		}
		senderFree = start.Add(time.Duration(maxInt(n-1, 0)) * interval)
		if len(ring) > 4096 {
			for s := range ring {
				if s+4096 < seq {
					delete(ring, s)
				}
			}
		}
	}

	nextFrame := uint32(1)
	nextFrameAt := base
	lastNaturalIDR := nextFrame
	nextTick := base
	endTime := base.Add(time.Duration(seconds)*time.Second + 5*time.Second)

	for len(emitted) < totalFrames && curNow.Before(endTime) {
		next := nextTick
		if int(nextFrame) <= totalFrames && nextFrameAt.Before(next) {
			next = nextFrameAt
		}
		if pktQ.Len() > 0 && (*pktQ)[0].at.Before(next) {
			next = (*pktQ)[0].at
		}
		if fbQ.Len() > 0 && (*fbQ)[0].at.Before(next) {
			next = (*fbQ)[0].at
		}
		if next.Before(curNow) {
			next = curNow
		}
		curNow = next

		// 1) Frame cadence (one frame every 16.7 ms +/- capture jitter).
		for !curNow.Before(nextFrameAt) && int(nextFrame) <= totalFrames {
			id := nextFrame
			isIDR := forceIDR || id-lastNaturalIDR >= 120
			if isIDR {
				forceIDR = false
				lastNaturalIDR = id
			}
			size := 80_000 + rng.Intn(70_000)
			if isIDR {
				size = 300_000 + rng.Intn(150_000)
			}
			sendFrame(id, nextFrameAt, isIDR, size)
			nextFrame++
			jit := time.Duration(0)
			if cfg.cadenceJit > 0 {
				jit = time.Duration(rng.Intn(int(cfg.cadenceJit)*2+1)) - cfg.cadenceJit
			}
			nextFrameAt = nextFrameAt.Add(frameDur + jit)
		}

		// 2) Deliver packets due by now.
		for pktQ.Len() > 0 && !(*pktQ)[0].at.After(curNow) {
			p := heap.Pop(pktQ).(simPkt)
			rcv.HandlePacket(p.wire, p.at)
		}

		// 3) Feedback to the sender.
		for fbQ.Len() > 0 && !(*fbQ)[0].at.After(curNow) {
			f := heap.Pop(fbQ).(simFeedback)
			if f.isIDRReq {
				if !seenReqIDs[f.reqID] {
					seenReqIDs[f.reqID] = true
					if lastForced.IsZero() || f.at.Sub(lastForced) >= 150*time.Millisecond {
						lastForced = f.at
						forceIDR = true
					}
				}
				continue
			}
			for _, s := range f.seqs {
				if w, ok := ring[s]; ok && rng.Float64() >= cfg.lossP {
					meta := ringMeta[s]
					enqueueOnLink(f.at, w, meta.frameID, meta.isData)
				}
			}
		}

		// 4) Receiver tick every 1 ms; decoder accepts emitted frames at once.
		if !curNow.Before(nextTick) {
			rcv.Tick(curNow)
			nextTick = curNow.Add(time.Millisecond)
		}
		for len(emitted) > res.framesEmitted {
			rcv.OnDecodeResult(emitted[res.framesEmitted], true, curNow)
			res.framesEmitted++
		}
	}

	st := rcv.Stats()
	res.framesEmitted = len(emitted)
	res.framesDropped = st.FramesDropped
	res.fecRecovered = st.FecRecovered
	res.nackBatches = st.NackBatches
	res.idrRequests = st.IdrRequests
	var lat []time.Duration
	for _, tr := range track {
		if tr.completeAt.IsZero() || tr.isIDR {
			continue
		}
		lat = append(lat, tr.completeAt.Sub(tr.sendStart))
	}
	if len(lat) > 2 {
		sort.Slice(lat, func(i, j int) bool { return lat[i] < lat[j] })
		res.latencyP50 = lat[len(lat)/2]
		res.latencyP95 = lat[int(float64(len(lat))*0.95)]
	}
	return res
}

func TestJitterSimulation(t *testing.T) {
	base := simConfig{
		bitrateBps:       60_000_000,
		maxSpreadP:       protocol.DefaultPacingSpreadPMs * time.Millisecond,
		maxSpreadID:      protocol.DefaultPacingSpreadIDRMs * time.Millisecond,
		frameDeadline:    protocol.DefaultFrameDeadlineMs * time.Millisecond,
		idrFrameDeadline: protocol.DefaultIDRFrameDeadlineMs * time.Millisecond,
		idrThrottle:      protocol.DefaultIDRThrottleMs * time.Millisecond,
		linkBps:          400_000_000,
		jitterMean:       50 * time.Microsecond,
		macRetryP:        0.0002,
		lossP:            0.00005,
		fbDelay:          1 * time.Millisecond,
		cadenceJit:       500 * time.Microsecond,
	}
	legacy := func(c *simConfig) {
		c.maxSpreadP = 4 * time.Millisecond
		c.maxSpreadID = 4 * time.Millisecond
		c.frameDeadline = 6 * time.Millisecond
	}

	// Old design: 4 ms burst cap + 6 ms deadline reproduces the baseline
	// symptom (a handful of frames dropped -> NEED_IDR cascade) even though no
	// packets are actually lost (FEC/NACK recover the rare real loss).
	old := base
	legacy(&old)
	rOld := runSim(t, old, 42, 20)
	t.Logf("legacy 4/4ms dl6:   emitted=%d dropped=%d idrReq=%d nackBatches=%d fec=%d latP50=%v latP95=%v",
		rOld.framesEmitted, rOld.framesDropped, rOld.idrRequests, rOld.nackBatches, rOld.fecRecovered, rOld.latencyP50, rOld.latencyP95)
	if rOld.framesDropped == 0 || rOld.idrRequests == 0 {
		t.Fatalf("simulation did not reproduce the deadline cascade: %+v", rOld)
	}
	if rOld.corrupt != 0 {
		t.Fatalf("corrupt frames emitted: %d", rOld.corrupt)
	}

	// New design: 6/12 ms pacing caps + 12 ms deadline absorbs the jitter
	// without dropping frames or requesting IDRs.
	rNew := runSim(t, base, 42, 20)
	t.Logf("new 6/12ms dl12:    emitted=%d dropped=%d idrReq=%d nackBatches=%d fec=%d latP50=%v latP95=%v",
		rNew.framesEmitted, rNew.framesDropped, rNew.idrRequests, rNew.nackBatches, rNew.fecRecovered, rNew.latencyP50, rNew.latencyP95)
	if rNew.framesDropped != 0 || rNew.idrRequests != 0 {
		t.Fatalf("new design still drops frames on jittery channel: %+v", rNew)
	}
	if rNew.framesEmitted != 20*60 || rNew.corrupt != 0 {
		t.Fatalf("new design emitted %d/1200 corrupt=%d", rNew.framesEmitted, rNew.corrupt)
	}
	if rNew.nackBatches >= rOld.nackBatches {
		t.Fatalf("pacing did not reduce reorder-driven NACKs: new=%d old=%d", rNew.nackBatches, rOld.nackBatches)
	}
	// The wider P spread costs less than 3 ms of reassembly latency.
	if rNew.latencyP50 > rOld.latencyP50+3*time.Millisecond {
		t.Fatalf("latency regression: old=%v new=%v", rOld.latencyP50, rNew.latencyP50)
	}

	// Lossy channel (0.2% loss, retries): NACK has time to repair within the
	// 12 ms deadline, so drops and IDR requests stay near zero.
	lossy := base
	lossy.macRetryP = 0.0004
	lossy.jitterMean = 100 * time.Microsecond
	lossy.lossP = 0.002
	rLoss := runSim(t, lossy, 7, 14)
	t.Logf("lossy 0.2%% new:     emitted=%d dropped=%d idrReq=%d nackBatches=%d fec=%d",
		rLoss.framesEmitted, rLoss.framesDropped, rLoss.idrRequests, rLoss.nackBatches, rLoss.fecRecovered)
	if rLoss.framesDropped > 4 || rLoss.idrRequests > 2 {
		t.Fatalf("lossy channel cascade: dropped=%d idrReq=%d", rLoss.framesDropped, rLoss.idrRequests)
	}
	if rLoss.corrupt != 0 {
		t.Fatalf("corrupt frames emitted on lossy channel: %d", rLoss.corrupt)
	}
	if rLoss.fecRecovered == 0 || rLoss.nackBatches == 0 {
		t.Fatalf("lossy sim did not exercise FEC/NACK: %+v", rLoss)
	}
}
