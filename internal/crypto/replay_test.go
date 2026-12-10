// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright 2026 rwilliamspbg-ops
//
// This file is part of SMIP-MWP.

package crypto

import (
	"bytes"
	"errors"
	"math/rand"
	"testing"

	"smip-mwp/internal/wire"
)

// windowSnapshot captures the observable window state for no-mutation checks.
type windowSnapshot struct {
	maxSeq      uint64
	floor       uint64
	windowSize  uint64
	initialized bool
	bits        [replayWindowWords]uint64
}

func (w *ReplayWindow) snapshot() windowSnapshot {
	return windowSnapshot{
		maxSeq:      w.maxSeq,
		floor:       w.floor,
		windowSize:  w.windowSize,
		initialized: w.initialized,
		bits:        w.bits,
	}
}

func (s windowSnapshot) equal(w *ReplayWindow) bool {
	other := w.snapshot()
	return s == other
}

func TestReplayWindowAcceptsNewHighAndAdvances(t *testing.T) {
	w := NewReplayWindowSize(64)
	if !w.Accept(100) {
		t.Fatal("first high sequence 100 not accepted")
	}
	if got := w.MaxSeq(); got != 100 {
		t.Fatalf("maxSeq = %d, want 100", got)
	}
	if got, want := w.Floor(), uint64(36); got != want {
		t.Fatalf("floor = %d, want %d (maxSeq-windowSize)", got, want)
	}
	if !w.Contains(100) {
		t.Fatal("new high sequence 100 not recorded")
	}
	if w.Contains(99) {
		t.Fatal("sequence 99 should not be recorded before it is accepted")
	}
}

func TestReplayWindowDuplicateNoMutation(t *testing.T) {
	w := NewReplayWindowSize(64)
	if !w.Accept(100) {
		t.Fatal("first sequence 100 not accepted")
	}
	before := w.snapshot()

	if w.Accept(100) {
		t.Fatal("duplicate sequence 100 accepted")
	}
	if !before.equal(w) {
		t.Fatalf("duplicate mutated window:\n before %+v\n after  %+v", before, w.snapshot())
	}
	if !w.Contains(100) {
		t.Fatal("duplicate rejection dropped sequence 100 from the window")
	}
}

func TestReplayWindowBelowFloorNoMutation(t *testing.T) {
	w := NewReplayWindowSize(64)
	for seq := uint64(100); seq <= 120; seq++ {
		if !w.Accept(seq) {
			t.Fatalf("sequence %d in-order not accepted", seq)
		}
	}
	before := w.snapshot() // maxSeq 120, floor 56

	old := uint64(55) // one below the floor
	if w.Accept(old) {
		t.Fatalf("sequence %d below floor %d accepted", old, w.Floor())
	}
	if !before.equal(w) {
		t.Fatalf("below-floor rejection mutated window:\n before %+v\n after  %+v", before, w.snapshot())
	}

	// The floor itself is still accepted (gap fill), and rejection did not
	// advance or stall the window.
	if !w.Accept(56) {
		t.Fatal("sequence equal to floor 56 not accepted")
	}
	if got := w.MaxSeq(); got != 120 {
		t.Fatalf("maxSeq = %d after gap fill, want 120", got)
	}
}

func TestReplayWindowFloorInclusive(t *testing.T) {
	w := NewReplayWindowSize(4)
	if !w.Accept(100) {
		t.Fatal("100 not accepted")
	}
	if got, want := w.Floor(), uint64(96); got != want {
		t.Fatalf("floor = %d, want %d", got, want)
	}
	if !w.Accept(96) {
		t.Fatalf("sequence equal to floor %d must be accepted", w.Floor())
	}
	if w.Accept(95) {
		t.Fatalf("sequence %d below floor %d accepted", 95, w.Floor())
	}
}

func TestReplayWindowPrunesOnJump(t *testing.T) {
	w := NewReplayWindowSize(64)
	if !w.Accept(100) {
		t.Fatal("100 not accepted")
	}
	// Jump past the whole window: all bits below the new floor must be pruned.
	if !w.Accept(300) {
		t.Fatal("300 not accepted")
	}
	if got, want := w.Floor(), uint64(236); got != want {
		t.Fatalf("floor = %d, want %d", got, want)
	}
	for seq := uint64(236); seq < 300; seq++ {
		if w.Contains(seq) {
			t.Fatalf("stale sequence %d survived pruning below floor %d", seq, w.Floor())
		}
	}
	if !w.Contains(300) {
		t.Fatal("new high 300 not recorded")
	}
	// 235 is below the new floor and must be rejected without mutation.
	if w.Accept(235) {
		t.Fatalf("sequence 235 below floor %d accepted", w.Floor())
	}
	if !w.Contains(300) || w.MaxSeq() != 300 {
		t.Fatal("below-floor rejection changed window state")
	}
	// The new floor itself is accepted as gap fill.
	if !w.Accept(236) {
		t.Fatal("new floor 236 not accepted")
	}
}

func TestReplayWindowInOrderAndOutOfOrder(t *testing.T) {
	w := NewReplayWindowSize(16)
	for seq := uint64(0); seq < 200; seq++ {
		if !w.Accept(seq) {
			t.Fatalf("in-order sequence %d rejected", seq)
		}
		if w.Accept(seq) {
			t.Fatalf("duplicate sequence %d accepted", seq)
		}
	}
	// After maxSeq 199 and window 16, floor is 183; 182 is too old.
	if w.Accept(182) {
		t.Fatalf("sequence 182 below floor %d accepted", w.Floor())
	}
	// In-window gap fills are accepted exactly once. Use a fresh window so the
	// gap is below the current max but still inside the window.
	w2 := NewReplayWindowSize(16)
	if !w2.Accept(200) {
		t.Fatal("200 not accepted")
	}
	if !w2.Accept(190) {
		t.Fatal("in-window gap fill 190 rejected")
	}
	if w2.Accept(190) {
		t.Fatal("duplicate gap fill 190 accepted")
	}
	if w2.Accept(183) {
		t.Fatalf("sequence 183 below floor %d accepted", w2.Floor())
	}
}

func TestReplayWindowWindowSizeBounds(t *testing.T) {
	t.Run("zero clamps to one", func(t *testing.T) {
		w := NewReplayWindowSize(0)
		if got := w.WindowSize(); got != 1 {
			t.Fatalf("windowSize = %d, want 1", got)
		}
		if !w.Accept(7) || !w.Accept(6) {
			// windowSize 1: floor after 7 is 6, so 6 is the floor and accepted.
			t.Fatal("window-size-1 floor behavior unexpected")
		}
		if w.Accept(5) {
			t.Fatalf("sequence 5 below floor %d accepted", w.Floor())
		}
		if w.Accept(6) {
			t.Fatal("duplicate floor 6 accepted")
		}
	})

	t.Run("above max clamps to 64", func(t *testing.T) {
		w := NewReplayWindowSize(1000)
		if got := w.WindowSize(); got != MaxReplayWindow {
			t.Fatalf("windowSize = %d, want %d", got, MaxReplayWindow)
		}
		if !w.Accept(200) || !w.Accept(136) {
			t.Fatal("floor 136 (maxSeq-64) not accepted")
		}
		if w.Accept(135) {
			t.Fatalf("sequence 135 below floor %d accepted", w.Floor())
		}
	})

	t.Run("max uint64 does not underflow", func(t *testing.T) {
		w := NewReplayWindowSize(64)
		if !w.Accept(^uint64(0)) {
			t.Fatal("MaxUint64 not accepted")
		}
		if got, want := w.Floor(), ^uint64(0)-64; got != want {
			t.Fatalf("floor = %d, want %d", got, want)
		}
		if w.Accept(w.Floor() - 1) {
			t.Fatalf("sequence %d below floor %d accepted", w.Floor()-1, w.Floor())
		}
		if !w.Accept(w.Floor()) {
			t.Fatal("floor not accepted after MaxUint64")
		}
	})
}

func TestReplayWindowShiftBoundaries(t *testing.T) {
	// Exercise bitmap right-shifts across the 64-bit word boundary for a
	// 64-deep window: deltas 1, 63, 64, 65, 127, 128, 129 and a large jump.
	for _, jump := range []uint64{1, 63, 64, 65, 127, 128, 129, 1000} {
		w := NewReplayWindowSize(64)
		if !w.Accept(1000) {
			t.Fatalf("jump %d: initial 1000 not accepted", jump)
		}
		if !w.Accept(1000 + jump) {
			t.Fatalf("jump %d: new high not accepted", jump)
		}
		floor := uint64(1000+jump) - 64
		if got := w.Floor(); got != floor {
			t.Fatalf("jump %d: floor = %d, want %d", jump, got, floor)
		}
		// The old high-water mark is still recorded iff it is in the new window.
		if got, want := w.Contains(1000), 1000 >= floor; got != want {
			t.Fatalf("jump %d: Contains(1000) = %v, want %v (floor %d)", jump, got, want, floor)
		}
		if !w.Contains(1000 + jump) {
			t.Fatalf("jump %d: new high not recorded", jump)
		}
		if w.Accept(floor - 1) {
			t.Fatalf("jump %d: sequence %d below floor %d accepted", jump, floor-1, floor)
		}
		if floor == 1000 {
			// The old high is the floor and was already recorded.
			if w.Accept(floor) {
				t.Fatalf("jump %d: duplicate floor accepted", jump)
			}
			continue
		}
		if !w.Accept(floor) {
			t.Fatalf("jump %d: floor %d not accepted as gap fill", jump, floor)
		}
		if w.Accept(floor) {
			t.Fatalf("jump %d: duplicate floor %d accepted", jump, floor)
		}
	}
}

func TestReplayWindowZeroValueUsesDefault(t *testing.T) {
	var w ReplayWindow // zero value must be usable with the default depth
	if !w.Accept(200) {
		t.Fatal("zero-value window rejected first sequence 200")
	}
	if got := w.WindowSize(); got != DefaultReplayWindowSize {
		t.Fatalf("windowSize = %d, want %d", got, DefaultReplayWindowSize)
	}
	if got, want := w.Floor(), uint64(200-DefaultReplayWindowSize); got != want {
		t.Fatalf("floor = %d, want %d", got, want)
	}
}

func TestReplayWindowReset(t *testing.T) {
	w := NewReplayWindowSize(8)
	if !w.Accept(1000) {
		t.Fatal("1000 not accepted")
	}
	w.Reset()
	if w.MaxSeq() != 0 || w.Floor() != 0 || w.Contains(1000) {
		t.Fatal("Reset did not clear the window")
	}
	if !w.Accept(7) {
		t.Fatal("sequence 7 not accepted after reset")
	}
	if w.Accept(7) {
		t.Fatal("duplicate 7 accepted after reset")
	}
}

// refReplayWindow is a straightforward map-based model of the Lean
// Smip.ReplaySpec state machine, used to cross-check the bitset implementation.
type refReplayWindow struct {
	maxSeq     uint64
	windowSize uint64
	bits       map[uint64]struct{}
}

func newRefReplayWindow(windowSize uint64) *refReplayWindow {
	return &refReplayWindow{maxSeq: 0, windowSize: windowSize, bits: make(map[uint64]struct{})}
}

func (r *refReplayWindow) accept(seq uint64) bool {
	floor := saturatingSub(r.maxSeq, r.windowSize)
	if seq < floor {
		return false
	}
	if _, ok := r.bits[seq]; ok {
		return false
	}
	newMax := r.maxSeq
	if seq > newMax {
		newMax = seq
	}
	newFloor := saturatingSub(newMax, r.windowSize)
	for b := range r.bits {
		if b < newFloor {
			delete(r.bits, b)
		}
	}
	r.bits[seq] = struct{}{}
	r.maxSeq = newMax
	return true
}

func (r *refReplayWindow) contains(seq uint64) bool {
	_, ok := r.bits[seq]
	return ok
}

func TestReplayWindowMatchesReferenceModel(t *testing.T) {
	const windowSize = 37
	w := NewReplayWindowSize(windowSize)
	ref := newRefReplayWindow(windowSize)
	rng := rand.New(rand.NewSource(0x5EED))

	maxSeen := uint64(0)
	for i := 0; i < 5000; i++ {
		var seq uint64
		switch rng.Intn(100) {
		case 0, 1, 2:
			// New high, sometimes a jump larger than the window.
			step := rng.Intn(200)
			if rng.Intn(4) == 0 {
				step = 200 + rng.Intn(500)
			}
			seq = maxSeen + uint64(step)
		case 3, 4, 5, 6, 7:
			// In-window around the high-water mark, including duplicates.
			seq = maxSeen + uint64(rng.Intn(2*windowSize+1)-windowSize)
			if seq > maxSeen {
				seq = maxSeen
			}
			if rng.Intn(3) == 0 {
				seq = maxSeen
			}
		default:
			// Old or below-floor sequence.
			seq = uint64(rng.Int63n(int64(maxSeen) + 1))
			if rng.Intn(2) == 0 && maxSeen > uint64(windowSize) {
				seq = uint64(rng.Int63n(int64(maxSeen-windowSize) + 1))
			}
		}
		if seq > maxSeen {
			maxSeen = seq
		}

		got := w.Accept(seq)
		want := ref.accept(seq)
		if got != want {
			t.Fatalf("Accept(%d) = %v, reference = %v (maxSeq %d, floor %d)", seq, got, want, ref.maxSeq, saturatingSub(ref.maxSeq, ref.windowSize))
		}
		if w.MaxSeq() != ref.maxSeq {
			t.Fatalf("maxSeq = %d, reference = %d after seq %d", w.MaxSeq(), ref.maxSeq, seq)
		}
		if got, want := w.Floor(), saturatingSub(ref.maxSeq, ref.windowSize); got != want {
			t.Fatalf("floor = %d, reference = %d after seq %d", got, want, seq)
		}
		// Spot-check membership for the new high, its predecessors, and the window
		// edges.
		checks := []uint64{seq, ref.maxSeq, saturatingSub(ref.maxSeq, ref.windowSize)}
		if seq > 0 {
			checks = append(checks, seq-1)
		}
		if seq > 1 {
			checks = append(checks, seq-2)
		}
		if floor := saturatingSub(ref.maxSeq, ref.windowSize); floor < ref.maxSeq {
			checks = append(checks, floor+1)
		}
		for _, check := range checks {
			if check > ref.maxSeq {
				continue
			}
			if got, want := w.Contains(check), ref.contains(check); got != want {
				t.Fatalf("Contains(%d) = %v, reference = %v after seq %d", check, got, want, seq)
			}
		}
	}
}

func TestReplayWindowMatchesReferenceModel64(t *testing.T) {
	// Window 64 puts sequence floor+64 in the high bitmap word; small jumps
	// must shift that bit correctly (this caught a word-crossing shift bug).
	const windowSize = 64
	w := NewReplayWindowSize(windowSize)
	ref := newRefReplayWindow(windowSize)
	rng := rand.New(rand.NewSource(0xC0FFEE))
	maxSeen := uint64(0)

	for i := 0; i < 3000; i++ {
		var seq uint64
		switch rng.Intn(100) {
		case 0, 1, 2:
			// Small jumps (1..80) plus occasional large jumps.
			step := uint64(rng.Intn(80))
			if rng.Intn(5) == 0 {
				step = uint64(1000 + rng.Intn(1000))
			}
			seq = maxSeen + step
		case 3, 4, 5, 6, 7, 8, 9:
			// In-window around the high-water mark, including duplicates.
			seq = maxSeen + uint64(rng.Intn(2*windowSize+1)-windowSize)
			if seq > maxSeen {
				seq = maxSeen
			}
			if rng.Intn(3) == 0 {
				seq = maxSeen
			}
		default:
			// Old or below-floor sequence.
			seq = uint64(rng.Int63n(int64(maxSeen) + 1))
			if rng.Intn(2) == 0 && maxSeen > uint64(windowSize) {
				seq = uint64(rng.Int63n(int64(maxSeen-windowSize) + 1))
			}
		}
		if seq > maxSeen {
			maxSeen = seq
		}

		got := w.Accept(seq)
		want := ref.accept(seq)
		if got != want {
			t.Fatalf("window64 Accept(%d) = %v, reference = %v (maxSeq %d, floor %d)", seq, got, want, ref.maxSeq, saturatingSub(ref.maxSeq, ref.windowSize))
		}
		if w.MaxSeq() != ref.maxSeq || w.Floor() != saturatingSub(ref.maxSeq, ref.windowSize) {
			t.Fatalf("window64 maxSeq/floor = %d/%d, reference %d/%d after seq %d", w.MaxSeq(), w.Floor(), ref.maxSeq, saturatingSub(ref.maxSeq, ref.windowSize), seq)
		}
		checks := []uint64{seq, ref.maxSeq, saturatingSub(ref.maxSeq, ref.windowSize)}
		if seq > 0 {
			checks = append(checks, seq-1)
		}
		if seq > 1 {
			checks = append(checks, seq-2)
		}
		for _, check := range checks {
			if check > ref.maxSeq {
				continue
			}
			if got, want := w.Contains(check), ref.contains(check); got != want {
				t.Fatalf("window64 Contains(%d) = %v, reference = %v after seq %d", check, got, want, seq)
			}
		}
	}
}

// TestIncrementSeqCounterDuplicateDoesNotMutate covers the send-side error path:
// a rejected/duplicate sequence must not advance seqCounter or alter the ledger.
func TestIncrementSeqCounterDuplicateDoesNotMutate(t *testing.T) {
	s := NewHybridKEXState([16]byte{0xAA})

	// Issue seqs 1..5 successfully.
	want := make([]uint64, 5)
	for i := range want {
		seq, err := s.IncrementSeqCounter()
		if err != nil {
			t.Fatalf("IncrementSeqCounter %d: %v", i+1, err)
		}
		want[i] = seq
	}
	for i, seq := range want {
		if seq != uint64(i+1) {
			t.Fatalf("seq %d = %d, want %d", i, seq, i+1)
		}
	}

	// Simulate the only way this error is reachable: the ledger already holds
	// the next sequence while the counter is behind it (counter rollback or a
	// stale ledger from a reused epoch).
	s.seqWindow[6] = struct{}{}
	windowLen := len(s.seqWindow)

	seq, err := s.IncrementSeqCounter()
	if err == nil {
		t.Fatal("expected duplicate/replay error for seq 6")
	}
	if seq != 0 {
		t.Errorf("returned seq %d on error, want 0 (returned value must not be used)", seq)
	}
	if s.seqCounter != 5 {
		t.Errorf("seqCounter = %d after rejected sequence, want 5 (unchanged)", s.seqCounter)
	}
	if len(s.seqWindow) != windowLen {
		t.Errorf("ledger length = %d after rejected sequence, want %d (unchanged)", len(s.seqWindow), windowLen)
	}
	for _, seq := range []uint64{1, 2, 3, 4, 5, 6} {
		if _, ok := s.seqWindow[seq]; !ok {
			t.Errorf("sequence %d missing from ledger after rejection", seq)
		}
	}

	// Removing the inconsistent stale entry must not skip seq 6: the counter
	// was not advanced, so the next call resumes exactly at 6.
	delete(s.seqWindow, 6)
	seq, err = s.IncrementSeqCounter()
	if err != nil {
		t.Fatalf("IncrementSeqCounter after cleanup: %v", err)
	}
	if seq != 6 {
		t.Fatalf("next seq = %d after recovery, want 6 (rejected seq must not be consumed)", seq)
	}
	if s.seqCounter != 6 {
		t.Fatalf("seqCounter = %d after recovery, want 6", s.seqCounter)
	}
	if _, ok := s.seqWindow[6]; !ok {
		t.Fatal("recovered sequence 6 not recorded in ledger")
	}
}

func TestIncrementSeqCounterBoundedLedgerAndUniqueness(t *testing.T) {
	s := NewHybridKEXState([16]byte{0xBB})
	const total = 300
	seen := make(map[uint64]struct{}, total)
	for i := 0; i < total; i++ {
		seq, err := s.IncrementSeqCounter()
		if err != nil {
			t.Fatalf("increment %d: %v", i, err)
		}
		if seq != uint64(i+1) {
			t.Fatalf("increment %d returned %d, want %d", i, seq, i+1)
		}
		if _, dup := seen[seq]; dup {
			t.Fatalf("duplicate nonce %d issued", seq)
		}
		seen[seq] = struct{}{}
	}
	if got := len(s.seqWindow); got != MaxReplayWindow {
		t.Fatalf("ledger length = %d, want %d", got, MaxReplayWindow)
	}
	// Oldest retained nonce is total-MaxReplayWindow+1; everything older evicted.
	if _, ok := s.seqWindow[total-MaxReplayWindow]; ok {
		t.Errorf("stale nonce %d still in ledger after eviction", total-MaxReplayWindow)
	}
	if _, ok := s.seqWindow[total-MaxReplayWindow+1]; !ok {
		t.Errorf("expected nonce %d to be retained", total-MaxReplayWindow+1)
	}
	if _, ok := s.seqWindow[total]; !ok {
		t.Errorf("latest nonce %d missing from ledger", total)
	}
}

func TestIncrementSeqCounterMaxSequenceBoundary(t *testing.T) {
	s := NewHybridKEXState([16]byte{0xDD})
	s.seqCounter = MaxSequenceNumber - 1

	seq, err := s.IncrementSeqCounter()
	if err != nil {
		t.Fatalf("increment at MaxSequenceNumber-1: %v", err)
	}
	if seq != MaxSequenceNumber {
		t.Fatalf("seq = %d, want %d", seq, MaxSequenceNumber)
	}

	seq, err = s.IncrementSeqCounter()
	if !errors.Is(err, ErrSessionExhausted) {
		t.Fatalf("error = %v, want ErrSessionExhausted", err)
	}
	if seq != 0 {
		t.Errorf("returned seq %d on exhaustion, want 0", seq)
	}
	if s.seqCounter != MaxSequenceNumber {
		t.Errorf("seqCounter = %d, want %d (unchanged)", s.seqCounter, MaxSequenceNumber)
	}
}

func TestIncrementSeqCounterOverflowDoesNotWrap(t *testing.T) {
	s := NewHybridKEXState([16]byte{0xCC})
	s.seqCounter = MaxSequenceNumber
	s.seqWindow[MaxSequenceNumber] = struct{}{}

	seq, err := s.IncrementSeqCounter()
	if !errors.Is(err, ErrSessionExhausted) {
		t.Fatalf("error = %v, want ErrSessionExhausted", err)
	}
	if seq != 0 {
		t.Errorf("returned seq %d on exhaustion, want 0", seq)
	}
	if s.seqCounter != MaxSequenceNumber {
		t.Errorf("seqCounter = %d after exhaustion, want %d (unchanged)", s.seqCounter, MaxSequenceNumber)
	}
	if _, ok := s.seqWindow[MaxSequenceNumber]; !ok {
		t.Error("ledger changed on exhaustion")
	}
}

// TestHybridSessionReplayWindowRejectsReplayAndOld covers the opt-in
// integration: DecryptInPlace enforces the window only when configured.
func TestHybridSessionReplayWindowRejectsReplayAndOld(t *testing.T) {
	combined := make([]byte, 32)
	if _, err := rand.Read(combined); err != nil {
		t.Fatalf("rand: %v", err)
	}
	const windowSize = 8
	sess, err := NewHybridSessionWithReplay(combined, []byte("replay-integration-test"), windowSize)
	if err != nil {
		t.Fatalf("NewHybridSessionWithReplay: %v", err)
	}

	seal := func(seq uint64, pt []byte) []byte {
		ct, err := sess.Encrypt(pt, seq)
		if err != nil {
			t.Fatalf("encrypt seq %d: %v", seq, err)
		}
		return ct
	}
	pt := []byte("replay-sensitive payload")

	// High-water mark 100, window 8 -> floor 92.
	ct100 := seal(100, pt)
	ct100Orig := append([]byte(nil), ct100...)
	ptOut, err := sess.DecryptInPlace(ct100, 100)
	if err != nil {
		t.Fatalf("decrypt seq 100: %v", err)
	}
	if !bytes.Equal(ptOut, pt) {
		t.Fatalf("plaintext mismatch: %q != %q", ptOut, pt)
	}

	// Replay of the exact ciphertext must be rejected and leave the buffer intact.
	replayBuf := append([]byte(nil), ct100Orig...)
	if _, err := sess.DecryptInPlace(replayBuf, 100); !errors.Is(err, ErrReplayDetected) {
		t.Fatalf("duplicate seq 100 error = %v, want ErrReplayDetected", err)
	}
	if !bytes.Equal(replayBuf, ct100Orig) {
		t.Fatal("replay rejection modified the caller's ciphertext buffer")
	}

	// In-window gap fill (99) is authentic and new, so it is accepted.
	ct99 := seal(99, pt)
	if _, err := sess.DecryptInPlace(ct99, 99); err != nil {
		t.Fatalf("decrypt gap-fill seq 99: %v", err)
	}

	// Below the floor (91) is rejected even though authentic; the window must
	// not advance or be damaged.
	ct91 := seal(91, pt)
	if _, err := sess.DecryptInPlace(ct91, 91); !errors.Is(err, ErrReplayDetected) {
		t.Fatalf("below-floor seq 91 error = %v, want ErrReplayDetected", err)
	}
	if got := sess.replay.MaxSeq(); got != 100 {
		t.Fatalf("maxSeq = %d after below-floor rejection, want 100", got)
	}
	if got := sess.replay.Floor(); got != 92 {
		t.Fatalf("floor = %d after below-floor rejection, want 92", got)
	}

	// New high 101 advances the window; old seq 91 remains rejected, and the
	// duplicate 100 is still rejected.
	ct101 := seal(101, pt)
	ct101Orig := append([]byte(nil), ct101...)
	if _, err := sess.DecryptInPlace(ct101, 101); err != nil {
		t.Fatalf("decrypt new high seq 101: %v", err)
	}
	if _, err := sess.DecryptInPlace(ct101Orig, 101); !errors.Is(err, ErrReplayDetected) {
		t.Fatalf("duplicate seq 101 error = %v, want ErrReplayDetected", err)
	}
	if _, err := sess.DecryptInPlace(ct91, 91); !errors.Is(err, ErrReplayDetected) {
		t.Fatalf("stale seq 91 after jump error = %v, want ErrReplayDetected", err)
	}
	if got := sess.replay.Floor(); got != 93 {
		t.Fatalf("floor after seq 101 = %d, want 93", got)
	}
}

// TestHybridSessionDefaultNoReplayPreservesBehavior locks in the opt-in: the
// default NewHybridSession still accepts duplicate sequence numbers.
func TestHybridSessionDefaultNoReplayPreservesBehavior(t *testing.T) {
	combined := make([]byte, 32)
	if _, err := rand.Read(combined); err != nil {
		t.Fatalf("rand: %v", err)
	}
	sess, err := NewHybridSession(combined, []byte("no-replay-default"))
	if err != nil {
		t.Fatalf("NewHybridSession: %v", err)
	}
	if sess.replay != nil {
		t.Fatal("default session unexpectedly has a replay window")
	}

	pt := []byte("duplicate allowed by default")
	ct, err := sess.Encrypt(pt, 42)
	if err != nil {
		t.Fatalf("encrypt: %v", err)
	}
	ctOrig := append([]byte(nil), ct...)
	if _, err := sess.DecryptInPlace(ct, 42); err != nil {
		t.Fatalf("first decrypt: %v", err)
	}
	// Second decryption of the same ciphertext/session: previously allowed.
	if _, err := sess.DecryptInPlace(ctOrig, 42); err != nil {
		t.Fatalf("default duplicate decrypt = %v, want nil (behavior preserved)", err)
	}
}

// TestHybridSessionReplayWindowAFXDPReceivePath models the production receive
// path in internal/datapath/afxdp/forwarder_xdp_batch.go: a frame is built with
// a wire header, the payload (ciphertext+tag) is sliced exactly as the forwarder
// does, and DecryptInPlace is called with the header sequence number. Sequence
// numbers come from the send-side HybridKEXState nonce allocator, so the test
// ties the sender nonce counter to the receiver sliding window end to end.
func TestHybridSessionReplayWindowAFXDPReceivePath(t *testing.T) {
	combined := make([]byte, 32)
	if _, err := rand.Read(combined); err != nil {
		t.Fatalf("rand: %v", err)
	}
	sessionInfo := []byte("afxdp-replay-integration")

	send, err := NewHybridSession(combined, sessionInfo)
	if err != nil {
		t.Fatalf("sender session: %v", err)
	}
	recv, err := NewHybridSessionWithReplay(combined, sessionInfo, 16)
	if err != nil {
		t.Fatalf("receiver session: %v", err)
	}

	var src, dst [32]byte
	copy(src[:], []byte("afxdp-src-000000000000000000000000"))
	copy(dst[:], []byte("afxdp-dst-000000000000000000000000"))
	var sid [16]byte
	copy(sid[:], []byte("afxdp-session-id"))

	mkFrame := func(seq uint64, payload []byte) []byte {
		ct, err := send.Encrypt(payload, seq)
		if err != nil {
			t.Fatalf("encrypt seq %d: %v", seq, err)
		}
		h := wire.Header{
			SrcID:     src,
			DstID:     dst,
			SeqNum:    seq,
			SessionID: sid,
			Length:    uint16(len(ct)),
		}
		buf := make([]byte, wire.HeaderSize+len(ct))
		if err := h.Marshal(buf); err != nil {
			t.Fatalf("marshal header: %v", err)
		}
		copy(buf[wire.HeaderSize:], ct)
		return buf
	}
	// Mirrors forwarder_xdp_batch.go: parse header, slice payload, decrypt with hdr.SeqNum.
	receive := func(frame []byte) ([]byte, error) {
		hdr, err := wire.ViewHeader(frame)
		if err != nil {
			return nil, err
		}
		payload := frame[wire.HeaderSize : wire.HeaderSize+int(hdr.Length())]
		return recv.DecryptInPlace(payload, hdr.SeqNum())
	}

	sendState := NewHybridKEXState([16]byte{0xE1})
	const packetCount = 21
	frames := make([][]byte, 0, packetCount)
	origFrames := make([][]byte, 0, packetCount)
	for i := 0; i < packetCount; i++ {
		seq, err := sendState.IncrementSeqCounter()
		if err != nil {
			t.Fatalf("send-side increment %d: %v", i, err)
		}
		frame := mkFrame(seq, []byte("afxdp packet"))
		origFrames = append(origFrames, append([]byte(nil), frame...))
		frames = append(frames, frame)
		if _, err := receive(frame); err != nil {
			t.Fatalf("receive seq %d: %v", seq, err)
		}
	}
	if got := sendState.seqCounter; got != packetCount {
		t.Fatalf("send counter = %d, want %d", got, packetCount)
	}
	if got := recv.replay.MaxSeq(); got != packetCount {
		t.Fatalf("receiver maxSeq = %d, want %d", got, packetCount)
	}

	// Replay the first frame: it is below the window floor (21-16 = 5) and
	// must be rejected without mutating the receiver buffer/window.
	stale := append([]byte(nil), origFrames[0]...)
	staleOrig := append([]byte(nil), stale...)
	if _, err := receive(stale); !errors.Is(err, ErrReplayDetected) {
		t.Fatalf("stale seq %d error = %v, want ErrReplayDetected", 1, err)
	}
	if !bytes.Equal(stale, staleOrig) {
		t.Fatal("below-floor replay modified the caller's frame buffer")
	}
	if got := recv.replay.MaxSeq(); got != packetCount {
		t.Fatalf("maxSeq = %d after stale rejection, want %d", got, packetCount)
	}

	// Replay the newest frame: duplicate within the window, also rejected.
	newest := append([]byte(nil), origFrames[packetCount-1]...)
	newestOrig := append([]byte(nil), newest...)
	if _, err := receive(newest); !errors.Is(err, ErrReplayDetected) {
		t.Fatalf("duplicate newest seq error = %v, want ErrReplayDetected", packetCount)
	}
	if !bytes.Equal(newest, newestOrig) {
		t.Fatal("duplicate replay modified the caller's frame buffer")
	}

	// A fresh sequence after the window advances is accepted.
	fresh := mkFrame(uint64(packetCount+1), []byte("afxdp packet fresh"))
	if _, err := receive(fresh); err != nil {
		t.Fatalf("receive fresh seq %d: %v", packetCount+1, err)
	}
	if got := recv.replay.Floor(); got != (packetCount+1)-16 {
		t.Fatalf("floor after fresh seq = %d, want %d", got, (packetCount+1)-16)
	}
}

// TestHybridSessionReplayWindowRejectsUnauthenticatedWithoutAdvance ensures an
// invalid packet cannot move the high-water mark or prune legitimate sequence
// numbers (the Lean model rejects unauthenticated packets without mutation).
func TestHybridSessionReplayWindowRejectsUnauthenticatedWithoutAdvance(t *testing.T) {
	combined := make([]byte, 32)
	if _, err := rand.Read(combined); err != nil {
		t.Fatalf("rand: %v", err)
	}
	sess, err := NewHybridSessionWithReplay(combined, []byte("auth-test"), 64)
	if err != nil {
		t.Fatalf("NewHybridSessionWithReplay: %v", err)
	}

	if _, err := sess.DecryptInPlace([]byte("not a ciphertext"), 1<<40); !errors.Is(err, ErrAuthenticationFailed) {
		t.Fatalf("error = %v, want ErrAuthenticationFailed", err)
	}
	if got := sess.replay.MaxSeq(); got != 0 {
		t.Fatalf("maxSeq = %d after unauthenticated packet, want 0 (unchanged)", got)
	}
	if got := sess.replay.Floor(); got != 0 {
		t.Fatalf("floor = %d after unauthenticated packet, want 0", got)
	}

	// A valid packet at a much lower seq still works and seeds the window.
	pt := []byte("valid")
	ct, err := sess.Encrypt(pt, 7)
	if err != nil {
		t.Fatalf("encrypt: %v", err)
	}
	out, err := sess.DecryptInPlace(ct, 7)
	if err != nil {
		t.Fatalf("decrypt valid seq 7: %v", err)
	}
	if !bytes.Equal(out, pt) {
		t.Fatalf("plaintext mismatch: %q != %q", out, pt)
	}
	if got := sess.replay.MaxSeq(); got != 7 {
		t.Fatalf("maxSeq = %d, want 7", got)
	}
}
