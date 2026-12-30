package protocol

// Handshake and control JSON message types. Field names are the wire contract
// shared with the Swift Codable structs in mac/LanCast/Net/ControlChannel.swift.

// Hello is sent by the sender after TCP connect (MsgHello).
type Hello struct {
	Version     int      `json:"version"`
	DeviceName  string   `json:"deviceName"`
	Fingerprint string   `json:"fingerprint"`
	Platform    string   `json:"platform"`
	Role        string   `json:"role"`
	Codecs      []string `json:"codecs"`
	SrcW        int      `json:"srcW"`
	SrcH        int      `json:"srcH"`
	Fps         int      `json:"fps"`
	Bitrate     int      `json:"bitrate"`
	Quality     string   `json:"quality,omitempty"`
	WantCodec   string   `json:"wantCodec,omitempty"`
	WantDecoder string   `json:"wantDecoder,omitempty"`
	NonceA      string   `json:"nonceA"` // base64, 32 bytes
	PubKey      string   `json:"pubKey"` // base64, 32 bytes X25519
}

// HelloAck is the receiver's reply (MsgHelloAck).
type HelloAck struct {
	Version     int      `json:"version"`
	DeviceName  string   `json:"deviceName"`
	Fingerprint string   `json:"fingerprint"`
	Platform    string   `json:"platform"`
	Codecs      []string `json:"codecs"`   // decodable codecs, preferred first
	Decoders    []string `json:"decoders"` // available decoder backends
	PinRequired bool     `json:"pinRequired"`
	NonceB      string   `json:"nonceB"` // base64, 32 bytes
	PubKey      string   `json:"pubKey"` // base64, 32 bytes X25519
}

// AuthPIN carries the HMAC proof of the 6-digit pairing PIN (MsgAuthPIN).
type AuthPIN struct {
	MAC string `json:"mac"` // hex HMAC-SHA256(sasKey, transcriptHash)
}

// Accept confirms the session parameters (MsgAccept).
type Accept struct {
	Codec    string `json:"codec"`
	Decoder  string `json:"decoder"`
	Width    int    `json:"width"`
	Height   int    `json:"height"`
	Fps      int    `json:"fps"`
	Bitrate  int    `json:"bitrate"`
	Epoch    uint32 `json:"epoch"`
	DeviceID string `json:"deviceId,omitempty"`
}

// Reject declines a session (MsgReject).
type Reject struct {
	Reason string `json:"reason"`
}

// PingMsg is the TCP heartbeat (MsgPing) carrying the sender clock.
type PingMsg struct {
	T0Us uint64 `json:"t0Us"`
}

// PongMsg echoes the ping and adds receiver receive/send timestamps (MsgPong).
type PongMsg struct {
	T0Us uint64 `json:"t0Us"`
	T1Us uint64 `json:"t1Us"`
	T2Us uint64 `json:"t2Us"`
}

// ClockSyncMsg carries (receiverClock - senderClock) in microseconds so the
// receiver can convert capture PTS into its own clock for latency stats.
type ClockSyncMsg struct {
	OffsetUs int64 `json:"offsetUs"`
	RTTUs    int64 `json:"rttUs"`
}

// IDRReqMsg asks the sender for an IDR frame (MsgIDRReq, redundant with UDP).
type IDRReqMsg struct {
	RequestID uint64 `json:"requestId"`
}

// SetQualityMsg adjusts encoder bitrate/QP at runtime (MsgSetQuality).
type SetQualityMsg struct {
	Quality string `json:"quality,omitempty"`
	Bitrate int    `json:"bitrate"`
	MaxQP   int    `json:"maxQP"`
}

// SnapshotDoneMsg reports a backbuffer screenshot written by the receiver.
type SnapshotDoneMsg struct {
	Path   string `json:"path"`
	Width  int    `json:"width"`
	Height int    `json:"height"`
	Error  string `json:"error,omitempty"`
}

// GoodbyeMsg closes a session cleanly (MsgGoodbye).
type GoodbyeMsg struct {
	Reason string `json:"reason,omitempty"`
}

// Stats is the telemetry snapshot written to stats.json and sent via MsgStats.
type Stats struct {
	TimestampMs            int64    `json:"timestampMs"`
	State                  string   `json:"state"`
	Codec                  string   `json:"codec"`
	DecoderPath            string   `json:"decoderPath"`
	SessionId              int      `json:"sessionId"`
	DpiForWindow           int      `json:"dpiForWindow"`
	ClientW                int      `json:"clientW"`
	ClientH                int      `json:"clientH"`
	SrcW                   int      `json:"srcW"`
	SrcH                   int      `json:"srcH"`
	TexW                   int      `json:"texW"`
	TexH                   int      `json:"texH"`
	DstX                   int      `json:"dstX"`
	DstY                   int      `json:"dstY"`
	DstW                   int      `json:"dstW"`
	DstH                   int      `json:"dstH"`
	Scale                  float64  `json:"scale"`
	Fps                    float64  `json:"fps"`
	DecodeFps              float64  `json:"decodeFps"`
	RenderFps              float64  `json:"renderFps"`
	RxMbps                 float64  `json:"rxMbps"`
	TxMbps                 float64  `json:"txMbps"`
	BitrateBps             int64    `json:"bitrateBps"`
	LostPkts               uint64   `json:"lostPkts"`
	NackCount              uint64   `json:"nackCount"`
	NackSentPkts           uint64   `json:"nackSentPkts"`
	RetxCount              uint64   `json:"retxCount"`
	FecRecovered           uint64   `json:"fecRecovered"`
	FecParityPkts          uint64   `json:"fecParityPkts"`
	IdrRequests            uint64   `json:"idrRequests"`
	IdrRecoveries          uint64   `json:"idrRecoveries"`
	DuplicateOrRetxPkts    uint64   `json:"duplicateOrRetxPkts"`
	AuthFailPkts           uint64   `json:"authFailPkts"`
	FramesReceived         uint64   `json:"framesReceived"`
	FramesDropped          uint64   `json:"framesDropped"`
	FramesDecoded          uint64   `json:"framesDecoded"`
	FramesPresented        uint64   `json:"framesPresented"`
	DecodeMsAvg            float64  `json:"decodeMsAvg"`
	DecodeMsP95            float64  `json:"decodeMsP95"`
	EncodeMsAvg            float64  `json:"encodeMsAvg,omitempty"`
	PipelineP50Ms          float64  `json:"pipelineP50Ms"`
	PipelineP95Ms          float64  `json:"pipelineP95Ms"`
	CompleteToPresentP50Ms float64  `json:"completeToPresentP50Ms,omitempty"`
	CompleteToPresentP95Ms float64  `json:"completeToPresentP95Ms,omitempty"`
	CaptureToCompleteP50Ms float64  `json:"captureToCompleteP50Ms,omitempty"`
	RTTMs                  float64  `json:"rttMs"`
	RenderQueueDepth       int      `json:"renderQueueDepth"`
	ClockOffsetUs          int64    `json:"clockOffsetUs"`
	UptimeS                float64  `json:"uptimeS"`
	WaitingForIDR          bool     `json:"waitingForIDR"`
	HudVisible             bool     `json:"hudVisible"`
	PinRequired            bool     `json:"pinRequired,omitempty"`
	LastError              string   `json:"lastError,omitempty"`
	Snapshots              []string `json:"snapshots,omitempty"`
}
