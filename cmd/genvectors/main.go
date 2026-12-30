// Command genvectors regenerates testdata/protocol_vectors.json, the golden
// cross-language test vectors shared by Go tests and the Swift XCTest target.
package main

import (
	"crypto/ecdh"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"

	"lancast/internal/crypto"
	"lancast/internal/fec"
	"lancast/internal/protocol"
	"lancast/internal/stream"
)

type rng struct{ state uint64 }

func (r *rng) next() byte {
	r.state = r.state*6364136223846793005 + 1442695040888963407
	return byte(r.state >> 33)
}
func (r *rng) bytes(n int) []byte {
	b := make([]byte, n)
	for i := range b {
		b[i] = r.next()
	}
	return b
}

func hx(b []byte) string { return hex.EncodeToString(b) }
func sha(b []byte) string {
	s := sha256.Sum256(b)
	return hex.EncodeToString(s[:])
}

type headerVec struct {
	Name string `json:"name"`
	Hex  string `json:"hex"`
}

type fecCase struct {
	Name        string   `json:"name"`
	K           int      `json:"k"`
	M           int      `json:"m"`
	KAct        int      `json:"kAct"`
	ShardSize   int      `json:"shardSize"`
	Data        []string `json:"data"`
	Parity      []string `json:"parity"`
	Erase       []int    `json:"erase"`
	Recovered   []string `json:"recovered"`
	RecoveredPos []int   `json:"recoveredPos"`
}

type cryptoVec struct {
	PrivA       string `json:"privA"`
	PubA        string `json:"pubA"`
	PrivB       string `json:"privB"`
	PubB        string `json:"pubB"`
	NonceA      string `json:"nonceA"`
	NonceB      string `json:"nonceB"`
	Shared      string `json:"shared"`
	Master      string `json:"master"`
	KS2R        string `json:"kS2R"`
	KR2S        string `json:"kR2S"`
	SaltS2R     string `json:"saltS2R"`
	SaltR2S     string `json:"saltR2S"`
	SAS         string `json:"sas"`
	PINKey      string `json:"pinKey"`
	Transcript  string `json:"transcript"`
	Pin         string `json:"pin"`
	PinAuth     string `json:"pinAuth"`
	HeaderHex   string `json:"headerHex"`
	BlockHex    string `json:"blockHex"`
	PacketHex   string `json:"packetHex"`
	NonceHex    string `json:"nonceHex"`
	PacketSeq   uint64 `json:"packetSeq"`
}

func main() {
	out := map[string]any{}

	// --- Header vectors ---
	var headers []headerVec
	samples := []protocol.Header{
		{Version: 1, PktType: protocol.PktVideoData, Flags: protocol.FlagIsIDR | protocol.FlagEndOfFrame, Epoch: 0x01020304, PacketSeq: 1, FrameID: 7, PayloadLen: 1336, FECGroup: 0, ShardIndex: 0, FECK: 12, FECM: 3, TotalDataShards: 1, PTSUs: 123456789},
		{Version: 1, PktType: protocol.PktFECParity, Flags: protocol.FlagIsIDR, Epoch: 0xa1b2c3d4, PacketSeq: 0x0102030405060708, FrameID: 0x11223344, PayloadLen: 1336, FECGroup: 5, ShardIndex: 15, FECK: 12, FECM: 2, TotalDataShards: 100, PTSUs: 0x0000000123456789},
		{Version: 1, PktType: protocol.PktNACK, Epoch: 1, PacketSeq: 42, FrameID: 0, PayloadLen: 1336, PTSUs: 999},
		{Version: 1, PktType: protocol.PktIDRReq, Epoch: 2, PacketSeq: 43, FrameID: 3, PayloadLen: 1336, PTSUs: 1000},
	}
	for i, h := range samples {
		enc := h.Encode()
		headers = append(headers, headerVec{Name: fmt.Sprintf("header-%d", i), Hex: hx(enc[:])})
	}
	out["headers"] = headers

	// --- Block layout vectors ---
	blk1, _ := protocol.PutBlock([]byte("hello lancast"))
	blk2, _ := protocol.PutBlock([]byte{})
	out["blocks"] = []map[string]any{
		{"name": "text", "dataHex": hx([]byte("hello lancast")), "blockHex": hx(blk1[:])},
		{"name": "empty", "dataHex": "", "blockHex": hx(blk2[:])},
	}
	out["nack"] = map[string]any{"seqs": []uint64{5, 9, 0x0102030405060708}, "hex": hx(protocol.EncodeNACK([]uint64{5, 9, 0x0102030405060708}))}
	out["controlFrame"] = map[string]any{
		"msgType": protocol.MsgPing,
		"payload": `{"t0Us":123}`,
		"hex":     func() string { f, _ := protocol.EncodeControlFrame(protocol.MsgPing, []byte(`{"t0Us":123}`)); return hx(f) }(),
	}

	// --- FEC vectors ---
	var fecs []fecCase
	mkFEC := func(name string, k, m, kAct int, seed uint64) fecCase {
		r := &rng{state: seed}
		data := make([][]byte, kAct)
		for j := 0; j < kAct; j++ {
			data[j] = r.bytes(protocol.ShardSize)
		}
		gen, err := fec.NewGenerator(k, m)
		if err != nil {
			panic(err)
		}
		par := gen.EncodeGroup(data, protocol.ShardSize)
		fc := fecCase{Name: name, K: k, M: m, KAct: kAct, ShardSize: protocol.ShardSize}
		for _, d := range data {
			fc.Data = append(fc.Data, hx(d))
		}
		for _, p := range par {
			fc.Parity = append(fc.Parity, hx(p))
		}
		// Recovery cases: erase some data shards (and optionally one parity).
		cases := [][]int{}
		if kAct >= 3 {
			cases = append(cases, []int{0}, []int{1, kAct - 1}, []int{0, 1, 2})
		}
		for _, erase := range cases {
			if len(erase) > m {
				continue
			}
			shards := map[int][]byte{}
			erased := map[int]bool{}
			for _, e := range erase {
				erased[e] = true
			}
			for j := 0; j < kAct; j++ {
				if !erased[j] {
					shards[j] = data[j]
				}
			}
			for p := 0; p < len(erase); p++ {
				shards[kAct+p] = par[p]
			}
			rec, err := gen.Recover(kAct, m, shards, protocol.ShardSize)
			if err != nil {
				panic(err)
			}
			// Verify recovery matches originals.
			for _, e := range erase {
				if hx(rec[e]) != hx(data[e]) {
					panic("recovery mismatch")
				}
			}
			fc.Erase = erase
			fc.RecoveredPos = erase
			fc.Recovered = nil
			for _, e := range erase {
				fc.Recovered = append(fc.Recovered, hx(rec[e]))
			}
			_ = rec
		}
		return fc
	}
	fecs = append(fecs,
		mkFEC("K12-M2-P", 12, 2, 12, 0x1234),
		mkFEC("K12-M3-IDR", 12, 3, 12, 0x5678),
		mkFEC("K12-M2-short-kAct4", 12, 2, 4, 0x9abc),
		mkFEC("K4-M2-tiny", 4, 2, 4, 0xdef0),
	)
	out["fec"] = fecs

	// --- Crypto vectors ---
	privABytes := (&rng{state: 0x1111}).bytes(32)
	privBBytes := (&rng{state: 0x2222}).bytes(32)
	curve := ecdh.X25519()
	privA, err := curve.NewPrivateKey(privABytes)
	if err != nil {
		panic(err)
	}
	privB, err := curve.NewPrivateKey(privBBytes)
	if err != nil {
		panic(err)
	}
	shared, err := privA.ECDH(privB.PublicKey())
	if err != nil {
		panic(err)
	}
	nonceA := (&rng{state: 0x3333}).bytes(32)
	nonceB := (&rng{state: 0x4444}).bytes(32)
	keys, err := crypto.DeriveSession(shared, nonceA, nonceB, privA.PublicKey().Bytes(), privB.PublicKey().Bytes())
	if err != nil {
		panic(err)
	}
	sampleHdr := protocol.Header{
		Version: 1, PktType: protocol.PktVideoData, Flags: protocol.FlagIsIDR, Epoch: 0x01020304,
		PacketSeq: 0x000000000000002a, FrameID: 1, PayloadLen: protocol.ShardSize,
		FECGroup: 0, ShardIndex: 0, FECK: 12, FECM: 3, TotalDataShards: 1, PTSUs: 987654321,
	}
	payload := (&rng{state: 0x5555}).bytes(1332)
	blk, _ := protocol.PutBlock(payload)
	pkt, err := crypto.Seal(keys.K_S2R, keys.SaltS2R, sampleHdr, blk)
	if err != nil {
		panic(err)
	}
	nonce := crypto.MakeNonce(keys.SaltS2R, sampleHdr.PacketSeq)
	cv := cryptoVec{
		PrivA: hx(privA.Bytes()), PubA: hx(privA.PublicKey().Bytes()),
		PrivB: hx(privB.Bytes()), PubB: hx(privB.PublicKey().Bytes()),
		NonceA: hx(nonceA), NonceB: hx(nonceB), Shared: hx(shared),
		Master: hx(keys.Master[:]), KS2R: hx(keys.K_S2R[:]), KR2S: hx(keys.K_R2S[:]),
		SaltS2R: hx(keys.SaltS2R[:]), SaltR2S: hx(keys.SaltR2S[:]),
		SAS: hx(keys.SAS[:]), PINKey: hx(keys.PINKey[:]), Transcript: hx(keys.Transcript[:]),
		Pin: "482916", PinAuth: keys.PinAuth(),
		HeaderHex: hx(func() []byte { h := sampleHdr.Encode(); return h[:] }()),
		BlockHex:  hx(blk[:]), PacketHex: hx(pkt[:]), NonceHex: hx(nonce[:]), PacketSeq: sampleHdr.PacketSeq,
	}
	out["crypto"] = cv

	// --- Frame packetization vector ---
	frame := (&rng{state: 0x7777}).bytes(3000)
	pkts, err := stream.BuildFramePackets(9, 555555, true, frame, 0x01020304, 4, 2, 3, 100)
	if err != nil {
		panic(err)
	}
	var order []map[string]any
	for _, p := range pkts {
		order = append(order, map[string]any{"seq": p.Header.PacketSeq, "type": p.Header.PktType, "group": p.Header.FECGroup, "shard": p.Header.ShardIndex, "flags": p.Header.Flags})
	}
	out["frame"] = map[string]any{
		"annexBHex": hx(frame), "frameID": 9, "ptsUs": 555555, "isIDR": true, "epoch": 0x01020304,
		"k": 4, "mP": 2, "mIDR": 3, "seqStart": 100, "totalDataShards": 3, "packetCount": len(pkts),
		"order": order, "firstBlockHex": hx(pkts[0].Block[:]), "firstHeaderHex": hx(func() []byte { h := pkts[0].Header.Encode(); return h[:] }()),
		"firstSeq": pkts[0].Header.PacketSeq, "lastSeq": pkts[len(pkts)-1].Header.PacketSeq,
	}

	// --- Scale vectors ---
	out["scale"] = []map[string]any{
		{"srcW": 3420, "srcH": 2214, "dstW": 3840, "dstH": 2160, "x": 251, "y": 0, "w": 3337, "h": 2160},
		{"srcW": 2560, "srcH": 1664, "dstW": 3840, "dstH": 2160, "x": 258, "y": 0, "w": 3323, "h": 2160},
		{"srcW": 3840, "srcH": 2160, "dstW": 3840, "dstH": 2160, "x": 0, "y": 0, "w": 3840, "h": 2160},
	}

	js, err := json.MarshalIndent(out, "", " ")
	if err != nil {
		panic(err)
	}
	path := filepath.Join("testdata", "protocol_vectors.json")
	if err := os.MkdirAll("testdata", 0o755); err != nil {
		panic(err)
	}
	if err := os.WriteFile(path, append(js, '\n'), 0o644); err != nil {
		panic(err)
	}
	fmt.Printf("wrote %s (%d bytes)\n", path, len(js))
}
