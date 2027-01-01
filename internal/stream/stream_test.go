package stream

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"math/rand"
	"os"
	"path/filepath"
	"testing"
	"time"

	"lancast/internal/crypto"
	"lancast/internal/protocol"
)

var (
	testKey  = [16]byte{0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f}
	testSalt = [4]byte{0xde, 0xad, 0xbe, 0xef}
)

func sealPackets(t *testing.T, pkts []Packetized) [][]byte {
	t.Helper()
	out := make([][]byte, len(pkts))
	for i, p := range pkts {
		wire, err := crypto.Seal(testKey, testSalt, p.Header, p.Block)
		if err != nil {
			t.Fatal(err)
		}
		out[i] = append([]byte(nil), wire[:]...)
	}
	return out
}

func makeFrame(r *rand.Rand, n int) []byte {
	b := make([]byte, n)
	r.Read(b)
	return b
}

func TestReplayWindow(t *testing.T) {
	w := NewReplayWindow()
	if !w.Mark(1) || w.Mark(1) {
		t.Fatal("seq 1 duplicate handling")
	}
	if !w.Mark(5) || !w.Mark(3) || w.Mark(3) || w.Mark(5) {
		t.Fatal("out of order handling")
	}
	if w.Seen(2) || w.Seen(4) {
		t.Fatal("unseen marked seen")
	}
	// Fill beyond window size; old seqs must be rejected as too old.
	for s := uint64(6); s < 5000; s++ {
		if !w.Mark(s) {
			t.Fatalf("seq %d rejected", s)
		}
	}
	if w.Mark(5000 - 4096) {
		t.Fatal("old seq inside/at window edge accepted")
	}
	if w.Mark(10) {
		t.Fatal("ancient seq accepted")
	}
	if !w.Seen(4999) || w.Seen(5000) {
		t.Fatal("seen check")
	}
	// A duplicate of a recent seq after wraparound must be rejected.
	if w.Mark(4999) {
		t.Fatal("recent duplicate accepted")
	}
	if !w.Mark(5001) {
		t.Fatal("new seq after duplicate rejected")
	}
	// Huge jump clears old bits without alias false positives.
	if !w.Mark(20000) || !w.Mark(20000-4095) || w.Mark(20000-4095) {
		t.Fatal("window jump alias")
	}
	// Zero sequence is always rejected.
	if w.Mark(0) || !w.Seen(0) {
		t.Fatal("seq 0 handling")
	}
}

func TestPacketizerLayoutAndInterleaving(t *testing.T) {
	r := rand.New(rand.NewSource(7))
	data := makeFrame(r, 1332*5+10) // S = 6 data shards
	pkts, err := BuildFramePackets(42, 777, false, data, 99, 4, 2, 3, 1000)
	if err != nil {
		t.Fatal(err)
	}
	// groups = ceil(6/4) = 2; k_g = 4 and 2; parity 2 each => 6 + 4 = 10 packets.
	if len(pkts) != 10 {
		t.Fatalf("packet count %d", len(pkts))
	}
	// Sequence numbers strictly increasing from seqStart.
	for i, p := range pkts {
		if p.Header.PacketSeq != uint64(1000+i) {
			t.Fatalf("seq %d = %d", i, p.Header.PacketSeq)
		}
		if p.Header.PayloadLen != protocol.ShardSize || p.Header.FECK != 4 || p.Header.FECM != 2 || p.Header.TotalDataShards != 6 {
			t.Fatalf("header fields %+v", p.Header)
		}
		if p.Header.IsIDR() {
			t.Fatal("P frame marked IDR")
		}
	}
	// First four packets must be the first data shard of each group / round:
	// round 0: group0 data0, group1 data0; round 1: group0 data1, group1 data1...
	if pkts[0].Header.FECGroup != 0 || pkts[0].Header.ShardIndex != 0 || pkts[0].Header.PktType != protocol.PktVideoData {
		t.Fatalf("pkt0 %+v", pkts[0].Header)
	}
	if pkts[1].Header.FECGroup != 1 || pkts[1].Header.ShardIndex != 0 || pkts[1].Header.PktType != protocol.PktVideoData {
		t.Fatalf("pkt1 %+v", pkts[1].Header)
	}
	// Last data shard (pos 5 = group1 shard1) has endOfFrame flag.
	foundEOF := false
	for _, p := range pkts {
		if p.Header.PktType == protocol.PktVideoData && p.Header.GlobalDataPos() == 5 {
			if !p.Header.EndOfFrame() {
				t.Fatal("last data shard missing endOfFrame")
			}
			foundEOF = true
		}
	}
	if !foundEOF {
		t.Fatal("last data shard not found")
	}
	// Reassemble payload from data shards only.
	var got []byte
	for pos := 0; pos < 6; pos++ {
		for _, p := range pkts {
			if p.Header.PktType == protocol.PktVideoData && p.Header.GlobalDataPos() == pos {
				d, err := protocol.BlockData(p.Block[:])
				if err != nil {
					t.Fatal(err)
				}
				got = append(got, d...)
			}
		}
	}
	if !bytes.Equal(got, data) {
		t.Fatal("data shards do not reassemble frame")
	}
	// IDR frame uses mIDR parity.
	idrPkts, err := BuildFramePackets(43, 778, true, data, 99, 4, 2, 3, 2000)
	if err != nil {
		t.Fatal(err)
	}
	if len(idrPkts) != 6+2*3 {
		t.Fatalf("IDR packet count %d", len(idrPkts))
	}
	if !idrPkts[0].Header.IsIDR() || idrPkts[0].Header.FECM != 3 {
		t.Fatal("IDR flags/m")
	}
	// Oversized single-shard boundary: exactly 1332 bytes -> S=1.
	one, _ := BuildFramePackets(1, 1, true, make([]byte, 1332), 1, 12, 2, 3, 1)
	if len(one) != 1+3 || one[0].Header.TotalDataShards != 1 || !one[0].Header.EndOfFrame() {
		t.Fatalf("single shard frame: %d pkts", len(one))
	}
	// 1333 bytes -> S=2.
	two, _ := BuildFramePackets(1, 1, false, make([]byte, 1333), 1, 12, 2, 3, 1)
	if two[0].Header.TotalDataShards != 2 || len(two) != 2+2 {
		t.Fatalf("two shard frame: %d pkts", len(two))
	}
	// Invalid inputs.
	if _, err := BuildFramePackets(1, 1, false, nil, 1, 12, 2, 3, 1); err == nil {
		t.Fatal("accepted empty frame")
	}
	if _, err := BuildFramePackets(1, 1, false, make([]byte, 10), 1, 0, 2, 3, 1); err == nil {
		t.Fatal("accepted K=0")
	}
}

func TestPacketizerGoldenVector(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "testdata", "protocol_vectors.json"))
	if err != nil {
		t.Fatal(err)
	}
	var v struct {
		Frame struct {
			AnnexBHex       string `json:"annexBHex"`
			FrameID         uint32 `json:"frameID"`
			PtsUs           uint64 `json:"ptsUs"`
			IsIDR           bool   `json:"isIDR"`
			Epoch           uint32 `json:"epoch"`
			K               int    `json:"k"`
			MP              int    `json:"mP"`
			MIDR            int    `json:"mIDR"`
			SeqStart        uint64 `json:"seqStart"`
			TotalDataShards int    `json:"totalDataShards"`
			PacketCount     int    `json:"packetCount"`
			Order           []struct {
				Seq   uint64 `json:"seq"`
				Type  uint8  `json:"type"`
				Group uint8  `json:"group"`
				Shard uint8  `json:"shard"`
				Flags uint16 `json:"flags"`
			} `json:"order"`
			FirstBlockHex  string `json:"firstBlockHex"`
			FirstHeaderHex string `json:"firstHeaderHex"`
		} `json:"frame"`
	}
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	f := v.Frame
	data, _ := hex.DecodeString(f.AnnexBHex)
	pkts, err := BuildFramePackets(f.FrameID, f.PtsUs, f.IsIDR, data, f.Epoch, f.K, f.MP, f.MIDR, f.SeqStart)
	if err != nil {
		t.Fatal(err)
	}
	if len(pkts) != f.PacketCount || len(pkts) != len(f.Order) {
		t.Fatalf("count %d vs %d", len(pkts), f.PacketCount)
	}
	for i, p := range pkts {
		o := f.Order[i]
		if p.Header.PacketSeq != o.Seq || p.Header.PktType != o.Type || p.Header.FECGroup != o.Group || p.Header.ShardIndex != o.Shard || p.Header.Flags != o.Flags {
			t.Fatalf("packet %d mismatch: %+v vs %+v", i, p.Header, o)
		}
	}
	h := pkts[0].Header.Encode()
	if hex.EncodeToString(h[:]) != f.FirstHeaderHex {
		t.Fatal("first header mismatch")
	}
	if hex.EncodeToString(pkts[0].Block[:]) != f.FirstBlockHex {
		t.Fatal("first block mismatch")
	}
}

func newTestReceiver(onFrame func(*Frame), onNack func([]uint64), onIDR func(uint64)) *Receiver {
	return NewReceiver(ReceiverConfig{
		Key: testKey, Salt: testSalt,
		OnFrame: onFrame, OnNack: onNack, OnIDRReq: onIDR,
	})
}

func TestReceiverLosslessAndDuplicate(t *testing.T) {
	r := rand.New(rand.NewSource(1))
	var got []*Frame
	rcv := newTestReceiver(func(f *Frame) { got = append(got, f) }, nil, nil)
	seq := uint64(1)
	var originals [][]byte
	for i := 0; i < 20; i++ {
		data := makeFrame(r, 1000+r.Intn(60000))
		originals = append(originals, data)
		pkts, err := BuildFramePackets(uint32(i+1), uint64(i)*16667, i%10 == 0, data, 5, 12, 2, 3, seq)
		if err != nil {
			t.Fatal(err)
		}
		seq += uint64(len(pkts))
		wires := sealPackets(t, pkts)
		now := time.Unix(0, 0).Add(time.Duration(i) * 16667 * time.Microsecond)
		for _, w := range wires {
			rcv.HandlePacket(w, now)
		}
		// Duplicate retransmission of a few packets must be ignored.
		rcv.HandlePacket(wires[0], now.Add(time.Millisecond))
		rcv.HandlePacket(wires[len(wires)-1], now.Add(time.Millisecond))
		rcv.Tick(now.Add(5 * time.Millisecond))
		if len(got) != i+1 {
			t.Fatalf("frame %d not emitted immediately (got %d)", i, len(got))
		}
		if !bytes.Equal(got[i].Data, data) || got[i].FrameID != uint32(i+1) || got[i].PTS != uint64(i)*16667 || got[i].IsIDR != (i%10 == 0) {
			t.Fatalf("frame %d mismatch", i)
		}
		rcv.OnDecodeResult(uint32(i+1), true, now.Add(6*time.Millisecond))
	}
	st := rcv.Stats()
	if st.FramesReceived != 20 || st.FramesDropped != 0 || st.DuplicateOrRetxPkts != 40 || st.WaitingForIDR {
		t.Fatalf("stats %+v", st)
	}
	if rcv.WaitingForIDR() {
		t.Fatal("unexpected waitingIDR")
	}
}

func TestReceiverFECRecoveryWithoutNack(t *testing.T) {
	r := rand.New(rand.NewSource(2))
	for _, isIDR := range []bool{false, true} {
		var got []*Frame
		var nacks int
		rcv := newTestReceiver(func(f *Frame) { got = append(got, f) }, func([]uint64) { nacks++ }, nil)
		data := makeFrame(r, 1332*30) // 30 shards, 3 groups (12,12,6)
		pkts, err := BuildFramePackets(1, 100, isIDR, data, 1, 12, 2, 3, 1)
		if err != nil {
			t.Fatal(err)
		}
		wires := sealPackets(t, pkts)
		m := 2
		if isIDR {
			m = 3
		}
		now := time.Now()
		// Drop exactly m data shards in every group (recoverable by parity only).
		dropped := 0
		for i, p := range pkts {
			if p.Header.PktType == protocol.PktVideoData && int(p.Header.ShardIndex) < m {
				dropped++
				continue
			}
			rcv.HandlePacket(wires[i], now)
		}
		if len(got) != 1 || !bytes.Equal(got[0].Data, data) {
			t.Fatalf("isIDR=%v: FEC did not recover frame (got %d)", isIDR, len(got))
		}
		st := rcv.Stats()
		if st.FecRecovered != uint64(dropped) {
			t.Fatalf("isIDR=%v: fecRecovered=%d want %d", isIDR, st.FecRecovered, dropped)
		}
		rcv.Tick(now.Add(time.Millisecond))
		if nacks != 0 {
			t.Fatalf("unexpected nack after complete frame: %d", nacks)
		}
	}
}

func TestReceiverNACKAndRetransmit(t *testing.T) {
	r := rand.New(rand.NewSource(3))
	var got []*Frame
	var nackBatches [][]uint64
	rcv := newTestReceiver(func(f *Frame) { got = append(got, f) }, func(seqs []uint64) { nackBatches = append(nackBatches, append([]uint64(nil), seqs...)) }, nil)
	// 3000 bytes -> 3 data shards + 2 parity shards (K=12, m=2). Dropping one
	// data shard and both parity shards leaves only 2 of 3 required shards, so
	// the frame cannot be completed until the retransmission arrives.
	data := makeFrame(r, 3000)
	pkts, _ := BuildFramePackets(1, 1, false, data, 1, 12, 2, 3, 1)
	wires := sealPackets(t, pkts)
	now := time.Now()
	dropData, dropParity := -1, 0
	for i, p := range pkts {
		if p.Header.PktType == protocol.PktVideoData && p.Header.ShardIndex == 1 {
			dropData = i
			continue
		}
		if p.Header.PktType == protocol.PktFECParity {
			dropParity++
			continue
		}
		rcv.HandlePacket(wires[i], now)
	}
	if dropData < 0 || dropParity != 2 {
		t.Fatalf("drop setup failed: data=%d parity=%d", dropData, dropParity)
	}
	if len(got) != 0 {
		t.Fatal("frame emitted although only 2 of 3 shards are available")
	}
	// First tick emits NACK listing the missing sequence that has a received
	// packet after it (the trailing lost parity packets are not yet known to be
	// missing).
	rcv.Tick(now.Add(time.Millisecond))
	if len(nackBatches) != 1 || len(nackBatches[0]) != 1 {
		t.Fatalf("nack batches %v", nackBatches)
	}
	missingSeq := pkts[dropData].Header.PacketSeq
	if nackBatches[0][0] != missingSeq {
		t.Fatalf("nack seq %d want %d", nackBatches[0][0], missingSeq)
	}
	// Retry 1 ms later is suppressed by the 2 ms minimum interval.
	rcv.Tick(now.Add(2 * time.Millisecond))
	if len(nackBatches) != 1 {
		t.Fatalf("nack retried too early: %d batches", len(nackBatches))
	}
	// 3 ms after the first request a second request is allowed.
	rcv.Tick(now.Add(4 * time.Millisecond))
	if len(nackBatches) != 2 {
		t.Fatalf("expected second nack, got %d", len(nackBatches))
	}
	// Retransmission of the data shard arrives (same ciphertext bytes) ->
	// all 3 data shards present -> frame completes immediately. It arrives at
	// +5 ms, before the 6 ms frame deadline.
	rcv.HandlePacket(wires[dropData], now.Add(5*time.Millisecond))
	if len(got) != 1 || !bytes.Equal(got[0].Data, data) {
		t.Fatalf("frame not completed after retransmit (got %d)", len(got))
	}
	st := rcv.Stats()
	if st.NackSentPkts != 2 || st.NackBatches != 2 {
		t.Fatalf("nack stats %+v", st)
	}
}

func TestReceiverFrameDeadlineAndNeedIDR(t *testing.T) {
	r := rand.New(rand.NewSource(4))
	var got []*Frame
	var idrReqs []uint64
	var idrTimes []time.Time
	rcv := newTestReceiver(func(f *Frame) { got = append(got, f) }, nil, func(id uint64) {
		idrReqs = append(idrReqs, id)
		idrTimes = append(idrTimes, lastNow)
	})
	now := time.Unix(1000, 0)
	lastNow = now
	// Frame 1: P frame, deliver only part of it.
	data1 := makeFrame(r, 1332*15)
	pkts1, _ := BuildFramePackets(1, 10, false, data1, 1, 12, 2, 3, 1)
	wires1 := sealPackets(t, pkts1)
	for i := 0; i < 5; i++ {
		rcv.HandlePacket(wires1[i], now)
	}
	// Not yet expired just before the default deadline.
	dl := time.Duration(protocol.DefaultFrameDeadlineMs) * time.Millisecond
	rcv.Tick(now.Add(dl - time.Millisecond))
	if rcv.WaitingForIDR() {
		t.Fatal("expired too early")
	}
	// Past the default deadline: dropped and IDR requested.
	lastNow = now.Add(dl + time.Millisecond)
	rcv.Tick(lastNow)
	if !rcv.WaitingForIDR() || len(idrReqs) != 1 {
		t.Fatalf("deadline did not trigger NEED_IDR: waiting=%v reqs=%d", rcv.WaitingForIDR(), len(idrReqs))
	}
	// Second copy 2ms later.
	lastNow = lastNow.Add(2 * time.Millisecond)
	rcv.Tick(lastNow)
	if len(idrReqs) != 2 || idrReqs[1] != idrReqs[0] {
		t.Fatalf("expected duplicate IDR_REQ copy: %v", idrReqs)
	}
	// A complete non-IDR frame while waiting must be dropped.
	data2 := makeFrame(r, 5000)
	pkts2, _ := BuildFramePackets(2, 20, false, data2, 1, 12, 2, 3, 200)
	for _, w := range sealPackets(t, pkts2) {
		rcv.HandlePacket(w, lastNow)
	}
	if len(got) != 0 {
		t.Fatal("non-IDR frame emitted while waiting for IDR")
	}
	// Another frame failure within the IDR throttle window must not issue a new
	// request ID.
	data3 := makeFrame(r, 1332*15)
	pkts3, _ := BuildFramePackets(3, 30, false, data3, 1, 12, 2, 3, 400)
	for i := 0; i < 3; i++ {
		rcv.HandlePacket(sealPackets(t, pkts3)[i], lastNow)
	}
	lastNow = lastNow.Add(dl + time.Millisecond)
	rcv.Tick(lastNow)
	if len(idrReqs) != 2 {
		t.Fatalf("IDR request not throttled: %d reqs", len(idrReqs))
	}
	// IDR frame completes -> emitted even while waiting; decode success exits state.
	data4 := makeFrame(r, 8000)
	pkts4, _ := BuildFramePackets(4, 40, true, data4, 1, 12, 2, 3, 600)
	for _, w := range sealPackets(t, pkts4) {
		rcv.HandlePacket(w, lastNow)
	}
	if len(got) != 1 || !got[0].IsIDR || !bytes.Equal(got[0].Data, data4) {
		t.Fatalf("IDR frame not emitted: %d", len(got))
	}
	if !rcv.WaitingForIDR() {
		t.Fatal("state must wait for decoder confirmation")
	}
	rcv.OnDecodeResult(4, true, lastNow)
	if rcv.WaitingForIDR() {
		t.Fatal("did not exit NEED_IDR after successful IDR decode")
	}
	if st := rcv.Stats(); st.IdrRecoveries != 1 || st.IdrRequests != 1 || st.FramesDropped != 3 {
		t.Fatalf("stats %+v", st)
	}
	// Decoder failure re-enters NEED_IDR and respects the 500ms throttle.
	lastNow = lastNow.Add(100 * time.Millisecond)
	rcv.OnDecodeResult(4, false, lastNow)
	if !rcv.WaitingForIDR() || len(idrReqs) != 2 {
		t.Fatalf("decode error should enter NEED_IDR without new req inside throttle: waiting=%v reqs=%d", rcv.WaitingForIDR(), len(idrReqs))
	}
	lastNow = lastNow.Add(500 * time.Millisecond)
	rcv.OnDecodeResult(4, false, lastNow)
	if len(idrReqs) != 3 || idrReqs[2] == idrReqs[1] {
		t.Fatalf("expected new request ID after throttle: %v", idrReqs)
	}
	// A newer complete frame drops an older incomplete one and triggers NEED_IDR.
	got = nil
	lastNow = lastNow.Add(2 * time.Second)
	rcv2 := newTestReceiver(func(f *Frame) { got = append(got, f) }, nil, nil)
	now2 := time.Unix(2000, 0)
	a, _ := BuildFramePackets(10, 1, false, makeFrame(r, 1332*3), 1, 12, 2, 3, 1)
	b, _ := BuildFramePackets(11, 2, true, makeFrame(r, 1332*3), 1, 12, 2, 3, 100)
	wa, wb := sealPackets(t, a), sealPackets(t, b)
	rcv2.HandlePacket(wa[0], now2) // frame 10 incomplete
	for _, w := range wb {         // frame 11 completes
		rcv2.HandlePacket(w, now2)
	}
	if len(got) != 1 || got[0].FrameID != 11 {
		t.Fatalf("frame 11 not emitted: %d", len(got))
	}
	if !rcv2.WaitingForIDR() || rcv2.Stats().FramesDropped != 1 {
		t.Fatalf("older incomplete frame not dropped/needIDR: %+v", rcv2.Stats())
	}
	// A newer non-IDR frame completing while waiting for IDR must be dropped.
	got = nil
	c, _ := BuildFramePackets(12, 3, false, makeFrame(r, 1332*3), 1, 12, 2, 3, 200)
	for _, w := range sealPackets(t, c) {
		rcv2.HandlePacket(w, now2)
	}
	if len(got) != 0 {
		t.Fatalf("non-IDR frame emitted while waiting for IDR: %d", len(got))
	}
	rcv2.OnDecodeResult(11, true, now2)
	if rcv2.WaitingForIDR() {
		t.Fatal("did not leave NEED_IDR after IDR decode success")
	}
}

var lastNow time.Time

func TestReceiverNoNackForDeadFrame(t *testing.T) {
	r := rand.New(rand.NewSource(9))
	var got []*Frame
	var nackBatches [][]uint64
	rcv := newTestReceiver(func(f *Frame) { got = append(got, f) },
		func(seqs []uint64) { nackBatches = append(nackBatches, append([]uint64(nil), seqs...)) }, nil)
	dl := time.Duration(protocol.DefaultFrameDeadlineMs) * time.Millisecond
	now := time.Unix(3000, 0)

	// Frame 1: only the first 5 packets arrive; it expires at the deadline.
	data1 := makeFrame(r, 1332*15)
	pkts1, _ := BuildFramePackets(1, 10, false, data1, 1, 12, 2, 3, 1)
	wires1 := sealPackets(t, pkts1)
	for i := 0; i < 5; i++ {
		rcv.HandlePacket(wires1[i], now)
	}
	lastSeq1 := pkts1[len(pkts1)-1].Header.PacketSeq
	rcv.Tick(now.Add(dl + time.Millisecond))
	if !rcv.WaitingForIDR() || rcv.Stats().FramesDropped != 1 {
		t.Fatalf("frame 1 not expired: %+v", rcv.Stats())
	}
	// Frame 2 arrives with a gap after frame 1's last seen seq. Those missing
	// seqs belong to the already-dead frame 1 and must not be NACKed (the
	// sender would retransmit packets of a frame nobody can use).
	data2 := makeFrame(r, 1332*3)
	pkts2, _ := BuildFramePackets(2, 20, false, data2, 1, 12, 2, 3, 100)
	for _, w := range sealPackets(t, pkts2) {
		rcv.HandlePacket(w, now.Add(dl+2*time.Millisecond))
	}
	rcv.Tick(now.Add(dl + 3*time.Millisecond))
	for _, batch := range nackBatches {
		for _, s := range batch {
			if s > pkts1[4].Header.PacketSeq && s <= lastSeq1 {
				t.Fatalf("NACKed seq %d of dead frame 1: %v", s, nackBatches)
			}
		}
	}
	// A live frame with a missing packet is still NACKed: frame 3 is an IDR
	// (emitted while waiting for IDR) and drops one data shard + both parities
	// of its only group.
	data3 := makeFrame(r, 1332*3)
	pkts3, _ := BuildFramePackets(3, 30, true, data3, 1, 12, 2, 3, 200)
	wires3 := sealPackets(t, pkts3)
	dropSeq := uint64(0)
	for i, p := range pkts3 {
		if p.Header.PktType == protocol.PktVideoData && p.Header.ShardIndex == 1 {
			dropSeq = p.Header.PacketSeq
			continue
		}
		if p.Header.PktType == protocol.PktFECParity {
			continue
		}
		rcv.HandlePacket(wires3[i], now.Add(dl+5*time.Millisecond))
	}
	rcv.Tick(now.Add(dl + 6*time.Millisecond))
	found := false
	for _, batch := range nackBatches {
		for _, s := range batch {
			if s == dropSeq {
				found = true
			}
		}
	}
	if !found {
		t.Fatalf("live frame's missing seq %d not NACKed: %v", dropSeq, nackBatches)
	}
}

func TestReceiverDefaultDeadlines(t *testing.T) {
	rcv := NewReceiver(ReceiverConfig{Key: testKey, Salt: testSalt})
	if rcv.cfg.FrameDeadline != protocol.DefaultFrameDeadlineMs*time.Millisecond {
		t.Fatalf("default frame deadline %v", rcv.cfg.FrameDeadline)
	}
	if rcv.cfg.FrameDeadline != 12*time.Millisecond || rcv.cfg.IDRFrameDeadline != 30*time.Millisecond || rcv.cfg.IDRThrottle != 200*time.Millisecond {
		t.Fatalf("defaults %+v", rcv.cfg)
	}
	// The deadline is clamped to MaxFrameDeadlineMs, which must stay above the
	// default and the P-frame pacing spread.
	clamped := NewReceiver(ReceiverConfig{Key: testKey, Salt: testSalt, FrameDeadline: time.Second})
	if clamped.cfg.FrameDeadline != protocol.MaxFrameDeadlineMs*time.Millisecond {
		t.Fatalf("clamped deadline %v", clamped.cfg.FrameDeadline)
	}
	if protocol.MaxFrameDeadlineMs < 2*protocol.DefaultPacingSpreadPMs {
		t.Fatalf("max deadline %d leaves too little jitter margin over pacing spread %d",
			protocol.MaxFrameDeadlineMs, protocol.DefaultPacingSpreadPMs)
	}
}

func TestReceiverAuthFailureAndEpoch(t *testing.T) {
	var got []*Frame
	rcv := newTestReceiver(func(f *Frame) { got = append(got, f) }, nil, nil)
	r := rand.New(rand.NewSource(5))
	data := makeFrame(r, 4000)
	pkts, _ := BuildFramePackets(1, 1, true, data, 7, 12, 2, 3, 1)
	wires := sealPackets(t, pkts)
	now := time.Now()
	// Wrong epoch packet is ignored silently.
	badEpoch, _ := crypto.Seal(testKey, testSalt, pkts[0].Header, pkts[0].Block)
	_ = badEpoch
	// Tampered packet fails auth.
	tampered := append([]byte(nil), wires[0]...)
	tampered[100] ^= 0xff
	rcv.HandlePacket(tampered, now)
	if rcv.Stats().AuthFailPkts != 1 {
		t.Fatalf("auth fail count %d", rcv.Stats().AuthFailPkts)
	}
	// Short packet ignored.
	rcv.HandlePacket(wires[0][:100], now)
	// Valid packets with wrong epoch config must be dropped before auth.
	rcvEpoch := NewReceiver(ReceiverConfig{Key: testKey, Salt: testSalt, Epoch: 8, OnFrame: func(f *Frame) { got = append(got, f) }})
	for _, w := range wires {
		rcvEpoch.HandlePacket(w, now)
	}
	if len(got) != 0 || rcvEpoch.Stats().AuthFailPkts != 0 {
		t.Fatal("wrong epoch packet processed")
	}
}

// TestLossyChannelSimulation runs 1000 frames through a 10% random loss
// channel with FEC, NACK retransmission and IDR requests. Every emitted frame
// must be byte-identical to an original frame (no partial/corrupt frames),
// and the pipeline must keep recovering and finish with clean output.
func TestLossyChannelSimulation(t *testing.T) {
	const (
		frames      = 1000
		lossProb    = 0.10
		retxLoss    = 0.10
		frameStep   = 16667 * time.Microsecond
		k, mP, mIDR = 12, 2, 3
	)
	rng := rand.New(rand.NewSource(2026))
	originals := make(map[uint32][]byte)
	var emitted []uint32
	var nackQueue [][]uint64
	var pendingRetx [][]byte
	var idrReqCount int
	var rcv *Receiver
	rcv = newTestReceiver(func(f *Frame) {
		emitted = append(emitted, f.FrameID)
		if orig, ok := originals[f.FrameID]; !ok || !bytes.Equal(orig, f.Data) {
			t.Fatalf("emitted frame %d does not match original", f.FrameID)
		}
	}, func(seqs []uint64) {
		nackQueue = append(nackQueue, seqs)
	}, func(id uint64) {
		idrReqCount++
	})
	ring := map[uint64][]byte{}
	seq := uint64(1)
	forceIDR := true
	handledIDRReqs := 0
	base := time.Unix(5000, 0)
	for i := 0; i < frames; i++ {
		frameID := uint32(i + 1)
		size := 2000 + rng.Intn(40000)
		data := make([]byte, size)
		rng.Read(data)
		originals[frameID] = data
		isIDR := forceIDR || i%120 == 0
		forceIDR = false
		pkts, err := BuildFramePackets(frameID, uint64(i)*16667, isIDR, data, 3, k, mP, mIDR, seq)
		if err != nil {
			t.Fatal(err)
		}
		seq += uint64(len(pkts))
		wires := sealPackets(t, pkts)
		for j, w := range wires {
			ring[pkts[j].Header.PacketSeq] = w
			if rng.Float64() >= lossProb {
				rcv.HandlePacket(w, base)
			}
		}
		// Advance through the frame deadline window in 1 ms ticks.
		for ms := 1; ms <= protocol.DefaultFrameDeadlineMs; ms++ {
			now := base.Add(time.Duration(ms) * time.Millisecond)
			// Deliver retransmissions scheduled on the previous tick.
			for _, w := range pendingRetx {
				if rng.Float64() >= retxLoss {
					rcv.HandlePacket(w, now)
				}
			}
			pendingRetx = pendingRetx[:0]
			rcv.Tick(now)
			for len(nackQueue) > 0 {
				batch := nackQueue[0]
				nackQueue = nackQueue[1:]
				for _, s := range batch {
					if w, ok := ring[s]; ok {
						pendingRetx = append(pendingRetx, w)
					}
				}
			}
			if idrReqCount > handledIDRReqs {
				forceIDR = true
				handledIDRReqs = idrReqCount
			}
		}
		// Decoder simulation: confirm the frame if it was emitted and decoded;
		// if the frame failed, a timeout already set NEED_IDR.
		rcv.OnDecodeResult(frameID, true, base.Add(8*time.Millisecond))
		// Trim the retransmission ring to the last 4096 sequences.
		if len(ring) > 4096 {
			for s := range ring {
				if s+4096 < seq {
					delete(ring, s)
				}
			}
		}
		base = base.Add(frameStep)
	}
	st := rcv.Stats()
	if len(emitted) == 0 {
		t.Fatal("no frames emitted")
	}
	if st.FecRecovered == 0 && st.NackSentPkts == 0 {
		t.Fatal("neither FEC nor NACK did any work under 10% loss")
	}
	if st.IdrRequests == 0 || st.IdrRecoveries == 0 {
		t.Fatalf("IDR recovery never exercised: %+v", st)
	}
	// Requests must be throttled: at most one per IDR throttle window of virtual time.
	maxReq := int((frames*frameStep)/(protocol.DefaultIDRThrottleMs*time.Millisecond)) + 2
	if int(st.IdrRequests) > maxReq {
		t.Fatalf("IDR requests not throttled: %d > %d", st.IdrRequests, maxReq)
	}
	// No frame may be emitted twice.
	seen := map[uint32]bool{}
	for _, id := range emitted {
		if seen[id] {
			t.Fatalf("frame %d emitted twice", id)
		}
		seen[id] = true
	}
	// After the lossy period, a clean channel must fully recover: force an IDR
	// and stream 30 more frames with zero loss; all 30 must be emitted.
	cleanStart := len(emitted)
	for i := 0; i < 30; i++ {
		frameID := uint32(frames + i + 1)
		data := make([]byte, 8000)
		rng.Read(data)
		originals[frameID] = data
		isIDR := i == 0
		pkts, _ := BuildFramePackets(frameID, 0, isIDR, data, 3, k, mP, mIDR, seq)
		seq += uint64(len(pkts))
		for _, w := range sealPackets(t, pkts) {
			rcv.HandlePacket(w, base)
		}
		rcv.OnDecodeResult(frameID, true, base.Add(2*time.Millisecond))
		rcv.Tick(base.Add(2 * time.Millisecond))
		base = base.Add(frameStep)
	}
	if gotClean := len(emitted) - cleanStart; gotClean != 30 {
		t.Fatalf("clean recovery emitted %d/30 frames (waiting=%v)", gotClean, rcv.WaitingForIDR())
	}
	t.Logf("lossy sim: emitted=%d/%d dropped=%d fecRecovered=%d nackPkts=%d nackBatches=%d idrReqs=%d idrRecoveries=%d dup=%d",
		len(emitted)-30, frames, st.FramesDropped, st.FecRecovered, st.NackSentPkts, st.NackBatches, st.IdrRequests, st.IdrRecoveries, st.DuplicateOrRetxPkts)
}

func TestPacerDelays(t *testing.T) {
	p := NewPacer(60_000_000)
	now := time.Unix(0, 0)
	d := p.Delays(now, 100)
	if len(d) != 100 || d[0] != 0 {
		t.Fatal("bad delays")
	}
	if d[99] > p.MaxSpreadP {
		t.Fatalf("burst spread %v exceeds %v", d[99], p.MaxSpreadP)
	}
	for i := 1; i < len(d); i++ {
		if d[i] <= d[i-1] {
			t.Fatal("delays not increasing")
		}
	}
	// Single packet has zero delay.
	if d1 := p.Delays(now, 1); len(d1) != 1 || d1[0] != 0 {
		t.Fatal("single packet delay")
	}
	if d0 := p.Delays(now, 0); d0 != nil {
		t.Fatal("zero packets should return nil")
	}
	// A slow smoothed rate raises the allowed rate, not lowers it.
	p2 := NewPacer(10_000_000)
	p2.SmoothedBps = 200_000_000
	if p2.rateBps() < 200_000_000*1.25-1 {
		t.Fatalf("smoothed rate not applied: %f", p2.rateBps())
	}
	// Small frames are paced at the token-bucket rate, not the spread cap.
	small := p.Delays(now, 10)
	rate := 60_000_000 * 1.3 / 8.0
	natural := time.Duration(float64(protocol.PacketSize) / rate * float64(time.Second))
	if small[1] < natural-time.Microsecond || small[1] > natural+time.Microsecond {
		t.Fatalf("small frame interval %v want ~%v", small[1], natural)
	}
	// A large IDR frame spreads over the larger IDR cap and is not compressed
	// into a sub-millisecond gigabit burst.
	idr := p.DelaysFor(now, 400, true)
	if idr[399] > p.MaxSpreadIDR || idr[399] < p.MaxSpreadIDR/2 {
		t.Fatalf("IDR spread %v out of range (cap %v)", idr[399], p.MaxSpreadIDR)
	}
	if p.MaxSpreadIDR > 16*time.Millisecond || p.MaxSpreadP > 12*time.Millisecond {
		t.Fatal("spread caps must stay below the 16.7ms frame interval")
	}
}
