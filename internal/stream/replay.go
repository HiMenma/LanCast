package stream

import "lancast/internal/protocol"

// ReplayWindow is a 4096-entry sliding window over packet sequence numbers.
// It drops duplicates (including retransmissions of packets already seen) and
// packets older than the window. Zero value is not usable; use NewReplayWindow.
type ReplayWindow struct {
	size    uint64
	highest uint64
	bitmap  [protocol.ReplayWindowSize / 64]uint64
}

// NewReplayWindow creates an empty replay window.
func NewReplayWindow() *ReplayWindow {
	return &ReplayWindow{size: protocol.ReplayWindowSize}
}

// Seen reports whether seq is already recorded (or is too old for the window).
func (w *ReplayWindow) Seen(seq uint64) bool {
	if seq == 0 {
		return true
	}
	if seq > w.highest {
		return false
	}
	diff := w.highest - seq
	if diff >= w.size {
		return true
	}
	idx := seq % w.size
	return w.bitmap[idx/64]&(1<<(idx%64)) != 0
}

// Mark records seq. Returns true if seq was newly recorded, false if it was
// already seen or too old (and therefore should be dropped).
func (w *ReplayWindow) Mark(seq uint64) bool {
	if seq == 0 {
		return false
	}
	if seq > w.highest {
		// Clear slots for the newly opened range; only the bits between the
		// old highest+1 and seq become reachable, and stale bits outside the
		// current window must be cleared so they do not alias.
		if seq-w.highest >= w.size {
			w.bitmap = [protocol.ReplayWindowSize / 64]uint64{}
		} else {
			for s := w.highest + 1; s <= seq; s++ {
				idx := s % w.size
				w.bitmap[idx/64] &^= 1 << (idx % 64)
			}
		}
		w.highest = seq
		idx := seq % w.size
		w.bitmap[idx/64] |= 1 << (idx % 64)
		return true
	}
	diff := w.highest - seq
	if diff >= w.size {
		return false
	}
	idx := seq % w.size
	bit := uint64(1) << (idx % 64)
	if w.bitmap[idx/64]&bit != 0 {
		return false
	}
	w.bitmap[idx/64] |= bit
	return true
}

// Highest returns the highest sequence number marked so far.
func (w *ReplayWindow) Highest() uint64 { return w.highest }
