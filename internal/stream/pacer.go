package stream

import (
	"time"

	"lancast/internal/protocol"
)

// Pacer computes the per-packet spacing for one frame's UDP burst. It mirrors
// SenderCore.pacingIntervalNs in mac/LanCastCore/Sources/LanCastCore/SenderCore.swift
// and SenderSession.sendFrameSync.
//
// A frame is sent at rate max(configuredBitrate*1.3, smoothedBitrate*1.25,
// 5 Mbps), but the burst is compressed to finish within a per-frame spread cap
// (DefaultPacingSpreadPMs for P frames, DefaultPacingSpreadIDRMs for IDR
// frames) so a large IDR frame is never blasted into the Wi-Fi queue at
// gigabit rate. Both caps stay below the 16.7 ms frame interval so pacing
// never builds a sender-side frame backlog.
type Pacer struct {
	BitrateBps   float64 // configured encoder bitrate
	SmoothedBps  float64 // measured recent send rate (EWMA)
	MaxSpreadP   time.Duration
	MaxSpreadIDR time.Duration
	PacketBytes  float64
}

// NewPacer returns a pacer with the DESIGN.md defaults.
func NewPacer(bitrateBps float64) *Pacer {
	return &Pacer{
		BitrateBps:   bitrateBps,
		MaxSpreadP:   protocol.DefaultPacingSpreadPMs * time.Millisecond,
		MaxSpreadIDR: protocol.DefaultPacingSpreadIDRMs * time.Millisecond,
		PacketBytes:  1392,
	}
}

func (p *Pacer) rateBps() float64 {
	r := p.BitrateBps * 1.3
	if s := p.SmoothedBps * 1.25; s > r {
		r = s
	}
	if r < 5_000_000 {
		r = 5_000_000
	}
	return r
}

// Interval returns the spacing between consecutive packets of one frame.
func (p *Pacer) Interval(isIDR bool, n int) time.Duration {
	if n <= 1 {
		return 0
	}
	rate := p.rateBps() / 8 // bytes/sec
	interval := time.Duration(p.PacketBytes / rate * float64(time.Second))
	spread := p.MaxSpreadP
	if isIDR {
		spread = p.MaxSpreadIDR
	}
	if capInterval := spread / time.Duration(n-1); interval > capInterval {
		interval = capInterval
	}
	if interval < 0 {
		interval = 0
	}
	return interval
}

// Delays returns the cumulative send offsets for n packets of one P frame sent
// at time now. offsets[0] is always 0 and offsets[n-1] is at most MaxSpreadP.
func (p *Pacer) Delays(now time.Time, n int) []time.Duration {
	return p.DelaysFor(now, n, false)
}

// DelaysFor is Delays with an explicit frame type: IDR frames use the larger
// spread cap.
func (p *Pacer) DelaysFor(now time.Time, n int, isIDR bool) []time.Duration {
	if n <= 0 {
		return nil
	}
	interval := p.Interval(isIDR, n)
	out := make([]time.Duration, n)
	for i := 0; i < n; i++ {
		out[i] = time.Duration(i) * interval
	}
	return out
}
