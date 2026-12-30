package protocol

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestHeaderRoundTripAndLayout(t *testing.T) {
	h := Header{
		Version: Version, PktType: PktVideoData, Flags: FlagIsIDR | FlagEndOfFrame,
		Epoch: 0x01020304, PacketSeq: 0x0102030405060708, FrameID: 0x0a0b0c0d,
		PayloadLen: ShardSize, FECGroup: 2, ShardIndex: 5, FECK: 12, FECM: 2,
		TotalDataShards: 30, PTSUs: 0x1122334455667788,
	}
	b := h.Encode()
	// Spot-check the exact byte offsets from DESIGN.md §4.
	if string(b[0:4]) != "LCST" || b[4] != 1 || b[5] != 1 {
		t.Fatalf("prefix: % x", b[:6])
	}
	if !bytes.Equal(b[6:8], []byte{0x00, 0x03}) {
		t.Fatalf("flags: %x", b[6:8])
	}
	if !bytes.Equal(b[8:12], []byte{1, 2, 3, 4}) {
		t.Fatalf("epoch: %x", b[8:12])
	}
	if !bytes.Equal(b[12:20], []byte{1, 2, 3, 4, 5, 6, 7, 8}) {
		t.Fatalf("seq: %x", b[12:20])
	}
	if !bytes.Equal(b[20:24], []byte{0x0a, 0x0b, 0x0c, 0x0d}) {
		t.Fatalf("frameID: %x", b[20:24])
	}
	if !bytes.Equal(b[24:26], []byte{0x05, 0x38}) { // 1336
		t.Fatalf("payloadLen: %x", b[24:26])
	}
	if b[26] != 2 || b[27] != 5 || b[28] != 12 || b[29] != 2 {
		t.Fatalf("fec fields: % x", b[26:30])
	}
	if !bytes.Equal(b[30:32], []byte{0x00, 30}) {
		t.Fatalf("totalDataShards: %x", b[30:32])
	}
	if !bytes.Equal(b[32:40], []byte{0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88}) {
		t.Fatalf("pts: %x", b[32:40])
	}
	got, err := DecodeHeader(b[:])
	if err != nil {
		t.Fatal(err)
	}
	if got != h {
		t.Fatalf("roundtrip mismatch: %+v != %+v", got, h)
	}
	if !got.IsIDR() || !got.EndOfFrame() {
		t.Fatal("flags decode")
	}
	if got.GlobalDataPos() != 2*12+5 {
		t.Fatalf("pos = %d", got.GlobalDataPos())
	}
	if got.GroupDataShards() != 6 || got.NumGroups() != 3 {
		t.Fatalf("group math: k_g=%d groups=%d", got.GroupDataShards(), got.NumGroups())
	}
	// Bad magic / short / version.
	if _, err := DecodeHeader([]byte("XXXX")); err == nil {
		t.Fatal("accepted bad magic")
	}
	bad := b
	bad[4] = 2
	if _, err := DecodeHeader(bad[:]); err == nil {
		t.Fatal("accepted bad version")
	}
	if _, err := DecodeHeader(b[:39]); err == nil {
		t.Fatal("accepted short header")
	}
}

func TestHeaderGoldenVectors(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "testdata", "protocol_vectors.json"))
	if err != nil {
		t.Fatal(err)
	}
	var v struct {
		Headers []struct {
			Name string `json:"name"`
			Hex  string `json:"hex"`
		} `json:"headers"`
		Blocks []struct {
			Name     string `json:"name"`
			DataHex  string `json:"dataHex"`
			BlockHex string `json:"blockHex"`
		} `json:"blocks"`
		NACK struct {
			Seqs []uint64 `json:"seqs"`
			Hex  string   `json:"hex"`
		} `json:"nack"`
		ControlFrame struct {
			MsgType byte   `json:"msgType"`
			Payload string `json:"payload"`
			Hex     string `json:"hex"`
		} `json:"controlFrame"`
	}
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	for _, hv := range v.Headers {
		b, _ := hex.DecodeString(hv.Hex)
		if len(b) != HeaderSize {
			t.Fatalf("%s: len %d", hv.Name, len(b))
		}
		h, err := DecodeHeader(b)
		if err != nil {
			t.Fatalf("%s: %v", hv.Name, err)
		}
		re := h.Encode()
		if hex.EncodeToString(re[:]) != hv.Hex {
			t.Fatalf("%s: re-encode mismatch", hv.Name)
		}
	}
	for _, bv := range v.Blocks {
		data, _ := hex.DecodeString(bv.DataHex)
		blk, err := PutBlock(data)
		if err != nil {
			t.Fatal(err)
		}
		if hex.EncodeToString(blk[:]) != bv.BlockHex {
			t.Fatalf("%s: block mismatch", bv.Name)
		}
		got, err := BlockData(blk[:])
		if err != nil || !bytes.Equal(got, data) {
			t.Fatalf("%s: BlockData mismatch", bv.Name)
		}
	}
	if hex.EncodeToString(EncodeNACK(v.NACK.Seqs)) != v.NACK.Hex {
		t.Fatal("nack mismatch")
	}
	if got := DecodeNACK(mustHex(t, v.NACK.Hex)); len(got) != len(v.NACK.Seqs) || got[2] != v.NACK.Seqs[2] {
		t.Fatal("nack decode mismatch")
	}
	frame, err := EncodeControlFrame(v.ControlFrame.MsgType, []byte(v.ControlFrame.Payload))
	if err != nil {
		t.Fatal(err)
	}
	if hex.EncodeToString(frame) != v.ControlFrame.Hex {
		t.Fatal("control frame mismatch")
	}
}

func mustHex(t *testing.T, s string) []byte {
	t.Helper()
	b, err := hex.DecodeString(s)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func TestBlockBounds(t *testing.T) {
	if _, err := PutBlock(make([]byte, ShardPayload+1)); err == nil {
		t.Fatal("accepted oversized block")
	}
	blk, err := PutBlock(make([]byte, ShardPayload))
	if err != nil {
		t.Fatal(err)
	}
	got, err := BlockData(blk[:])
	if err != nil || len(got) != ShardPayload {
		t.Fatal("max block roundtrip failed")
	}
	// Invalid validLen must be rejected.
	blk[0], blk[1] = 0x05, 0x35 // 1333
	if _, err := BlockData(blk[:]); err == nil {
		t.Fatal("accepted validLen 1333")
	}
}

func TestControlFrameReadWrite(t *testing.T) {
	var buf bytes.Buffer
	msgs := []struct {
		typ byte
		v   any
	}{
		{MsgPing, PingMsg{T0Us: 123456789}},
		{MsgPong, PongMsg{T0Us: 1, T1Us: 2, T2Us: 3}},
		{MsgIDRReq, IDRReqMsg{RequestID: 7}},
		{MsgHello, Hello{Version: 1, DeviceName: "测试 Mac", Codecs: []string{"hevc", "h264"}, NonceA: "AAAA", PubKey: "BBBB"}},
	}
	for _, m := range msgs {
		f, err := EncodeControlJSON(m.typ, m.v)
		if err != nil {
			t.Fatal(err)
		}
		buf.Write(f)
	}
	for _, m := range msgs {
		typ, payload, err := ReadControlFrame(&buf)
		if err != nil {
			t.Fatal(err)
		}
		if typ != m.typ {
			t.Fatalf("type %d != %d", typ, m.typ)
		}
		var js map[string]any
		if err := json.Unmarshal(payload, &js); err != nil {
			t.Fatalf("payload not json: %v", err)
		}
	}
	// Oversized frame must be rejected.
	if _, err := EncodeControlFrame(MsgStats, make([]byte, MaxControlFrame)); err == nil {
		t.Fatal("accepted oversized control frame")
	}
	// Invalid length prefix.
	if _, _, err := ReadControlFrame(bytes.NewReader([]byte{0xff, 0xff, 0xff, 0xff, 1})); err == nil {
		t.Fatal("accepted invalid length")
	}
	// Truncated frame.
	if _, _, err := ReadControlFrame(bytes.NewReader([]byte{0, 0, 0, 10, 1, '{'})); err == nil {
		t.Fatal("accepted truncated frame")
	}
	// DecodeControlFrame partial input.
	f, _ := EncodeControlFrame(MsgGoodbye, []byte(`{"reason":"bye"}`))
	typ, payload, consumed, err := DecodeControlFrame(append(f, 0xaa, 0xbb))
	if err != nil || typ != MsgGoodbye || consumed != len(f) || !strings.Contains(string(payload), "bye") {
		t.Fatalf("DecodeControlFrame: %v %d %d %q", err, typ, consumed, payload)
	}
}

func TestDiscoveryRoundTrip(t *testing.T) {
	b := Beacon{
		DeviceID: "dev-1", Name: "win-ai", Fingerprint: "abc", Role: "receiver",
		TCPPort: DefaultControlPort, UDPPort: DefaultMediaPort,
		Displays: []DisplayInfo{{ID: 1, Name: "AOC2710", Width: 3840, Height: 2160}},
		Version:  "1.0",
	}
	pkt, err := EncodeDiscovery(DiscoveryBeacon, b)
	if err != nil {
		t.Fatal(err)
	}
	if string(pkt[0:4]) != "LCST" || pkt[4] != Version || pkt[5] != DiscoveryBeacon {
		t.Fatal("discovery header")
	}
	typ, got, err := DecodeDiscovery(pkt)
	if err != nil || typ != DiscoveryBeacon || got.Name != "win-ai" || len(got.Displays) != 1 {
		t.Fatalf("discovery decode: %v %+v", err, got)
	}
	if _, _, err := DecodeDiscovery([]byte("NOPE\x01\x02{}")); err == nil {
		t.Fatal("accepted bad discovery magic")
	}
}
