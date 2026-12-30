package crypto

import (
	"bytes"
	"crypto/ecdh"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"lancast/internal/protocol"
)

type cryptoVector struct {
	PrivA      string `json:"privA"`
	PubA       string `json:"pubA"`
	PrivB      string `json:"privB"`
	PubB       string `json:"pubB"`
	NonceA     string `json:"nonceA"`
	NonceB     string `json:"nonceB"`
	Shared     string `json:"shared"`
	Master     string `json:"master"`
	KS2R       string `json:"kS2R"`
	KR2S       string `json:"kR2S"`
	SaltS2R    string `json:"saltS2R"`
	SaltR2S    string `json:"saltR2S"`
	SAS        string `json:"sas"`
	PINKey     string `json:"pinKey"`
	Transcript string `json:"transcript"`
	Pin        string `json:"pin"`
	PinAuth    string `json:"pinAuth"`
	HeaderHex  string `json:"headerHex"`
	BlockHex   string `json:"blockHex"`
	PacketHex  string `json:"packetHex"`
	NonceHex   string `json:"nonceHex"`
	PacketSeq  uint64 `json:"packetSeq"`
}

func loadCryptoVector(t *testing.T) cryptoVector {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "..", "testdata", "protocol_vectors.json"))
	if err != nil {
		t.Fatal(err)
	}
	var all struct {
		Crypto cryptoVector `json:"crypto"`
	}
	if err := json.Unmarshal(raw, &all); err != nil {
		t.Fatal(err)
	}
	return all.Crypto
}

func mustHex(t *testing.T, s string) []byte {
	t.Helper()
	b, err := hex.DecodeString(s)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func TestGoldenCryptoVectors(t *testing.T) {
	v := loadCryptoVector(t)
	curve := ecdh.X25519()
	privA, err := curve.NewPrivateKey(mustHex(t, v.PrivA))
	if err != nil {
		t.Fatal(err)
	}
	privB, err := curve.NewPrivateKey(mustHex(t, v.PrivB))
	if err != nil {
		t.Fatal(err)
	}
	if hex.EncodeToString(privA.PublicKey().Bytes()) != v.PubA || hex.EncodeToString(privB.PublicKey().Bytes()) != v.PubB {
		t.Fatal("public key mismatch")
	}
	sharedA, err := X25519Shared(privA, mustHex(t, v.PubB))
	if err != nil {
		t.Fatal(err)
	}
	sharedB, err := X25519Shared(privB, mustHex(t, v.PubA))
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(sharedA, sharedB) || hex.EncodeToString(sharedA) != v.Shared {
		t.Fatal("shared secret mismatch")
	}
	k, err := DeriveSession(sharedA, mustHex(t, v.NonceA), mustHex(t, v.NonceB), privA.PublicKey().Bytes(), privB.PublicKey().Bytes())
	if err != nil {
		t.Fatal(err)
	}
	checks := map[string]string{
		"master":     hex.EncodeToString(k.Master[:]),
		"kS2R":       hex.EncodeToString(k.K_S2R[:]),
		"kR2S":       hex.EncodeToString(k.K_R2S[:]),
		"saltS2R":    hex.EncodeToString(k.SaltS2R[:]),
		"saltR2S":    hex.EncodeToString(k.SaltR2S[:]),
		"sas":        hex.EncodeToString(k.SAS[:]),
		"pinKey":     hex.EncodeToString(k.PINKey[:]),
		"transcript": hex.EncodeToString(k.Transcript[:]),
		"pinAuth":    k.PinAuth(),
	}
	for name, got := range checks {
		var want string
		switch name {
		case "master":
			want = v.Master
		case "kS2R":
			want = v.KS2R
		case "kR2S":
			want = v.KR2S
		case "saltS2R":
			want = v.SaltS2R
		case "saltR2S":
			want = v.SaltR2S
		case "sas":
			want = v.SAS
		case "pinKey":
			want = v.PINKey
		case "transcript":
			want = v.Transcript
		case "pinAuth":
			want = v.PinAuth
		}
		if got != want {
			t.Fatalf("%s mismatch:\n got %s\nwant %s", name, got, want)
		}
	}
	if !k.VerifyPinAuth(v.PinAuth) {
		t.Fatal("VerifyPinAuth failed")
	}
	if k.VerifyPinAuth(v.PinAuth[:len(v.PinAuth)-1] + "0") {
		t.Fatal("VerifyPinAuth accepted wrong mac")
	}

	// Re-seal the sample packet and compare byte-for-byte.
	hdrBytes := mustHex(t, v.HeaderHex)
	hdr, err := protocol.DecodeHeader(hdrBytes)
	if err != nil {
		t.Fatal(err)
	}
	var block [protocol.ShardSize]byte
	copy(block[:], mustHex(t, v.BlockHex))
	pkt, err := Seal(k.K_S2R, k.SaltS2R, hdr, block)
	if err != nil {
		t.Fatal(err)
	}
	if hex.EncodeToString(pkt[:]) != v.PacketHex {
		t.Fatal("sealed packet mismatch")
	}
	nonce := MakeNonce(k.SaltS2R, hdr.PacketSeq)
	if hex.EncodeToString(nonce[:]) != v.NonceHex {
		t.Fatal("nonce mismatch")
	}
	// Open and verify.
	gotHdr, gotBlock, err := Open(k.K_S2R, k.SaltS2R, pkt[:])
	if err != nil {
		t.Fatal(err)
	}
	if gotHdr != hdr || gotBlock != block {
		t.Fatal("open roundtrip mismatch")
	}
	// Tampering with any byte must fail authentication.
	for _, off := range []int{6, 12, 39, 40, 500, protocol.PacketSize - 1} {
		bad := append([]byte(nil), pkt[:]...)
		bad[off] ^= 0x01
		if _, _, err := Open(k.K_S2R, k.SaltS2R, bad); err == nil {
			t.Fatalf("tampered byte %d accepted", off)
		}
	}
	// Wrong key must fail.
	if _, _, err := Open(k.K_R2S, k.SaltS2R, pkt[:]); err == nil {
		t.Fatal("wrong key accepted")
	}
	// Wrong salt must fail.
	badSalt := k.SaltS2R
	badSalt[0] ^= 0xff
	if _, _, err := Open(k.K_S2R, badSalt, pkt[:]); err == nil {
		t.Fatal("wrong salt accepted")
	}
}

func TestNonceUniquenessAndRetransmitStability(t *testing.T) {
	key := [16]byte{1, 2, 3}
	salt := [4]byte{9, 8, 7, 6}
	var blk [protocol.ShardSize]byte
	blk[0] = 0x05
	seen := map[[12]byte]bool{}
	for seq := uint64(1); seq <= 5000; seq++ {
		n := MakeNonce(salt, seq)
		if seen[n] {
			t.Fatalf("nonce reuse at %d", seq)
		}
		seen[n] = true
	}
	// Retransmission resends cached ciphertext verbatim: sealing the same
	// header/block twice yields identical bytes (same nonce, same AAD).
	h := protocol.Header{Version: 1, PktType: protocol.PktVideoData, Epoch: 7, PacketSeq: 1234, FrameID: 5, PayloadLen: protocol.ShardSize, FECK: 12, TotalDataShards: 1, PTSUs: 55}
	p1, err := Seal(key, salt, h, blk)
	if err != nil {
		t.Fatal(err)
	}
	p2, err := Seal(key, salt, h, blk)
	if err != nil {
		t.Fatal(err)
	}
	if p1 != p2 {
		t.Fatal("re-sealed packet differs")
	}
	// A different seq must produce a different ciphertext and nonce.
	h.PacketSeq = 1235
	p3, _ := Seal(key, salt, h, blk)
	if bytes.Equal(p1[40:], p3[40:]) {
		t.Fatal("ciphertext reused across seq")
	}
}

func TestRandomPIN(t *testing.T) {
	seen := map[string]bool{}
	for i := 0; i < 200; i++ {
		pin, err := RandomPIN()
		if err != nil {
			t.Fatal(err)
		}
		if len(pin) != 6 {
			t.Fatalf("pin length %d", len(pin))
		}
		for _, c := range pin {
			if c < '0' || c > '9' {
				t.Fatalf("bad pin %q", pin)
			}
		}
		seen[pin] = true
	}
	if len(seen) < 50 {
		t.Fatal("pin generator not random enough")
	}
}
