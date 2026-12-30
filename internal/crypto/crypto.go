// Package crypto implements LanCast's key agreement and media encryption:
// X25519 ECDH, HKDF-SHA256 key schedule, AES-128-GCM packet sealing with
// nonce = 4B saltPrefix || 8B packetSeq and AAD = 40B header, plus the 6-digit
// PIN proof (HMAC-SHA256 bound to the ECDH session transcript).
package crypto

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"

	"lancast/internal/protocol"
)

// HKDFExtract implements RFC 5869 HKDF-Extract with SHA-256.
func HKDFExtract(salt, ikm []byte) []byte {
	if len(salt) == 0 {
		salt = make([]byte, sha256.Size)
	}
	mac := hmac.New(sha256.New, salt)
	mac.Write(ikm)
	return mac.Sum(nil)
}

// HKDFExpand implements RFC 5869 HKDF-Expand with SHA-256.
func HKDFExpand(prk, info []byte, length int) []byte {
	if length <= 0 || length > 255*sha256.Size {
		return nil
	}
	var out, t []byte
	for counter := byte(1); len(out) < length; counter++ {
		mac := hmac.New(sha256.New, prk)
		mac.Write(t)
		mac.Write(info)
		mac.Write([]byte{counter})
		t = mac.Sum(nil)
		out = append(out, t...)
	}
	return out[:length]
}

// HKDF runs extract-then-expand with the given salt and info.
func HKDF(ikm, salt, info []byte, length int) []byte {
	return HKDFExpand(HKDFExtract(salt, ikm), info, length)
}

// GenerateX25519 creates a random X25519 private key.
func GenerateX25519() (*ecdh.PrivateKey, error) {
	return ecdh.X25519().GenerateKey(rand.Reader)
}

// X25519Shared computes the shared secret between a private key and a peer's
// raw 32-byte public key.
func X25519Shared(priv *ecdh.PrivateKey, peerPub []byte) ([]byte, error) {
	pub, err := ecdh.X25519().NewPublicKey(peerPub)
	if err != nil {
		return nil, err
	}
	return priv.ECDH(pub)
}

// Fingerprint returns the lowercase hex SHA-256 of a public key.
func Fingerprint(pub []byte) string {
	sum := sha256.Sum256(pub)
	return hex.EncodeToString(sum[:])
}

// SessionKeys holds all symmetric material derived from one ECDH handshake.
type SessionKeys struct {
	Master   [32]byte
	K_S2R    [16]byte // sender -> receiver media key
	K_R2S    [16]byte // receiver -> sender feedback key
	SaltS2R  [4]byte
	SaltR2S  [4]byte
	SAS      [32]byte
	PINKey   [32]byte // HMAC key for the PIN proof
	Transcript [32]byte
}

// DeriveSession derives the LanCast v1 key schedule.
//
//	okm    = HKDF(ikm=shared, salt=nonceA||nonceB, info="lancast-v1", L=64)
//	master = okm[0:32]
//	K_<dir>    = HKDF(ikm=master, salt=nil, info="lancast-v1-key-<dir>", L=16)
//	salt_<dir> = HKDF(ikm=master, salt=nil, info="lancast-v1-salt-<dir>", L=4)
//	sas        = HKDF(ikm=shared, salt=nonceA||nonceB, info="lancast-v1-sas", L=32)
//	pinKey     = HKDF(ikm=sas, salt=nil, info="lancast-v1-pin-auth", L=32)
//	transcript = SHA256(nonceA || nonceB || pubA || pubB)
func DeriveSession(shared, nonceA, nonceB, pubA, pubB []byte) (*SessionKeys, error) {
	if len(shared) != 32 || len(nonceA) != 32 || len(nonceB) != 32 {
		return nil, errors.New("crypto: invalid key material length")
	}
	nonces := append(append([]byte(nil), nonceA...), nonceB...)
	okm := HKDF(shared, nonces, []byte("lancast-v1"), 64)
	k := &SessionKeys{}
	copy(k.Master[:], okm[:32])
	kS2R := HKDF(k.Master[:], nil, []byte("lancast-v1-key-s2r"), 16)
	kR2S := HKDF(k.Master[:], nil, []byte("lancast-v1-key-r2s"), 16)
	sS2R := HKDF(k.Master[:], nil, []byte("lancast-v1-salt-s2r"), 4)
	sR2S := HKDF(k.Master[:], nil, []byte("lancast-v1-salt-r2s"), 4)
	copy(k.K_S2R[:], kS2R)
	copy(k.K_R2S[:], kR2S)
	copy(k.SaltS2R[:], sS2R)
	copy(k.SaltR2S[:], sR2S)
	sas := HKDF(shared, nonces, []byte("lancast-v1-sas"), 32)
	copy(k.SAS[:], sas)
	pinKey := HKDF(sas, nil, []byte("lancast-v1-pin-auth"), 32)
	copy(k.PINKey[:], pinKey)
	h := sha256.New()
	h.Write(nonceA)
	h.Write(nonceB)
	h.Write(pubA)
	h.Write(pubB)
	copy(k.Transcript[:], h.Sum(nil))
	return k, nil
}

// MakeNonce builds the 12-byte AES-GCM nonce: 4B saltPrefix || 8B packetSeq.
func MakeNonce(salt [4]byte, seq uint64) [12]byte {
	var n [12]byte
	copy(n[0:4], salt[:])
	binary.BigEndian.PutUint64(n[4:12], seq)
	return n
}

// Seal encrypts a 1336-byte shard block into the fixed 1392-byte UDP packet:
// 40B header (AAD) || 1336B ciphertext || 16B tag.
func Seal(key [16]byte, salt [4]byte, hdr protocol.Header, plaintext [protocol.ShardSize]byte) ([protocol.PacketSize]byte, error) {
	var pkt [protocol.PacketSize]byte
	block, err := aes.NewCipher(key[:])
	if err != nil {
		return pkt, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return pkt, err
	}
	h := hdr.Encode()
	copy(pkt[0:protocol.HeaderSize], h[:])
	nonce := MakeNonce(salt, hdr.PacketSeq)
	sealed := gcm.Seal(pkt[protocol.HeaderSize:protocol.HeaderSize], nonce[:], plaintext[:], h[:])
	if len(sealed) != protocol.ShardSize+protocol.GCMTagSize {
		return pkt, errors.New("crypto: unexpected sealed size")
	}
	return pkt, nil
}

// Open authenticates and decrypts a fixed-size UDP packet. It returns the
// parsed header and the 1336-byte plaintext block.
func Open(key [16]byte, salt [4]byte, pkt []byte) (protocol.Header, [protocol.ShardSize]byte, error) {
	var block [protocol.ShardSize]byte
	var hdr protocol.Header
	if len(pkt) != protocol.PacketSize {
		return hdr, block, fmt.Errorf("crypto: bad packet size %d", len(pkt))
	}
	hdr, err := protocol.DecodeHeader(pkt[:protocol.HeaderSize])
	if err != nil {
		return hdr, block, err
	}
	c, err := aes.NewCipher(key[:])
	if err != nil {
		return hdr, block, err
	}
	gcm, err := cipher.NewGCM(c)
	if err != nil {
		return hdr, block, err
	}
	nonce := MakeNonce(salt, hdr.PacketSeq)
	pt, err := gcm.Open(block[:0], nonce[:], pkt[protocol.HeaderSize:], pkt[:protocol.HeaderSize])
	if err != nil {
		return hdr, block, err
	}
	if len(pt) != protocol.ShardSize {
		return hdr, block, errors.New("crypto: unexpected plaintext size")
	}
	return hdr, block, nil
}

// SealBytes is a convenience wrapper used by the sender implementation and
// tests: it encodes hdr and seals block, returning an owned slice.
func SealBytes(key [16]byte, salt [4]byte, hdr protocol.Header, block [protocol.ShardSize]byte) ([]byte, error) {
	pkt, err := Seal(key, salt, hdr, block)
	if err != nil {
		return nil, err
	}
	out := make([]byte, len(pkt))
	copy(out, pkt[:])
	return out, nil
}

// PinAuth computes the hex HMAC-SHA256 proof for a 6-digit PIN:
// HMAC-SHA256(key = PINKey, msg = transcript).
func (k *SessionKeys) PinAuth() string {
	mac := hmac.New(sha256.New, k.PINKey[:])
	mac.Write(k.Transcript[:])
	return hex.EncodeToString(mac.Sum(nil))
}

// VerifyPinAuth compares a received hex MAC against the expected proof in
// constant time.
func (k *SessionKeys) VerifyPinAuth(gotHex string) bool {
	want := k.PinAuth()
	return subtle.ConstantTimeCompare([]byte(want), []byte(gotHex)) == 1
}

// RandomNonce returns 32 random bytes.
func RandomNonce() ([]byte, error) {
	b := make([]byte, 32)
	_, err := rand.Read(b)
	return b, err
}

// RandomPIN returns a cryptographically random 6-digit PIN string.
func RandomPIN() (string, error) {
	var b [4]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	v := binary.BigEndian.Uint32(b[:]) % 1000000
	return fmt.Sprintf("%06d", v), nil
}
