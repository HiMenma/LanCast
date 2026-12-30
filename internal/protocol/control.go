package protocol

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
)

// TCP control message types (1 byte after the 4-byte big-endian length).
const (
	MsgHello      byte = 1
	MsgHelloAck   byte = 2
	MsgAuthPIN    byte = 3
	MsgAccept     byte = 4
	MsgReject     byte = 5
	MsgPing       byte = 6
	MsgPong       byte = 7
	MsgStart      byte = 8
	MsgStop       byte = 9
	MsgIDRReq     byte = 10
	MsgSnapshot   byte = 11
	MsgSnapshotDone byte = 12
	MsgSetQuality byte = 13
	MsgStats      byte = 14
	MsgGoodbye    byte = 15
	MsgClockSync  byte = 16
)

// MaxControlFrame is the maximum payload length (msgType + JSON) of a TCP
// control frame: 256 KiB.
const MaxControlFrame = 256 * 1024

// EncodeControlFrame builds uint32 BE length || msgType || payload.
// Length counts msgType + payload.
func EncodeControlFrame(msgType byte, payload []byte) ([]byte, error) {
	if len(payload)+1 > MaxControlFrame {
		return nil, fmt.Errorf("protocol: control frame too large (%d)", len(payload)+1)
	}
	out := make([]byte, 5+len(payload))
	binary.BigEndian.PutUint32(out[0:4], uint32(len(payload)+1))
	out[4] = msgType
	copy(out[5:], payload)
	return out, nil
}

// EncodeControlJSON marshals v and wraps it in a control frame.
func EncodeControlJSON(msgType byte, v any) ([]byte, error) {
	payload, err := json.Marshal(v)
	if err != nil {
		return nil, err
	}
	return EncodeControlFrame(msgType, payload)
}

// ReadControlFrame reads one length-prefixed control frame from r.
func ReadControlFrame(r io.Reader) (msgType byte, payload []byte, err error) {
	var hdr [4]byte
	if _, err = io.ReadFull(r, hdr[:]); err != nil {
		return 0, nil, err
	}
	n := binary.BigEndian.Uint32(hdr[:])
	if n < 1 || n > MaxControlFrame {
		return 0, nil, fmt.Errorf("protocol: invalid control frame length %d", n)
	}
	buf := make([]byte, n)
	if _, err = io.ReadFull(r, buf); err != nil {
		return 0, nil, err
	}
	return buf[0], buf[1:], nil
}

// DecodeControlFrame parses a complete frame (length prefix included) from b.
// It returns the message type, payload and number of bytes consumed.
func DecodeControlFrame(b []byte) (msgType byte, payload []byte, consumed int, err error) {
	if len(b) < 5 {
		return 0, nil, 0, errors.New("protocol: short control frame")
	}
	n := binary.BigEndian.Uint32(b[0:4])
	if n < 1 || n > MaxControlFrame {
		return 0, nil, 0, fmt.Errorf("protocol: invalid control frame length %d", n)
	}
	total := 4 + int(n)
	if len(b) < total {
		return 0, nil, 0, errors.New("protocol: truncated control frame")
	}
	return b[4], b[5:total], total, nil
}
