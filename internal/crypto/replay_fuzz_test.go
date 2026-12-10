// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright 2026 rwilliamspbg-ops
//
// This file is part of SMIP-MWP.

package crypto

import (
	"encoding/binary"
	"testing"
)

// bitmapMembers reconstructs the set of sequence numbers recorded in a
// ReplayWindow's two-word bitmap, anchored at its current floor.
func bitmapMembers(s windowSnapshot) map[uint64]struct{} {
	out := make(map[uint64]struct{})
	for word := 0; word < replayWindowWords; word++ {
		v := s.bits[word]
		for bit := 0; bit < 64; bit++ {
			if v&(uint64(1)<<uint(bit)) != 0 {
				out[s.floor+uint64(word*64+bit)] = struct{}{}
			}
		}
	}
	return out
}

func equalUint64Sets(a, b map[uint64]struct{}) bool {
	if len(a) != len(b) {
		return false
	}
	for k := range a {
		if _, ok := b[k]; !ok {
			return false
		}
	}
	return true
}

// encodeSeqs little-endian-encodes sequence numbers for the fuzz corpus.
func encodeSeqs(seqs []uint64) []byte {
	out := make([]byte, 8*len(seqs))
	for i, seq := range seqs {
		binary.LittleEndian.PutUint64(out[8*i:], seq)
	}
	return out
}

// FuzzReplayWindowMatchesReference checks the bitset implementation against
// the map-based reference model used by TestReplayWindowMatchesReferenceModel.
// It compares accept/reject decisions, high-water mark, floor, and the full
// retained set after every step, including no-mutation on rejection.
func FuzzReplayWindowMatchesReference(f *testing.F) {
	f.Add(uint64(64), encodeSeqs(nil))
	f.Add(uint64(64), encodeSeqs([]uint64{0, 1, 2, 3, 4}))
	f.Add(uint64(64), encodeSeqs([]uint64{100, 100, 99, 1000, 999, 36}))
	f.Add(uint64(1), encodeSeqs([]uint64{0, 1, 0, 2}))
	f.Add(uint64(64), encodeSeqs([]uint64{^uint64(0), ^uint64(0) - 1, ^uint64(0) - 2}))
	f.Fuzz(func(t *testing.T, windowSize uint64, data []byte) {
		if windowSize == 0 {
			windowSize = 1
		}
		if windowSize > MaxReplayWindow {
			windowSize = MaxReplayWindow
		}
		n := len(data) / 8
		seqs := make([]uint64, n)
		for i := range seqs {
			seqs[i] = binary.LittleEndian.Uint64(data[8*i:])
		}
		if len(seqs) > 256 {
			seqs = seqs[:256]
		}

		w := NewReplayWindowSize(windowSize)
		ref := newRefReplayWindow(windowSize)

		for i, seq := range seqs {
			before := w.snapshot()
			got := w.Accept(seq)
			want := ref.accept(seq)
			if got != want {
				t.Fatalf("step %d: Accept(%d) = %v, reference = %v (window %d)", i, seq, got, want, windowSize)
			}
			if !got && !before.equal(w) {
				t.Fatalf("step %d: rejection of %d mutated the window:\n before %+v\n after  %+v", i, seq, before, w.snapshot())
			}
			if got, want := w.MaxSeq(), ref.maxSeq; got != want {
				t.Fatalf("step %d seq %d: maxSeq = %d, reference = %d", i, seq, got, want)
			}
			if got, want := w.Floor(), saturatingSub(ref.maxSeq, windowSize); got != want {
				t.Fatalf("step %d seq %d: floor = %d, reference = %d", i, seq, got, want)
			}
			if got, want := bitmapMembers(w.snapshot()), ref.bits; !equalUint64Sets(got, want) {
				t.Fatalf("step %d seq %d: retained set mismatch\n got  %v\n want %v", i, seq, got, want)
			}
		}
	})
}
