//go:build windows

package win

import (
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"time"

	"lancast/internal/crypto"
)

// Identity is the persistent device identity (X25519 keypair + fingerprint).
type Identity struct {
	PrivB64     string `json:"priv"`
	PubB64      string `json:"pub"`
	Fingerprint string `json:"fingerprint"`
	DeviceID    string `json:"deviceId"`
	Name        string `json:"name,omitempty"`
	privKey     *ecdh.PrivateKey
	pubBytes    []byte
}

// LoadOrCreateIdentity loads identity.json from dir or creates a new one.
func LoadOrCreateIdentity(dir string) (*Identity, error) {
	path := filepath.Join(dir, "identity.json")
	if raw, err := os.ReadFile(path); err == nil {
		var id Identity
		if err := json.Unmarshal(raw, &id); err == nil && id.PrivB64 != "" && id.PubB64 != "" {
			priv, perr := base64.StdEncoding.DecodeString(id.PrivB64)
			pub, berr := base64.StdEncoding.DecodeString(id.PubB64)
			if perr == nil && berr == nil {
				key, kerr := ecdh.X25519().NewPrivateKey(priv)
				if kerr == nil {
					id.privKey = key
					id.pubBytes = pub
					if id.Fingerprint == "" {
						id.Fingerprint = crypto.Fingerprint(pub)
					}
					if id.DeviceID == "" {
						id.DeviceID = randomID()
					}
					return &id, nil
				}
			}
		}
	}
	key, err := crypto.GenerateX25519()
	if err != nil {
		return nil, err
	}
	pub := key.PublicKey().Bytes()
	id := &Identity{
		PrivB64:     base64.StdEncoding.EncodeToString(key.Bytes()),
		PubB64:      base64.StdEncoding.EncodeToString(pub),
		Fingerprint: crypto.Fingerprint(pub),
		DeviceID:    randomID(),
	}
	id.privKey = key
	id.pubBytes = pub
	_ = os.MkdirAll(dir, 0o755)
	js, _ := json.MarshalIndent(id, "", "  ")
	if err := os.WriteFile(path, js, 0o600); err != nil {
		return nil, err
	}
	return id, nil
}

// PrivKey returns the X25519 private key.
func (id *Identity) PrivKey() *ecdh.PrivateKey { return id.privKey }

// PubBytes returns the raw 32-byte public key.
func (id *Identity) PubBytes() []byte { return id.pubBytes }

func randomID() string {
	var b [8]byte
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

// Peer is a trusted (paired) device fingerprint.
type Peer struct {
	Fingerprint string `json:"fingerprint"`
	Name        string `json:"name"`
	Platform    string `json:"platform,omitempty"`
	PairedAt    int64  `json:"pairedAt"`
}

type peerFile struct {
	Peers []Peer `json:"peers"`
}

// LoadPeers reads peers.json from dir (missing file yields an empty list).
func LoadPeers(dir string) []Peer {
	raw, err := os.ReadFile(filepath.Join(dir, "peers.json"))
	if err != nil {
		return nil
	}
	var pf peerFile
	if err := json.Unmarshal(raw, &pf); err != nil {
		return nil
	}
	return pf.Peers
}

// SavePeers atomically writes peers.json.
func SavePeers(dir string, peers []Peer) error {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	js, _ := json.MarshalIndent(peerFile{Peers: peers}, "", "  ")
	tmp := filepath.Join(dir, "peers.json.tmp")
	if err := os.WriteFile(tmp, js, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, filepath.Join(dir, "peers.json"))
}

// NowMs returns the current Unix time in milliseconds.
func NowMs() int64 { return time.Now().UnixMilli() }
