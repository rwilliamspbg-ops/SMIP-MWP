// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright 2026 rwilliamspbg-ops
//
// This file is part of SMIP-MWP.

package crypto

import "errors"

// ErrReplayDetected is returned when a receiver-side replay window rejects a
// packet because its sequence number is a duplicate or is below the sliding
// window floor. The window is not mutated by a rejection.
var ErrReplayDetected = errors.New("crypto: replay detected")

// replayWindowWords is the bitmap size in uint64 words. A window of
// MaxReplayWindow (64) sequence numbers has floor = maxSeq-64 inclusive, i.e.
// 65 slots, so two words are required.
const replayWindowWords = 2

// ReplayWindow is a receiver-side sliding-window replay detector.
//
// Semantics mirror Smip.ReplaySpec (formal/lean4/Lean/Smip/ReplaySpec.lean):
//
//   - floor = maxSeq - windowSize, saturating at zero;
//   - a sequence is accepted iff it is >= floor and not already recorded;
//   - acceptance records seq, advances maxSeq (when seq is a new high), and
//     prunes every recorded sequence below the new floor;
//   - duplicates and below-floor sequences are rejected without mutating the
//     window.
//
// The window retains the most recent windowSize sequence numbers above the
// floor plus the floor itself, i.e. windowSize+1 slots. A ReplayWindow is not
// safe for concurrent use; HybridSession guards it with a mutex when a window
// is configured.
type ReplayWindow struct {
	maxSeq      uint64
	windowSize  uint64
	floor       uint64
	bits        [replayWindowWords]uint64 // bit i <-> seq floor+i
	initialized bool
}

// DefaultReplayWindowSize is the history depth used by NewReplayWindow.
const DefaultReplayWindowSize = MaxReplayWindow

// NewReplayWindow returns a window with the default 64-deep history.
func NewReplayWindow() *ReplayWindow {
	return NewReplayWindowSize(DefaultReplayWindowSize)
}

// NewReplayWindowSize returns a window that retains the most recent windowSize
// sequence numbers (the floor maxSeq-windowSize is itself still accepted).
// windowSize is clamped to [1, MaxReplayWindow]; zero becomes 1 and values
// above MaxReplayWindow become MaxReplayWindow.
func NewReplayWindowSize(windowSize uint64) *ReplayWindow {
	if windowSize < 1 {
		windowSize = 1
	}
	if windowSize > MaxReplayWindow {
		windowSize = MaxReplayWindow
	}
	return &ReplayWindow{windowSize: windowSize, floor: 0}
}

// Accept reports whether seq should be accepted and, if so, records it. It
// returns false without mutating the window for duplicates and for sequences
// below the current floor.
func (w *ReplayWindow) Accept(seq uint64) bool {
	if w.windowSize == 0 {
		// Zero-value ReplayWindow uses the default depth.
		w.windowSize = DefaultReplayWindowSize
	}
	if !w.initialized {
		// First packet seeds the high-water mark. Its floor may be nonzero
		// when seq is large, and every older sequence is outside the window.
		w.maxSeq = seq
		w.floor = saturatingSub(seq, w.windowSize)
		w.bits = [replayWindowWords]uint64{}
		w.setBit(seq - w.floor)
		w.initialized = true
		return true
	}

	if seq < w.floor {
		// Below the floor: reject without touching maxSeq, floor, or bits.
		return false
	}

	if seq > w.maxSeq {
		// New high-water mark: shift the bitmap right so it stays anchored
		// at the new floor, then set the top slot for seq. Shifting right
		// also discards every bit below the new floor (and any stale bits
		// above the new window).
		newFloor := saturatingSub(seq, w.windowSize)
		delta := newFloor - w.floor
		if delta > 0 {
			w.bits = shiftRightBits(w.bits, delta)
		}
		w.bits = andBits(w.bits, w.windowMask())
		w.floor = newFloor
		w.maxSeq = seq
		w.setBit(seq - w.floor) // == windowSize when seq >= windowSize
		return true
	}

	// In-window gap fill or duplicate: never change maxSeq/floor.
	idx := seq - w.floor
	if w.getBit(idx) {
		return false
	}
	w.setBit(idx)
	return true
}

// Recv is an alias for Accept, naming the receive-side operation.
func (w *ReplayWindow) Recv(seq uint64) bool {
	return w.Accept(seq)
}

// Reset clears the window so a new epoch (for example after rekeying) can
// start accepting sequence numbers from zero again.
func (w *ReplayWindow) Reset() {
	w.maxSeq = 0
	w.floor = 0
	w.bits = [replayWindowWords]uint64{}
	w.initialized = false
}

// MaxSeq returns the high-water mark (zero before the first accepted packet).
func (w *ReplayWindow) MaxSeq() uint64 { return w.maxSeq }

// WindowSize returns the configured window depth.
func (w *ReplayWindow) WindowSize() uint64 { return w.windowSize }

// Floor returns maxSeq-windowSize, saturating at zero.
func (w *ReplayWindow) Floor() uint64 { return w.floor }

// Contains reports whether seq is currently recorded, without mutating the
// window. It reports false for sequences outside the window.
func (w *ReplayWindow) Contains(seq uint64) bool {
	if !w.initialized || seq < w.floor {
		return false
	}
	idx := seq - w.floor
	if idx > w.windowSize {
		return false
	}
	return w.getBit(idx)
}

func (w *ReplayWindow) getBit(idx uint64) bool {
	if idx >= 64 {
		return w.bits[1]&(uint64(1)<<(idx-64)) != 0
	}
	return w.bits[idx/64]&(uint64(1)<<(idx%64)) != 0
}

func (w *ReplayWindow) setBit(idx uint64) {
	if idx >= 64 {
		w.bits[1] |= uint64(1) << (idx - 64)
		return
	}
	w.bits[idx/64] |= uint64(1) << (idx % 64)
}

// windowMask returns a bitmap with the low windowSize+1 bits set.
func (w *ReplayWindow) windowMask() [replayWindowWords]uint64 {
	var mask [replayWindowWords]uint64
	n := w.windowSize + 1 // <= 65
	if n >= 64 {
		mask[0] = ^uint64(0)
		if n > 64 {
			mask[1] = 1
		}
		return mask
	}
	mask[0] = (uint64(1) << n) - 1
	return mask
}

// shiftRightBits shifts a two-word little-endian-bit bitmap right by delta
// bits, discarding bits that fall off the top.
func shiftRightBits(v [replayWindowWords]uint64, delta uint64) [replayWindowWords]uint64 {
	if delta == 0 {
		return v
	}
	if delta >= 64*replayWindowWords {
		return [replayWindowWords]uint64{}
	}
	wordShift := delta / 64
	bitShift := delta % 64
	var out [replayWindowWords]uint64
	switch wordShift {
	case 0:
		// V = v[0] + (v[1] << 64); V >> delta.
		out[0] = v[0] >> bitShift
		if bitShift != 0 {
			// High-word bits move into the top of the low word.
			out[0] |= v[1] << (64 - bitShift)
		}
		out[1] = v[1] >> bitShift
	case 1:
		// delta in [64,128): the low word contributes nothing; v[1] shifts
		// down into the low word (and its high bits into the high word).
		out[0] = v[1] >> bitShift
		if bitShift != 0 {
			out[1] = v[1] << (64 - bitShift)
		}
	}
	return out
}

func andBits(a, b [replayWindowWords]uint64) [replayWindowWords]uint64 {
	return [replayWindowWords]uint64{
		a[0] & b[0],
		a[1] & b[1],
	}
}

// saturatingSub returns a-b, or zero when a < b.
func saturatingSub(a, b uint64) uint64 {
	if a < b {
		return 0
	}
	return a - b
}
