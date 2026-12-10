package crypto

import (
	"errors"
	"testing"
)

// copyLedger returns a snapshot of the send-nonce ledger.
func copyLedger(w map[uint64]struct{}) map[uint64]struct{} {
	out := make(map[uint64]struct{}, len(w))
	for n := range w {
		out[n] = struct{}{}
	}
	return out
}

// sameLedger reports whether got and want contain exactly the same nonces.
func sameLedger(got, want map[uint64]struct{}) bool {
	if len(got) != len(want) {
		return false
	}
	for n := range want {
		if _, ok := got[n]; !ok {
			return false
		}
	}
	return true
}

// TestCleanupPreservesCounterAndDoesNotReissueNonces verifies that Cleanup
// empties the used-nonce ledger but leaves the send counter monotonic, so
// post-cleanup nonces are strictly above every pre-cleanup nonce and cannot
// collide with it. This is the send-side counterpart of the Lean model in
// Lean/Smip/NonceEpochSpec.lean.
func TestCleanupPreservesCounterAndDoesNotReissueNonces(t *testing.T) {
	const preCleanups = MaxReplayWindow + 8 // force ledger eviction before Cleanup
	const postCleanups = 32

	s := NewHybridKEXState([16]byte{0x51})
	preNonces := make([]uint64, 0, preCleanups)
	for i := 0; i < preCleanups; i++ {
		seq, err := s.IncrementSeqCounter()
		if err != nil {
			t.Fatalf("pre-cleanup increment %d: %v", i, err)
		}
		preNonces = append(preNonces, seq)
	}
	if s.seqCounter != uint64(preCleanups) {
		t.Fatalf("seqCounter = %d after %d increments, want %d",
			s.seqCounter, preCleanups, preCleanups)
	}

	// Sanity: the ledger is full of the most recent nonces, all below the
	// high-water mark.
	if len(s.seqWindow) != MaxReplayWindow {
		t.Fatalf("ledger length = %d, want %d", len(s.seqWindow), MaxReplayWindow)
	}
	oldestRetained := uint64(preCleanups - MaxReplayWindow + 1)
	if _, ok := s.seqWindow[oldestRetained]; !ok {
		t.Fatalf("oldest retained nonce %d missing", oldestRetained)
	}
	if _, ok := s.seqWindow[oldestRetained-1]; ok {
		t.Errorf("evicted nonce %d still present in ledger", oldestRetained-1)
	}

	s.Cleanup()

	// Cleanup must clear the ledger but deliberately not rewind the counter.
	if len(s.seqWindow) != 0 {
		t.Fatalf("ledger not cleared by Cleanup: %d entries", len(s.seqWindow))
	}
	if s.seqCounter != uint64(preCleanups) {
		t.Fatalf("Cleanup rewound seqCounter: got %d, want %d",
			s.seqCounter, preCleanups)
	}

	postNonces := make([]uint64, 0, postCleanups)
	for i := 0; i < postCleanups; i++ {
		seq, err := s.IncrementSeqCounter()
		if err != nil {
			t.Fatalf("post-cleanup increment %d: %v", i, err)
		}
		for _, old := range preNonces {
			if seq <= old {
				t.Fatalf("post-cleanup nonce %d not greater than pre-cleanup nonce %d (counter=%d)",
					seq, old, s.seqCounter)
			}
		}
		for _, prev := range postNonces {
			if seq == prev {
				t.Fatalf("duplicate post-cleanup nonce %d", seq)
			}
		}
		postNonces = append(postNonces, seq)

		// The ledger must only ever hold post-cleanup nonces, and all of them
		// must be above the pre-cleanup high-water mark.
		for n := range s.seqWindow {
			if n <= preNonces[len(preNonces)-1] {
				t.Errorf("ledger contains nonce %d from the pre-cleanup epoch", n)
			}
			for _, old := range preNonces {
				if n == old {
					t.Errorf("post-cleanup ledger reissued nonce %d", n)
				}
			}
		}
	}

	if want := uint64(preCleanups + postCleanups); s.seqCounter != want {
		t.Fatalf("seqCounter after Cleanup+%d increments = %d, want %d",
			postCleanups, s.seqCounter, want)
	}
	for i, seq := range postNonces {
		if seq != uint64(preCleanups+i+1) {
			t.Errorf("post-cleanup nonce[%d] = %d, want %d", i, seq, preCleanups+i+1)
		}
	}

	// Final ledger: exactly the newest post-cleanup nonces, none stale.
	if len(s.seqWindow) != postCleanups {
		t.Fatalf("final ledger length = %d, want %d", len(s.seqWindow), postCleanups)
	}
	for n := range s.seqWindow {
		reused := false
		for _, old := range preNonces {
			if n == old {
				reused = true
				break
			}
		}
		if reused {
			t.Errorf("final ledger still contains pre-cleanup nonce %d", n)
		}
	}
}

// TestIncrementSeqCounterDuplicateNoMutation checks the defensive duplicate
// path: with an inconsistent state (counter = 5 but 6 already in the ledger),
// the call must fail without mutating the counter or evicting/inserting any
// ledger entry.
func TestIncrementSeqCounterDuplicateNoMutation(t *testing.T) {
	s := NewHybridKEXState([16]byte{0x52})

	// Build a consistent prefix 1..5, then corrupt the state: the counter is
	// 5 but 6 is already recorded as used.
	for i := 0; i < 5; i++ {
		if _, err := s.IncrementSeqCounter(); err != nil {
			t.Fatalf("increment %d: %v", i, err)
		}
	}
	if s.seqCounter != 5 {
		t.Fatalf("seqCounter = %d, want 5", s.seqCounter)
	}
	s.seqWindow[6] = struct{}{}

	before := copyLedger(s.seqWindow)
	if len(before) != 6 {
		t.Fatalf("ledger size = %d, want 6 (5 used + planted 6)", len(before))
	}

	seq, err := s.IncrementSeqCounter()
	if err == nil {
		t.Fatalf("IncrementSeqCounter with duplicate in ledger succeeded, returned %d", seq)
	}
	if seq != 0 {
		t.Errorf("returned seq = %d on duplicate rejection, want 0", seq)
	}
	if s.seqCounter != 5 {
		t.Errorf("seqCounter = %d after rejected duplicate, want 5 (unchanged)", s.seqCounter)
	}
	if !sameLedger(s.seqWindow, before) {
		t.Errorf("ledger mutated by rejected duplicate:\n before: %v\n  after: %v",
			before, s.seqWindow)
	}
}

// TestIncrementSeqCounterMaxExhaustedNoMutation checks that hitting
// MaxSequenceNumber returns ErrSessionExhausted with seq 0 and leaves both the
// counter and the ledger exactly unchanged.
func TestIncrementSeqCounterMaxExhaustedNoMutation(t *testing.T) {
	s := NewHybridKEXState([16]byte{0x53})
	s.seqCounter = MaxSequenceNumber
	s.seqWindow[MaxSequenceNumber] = struct{}{}
	s.seqWindow[MaxSequenceNumber-1] = struct{}{}

	before := copyLedger(s.seqWindow)
	if len(before) != 2 {
		t.Fatalf("ledger size = %d, want 2", len(before))
	}

	seq, err := s.IncrementSeqCounter()
	if !errors.Is(err, ErrSessionExhausted) {
		t.Fatalf("error = %v, want ErrSessionExhausted", err)
	}
	if seq != 0 {
		t.Errorf("returned seq = %d on exhaustion, want 0", seq)
	}
	if s.seqCounter != MaxSequenceNumber {
		t.Errorf("seqCounter = %d after exhaustion, want %d (unchanged)",
			s.seqCounter, MaxSequenceNumber)
	}
	if !sameLedger(s.seqWindow, before) {
		t.Errorf("ledger mutated by exhaustion:\n before: %v\n  after: %v",
			before, s.seqWindow)
	}
	if _, ok := s.seqWindow[MaxSequenceNumber]; !ok {
		t.Error("MaxSequenceNumber missing from ledger after exhaustion")
	}
}
