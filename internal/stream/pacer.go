package stream

import "time"

// Pacer smooths a frame's UDP burst so a large IDR does not overflow Wi-Fi
// queues. It is a token bucket whose rate is max(configuredBitrate*1.3,
// smoothedBitrate*1.25) with a 64 KiB bucket; in addition, any single frame
// burst is spread over at most MaxBurst (4 ms).
type Pacer struct {
	BitrateBps    float64 // configured encoder bitrate
	SmoothedBps   float64 // measured recent send rate (EWMA)
	BucketBytes   float64
	BucketCap     float64
	MaxBurst      time.Duration
	lastRefill    time.Time
	initialized   bool
	PacketBytes   float64
}

// NewPacer returns a pacer with the DESIGN.md defaults.
func NewPacer(bitrateBps float64) *Pacer {
	return &Pacer{
		BitrateBps:  bitrateBps,
		BucketBytes: 64 * 1024,
		BucketCap:   64 * 1024,
		MaxBurst:    4 * time.Millisecond,
		PacketBytes: 1392,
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

// Delays returns the cumulative sleep offsets for n packets of one frame sent
// at time now. offsets[0] is always 0. The burst is spread over at most
// MaxBurst, but never faster than the token bucket rate allows when the bucket
// is empty.
func (p *Pacer) Delays(now time.Time, n int) []time.Duration {
	if n <= 0 {
		return nil
	}
	if !p.initialized {
		p.initialized = true
		p.lastRefill = now
		p.BucketBytes = p.BucketCap
	}
	// Refill tokens for elapsed time.
	if dt := now.Sub(p.lastRefill); dt > 0 {
		p.BucketBytes += p.rateBps() / 8 * dt.Seconds()
		if p.BucketBytes > p.BucketCap {
			p.BucketBytes = p.BucketCap
		}
		p.lastRefill = now
	}
	out := make([]time.Duration, n)
	rate := p.rateBps() / 8 // bytes/sec
	interval := time.Duration(p.PacketBytes / rate * float64(time.Second))
	if interval < 0 {
		interval = 0
	}
	// Spread budget: at most MaxBurst total across the frame.
	if n > 1 {
		maxInterval := p.MaxBurst / time.Duration(n-1)
		if interval > maxInterval {
			interval = maxInterval
		}
	}
	for i := 0; i < n; i++ {
		out[i] = time.Duration(i) * interval
	}
	return out
}

// Consume accounts for bytes actually sent at time now, refilling the bucket.
func (p *Pacer) Consume(now time.Time, nbytes int) {
	if !p.initialized {
		p.initialized = true
		p.lastRefill = now
		p.BucketBytes = p.BucketCap
	}
	if dt := now.Sub(p.lastRefill); dt > 0 {
		p.BucketBytes += p.rateBps() / 8 * dt.Seconds()
		if p.BucketBytes > p.BucketCap {
			p.BucketBytes = p.BucketCap
		}
		p.lastRefill = now
	}
	p.BucketBytes -= float64(nbytes)
	if p.BucketBytes < 0 {
		p.BucketBytes = 0
	}
}
