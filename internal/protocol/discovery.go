package protocol

import (
	"encoding/json"
	"errors"
)

// Discovery datagram layout (UDP 47802): "LCST" || version(1) || type(1) || JSON.
const (
	DiscoveryProbe  byte = 1
	DiscoveryBeacon byte = 2
)

// DisplayInfo describes one display advertised in a beacon.
type DisplayInfo struct {
	ID     uint32 `json:"id"`
	Name   string `json:"name"`
	Width  int    `json:"width"`
	Height int    `json:"height"`
	Scale  int    `json:"scale,omitempty"`
}

// Beacon is the JSON payload of a discovery probe or beacon.
type Beacon struct {
	DeviceID    string        `json:"deviceId"`
	Name        string        `json:"name"`
	Fingerprint string        `json:"fingerprint"`
	Role        string        `json:"role"` // "receiver" | "sender"
	Platform    string        `json:"platform,omitempty"`
	TCPPort     int           `json:"tcpPort"`
	UDPPort     int           `json:"udpPort"`
	Displays    []DisplayInfo `json:"displays,omitempty"`
	Version     string        `json:"version"`
}

// EncodeDiscovery builds a discovery datagram.
func EncodeDiscovery(typ byte, b Beacon) ([]byte, error) {
	js, err := json.Marshal(b)
	if err != nil {
		return nil, err
	}
	out := make([]byte, 0, 6+len(js))
	out = append(out, Magic...)
	out = append(out, Version, typ)
	out = append(out, js...)
	if len(out) > 1200 {
		return nil, errors.New("protocol: discovery packet too large")
	}
	return out, nil
}

// DecodeDiscovery parses a discovery datagram.
func DecodeDiscovery(pkt []byte) (typ byte, b Beacon, err error) {
	if len(pkt) < 6 || string(pkt[0:4]) != Magic || pkt[4] != Version {
		return 0, b, errors.New("protocol: bad discovery header")
	}
	typ = pkt[5]
	if typ != DiscoveryProbe && typ != DiscoveryBeacon {
		return 0, b, errors.New("protocol: bad discovery type")
	}
	if err = json.Unmarshal(pkt[6:], &b); err != nil {
		return 0, b, err
	}
	return typ, b, nil
}
