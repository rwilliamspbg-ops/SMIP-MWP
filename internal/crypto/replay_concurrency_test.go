// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright 2026 rwilliamspbg-ops
//
// This file is part of SMIP-MWP.

package crypto

import (
	"bytes"
	"crypto/rand"
	"errors"
	"strconv"
	"sync"
	"testing"
)

// replayConcurrentJob is one packet to decrypt concurrently. buffer is the
// caller-visible ciphertext; DecryptInPlace writes the plaintext back into it
// on success, so the rejection phase gives every job its own copy of the
// original ciphertext to check for post-rejection mutation.
type replayConcurrentJob struct {
	seq    uint64
	buffer []byte
}

// replayConcurrentResult is the outcome of one decryption. value is whatever
// DecryptInPlace returned as plaintext (the decrypted caller buffer on success).
type replayConcurrentResult[T any] struct {
	seq   uint64
	value T
	err   error
}

// replayConcurrentRun runs fn over jobs with a fixed worker pool. A start gate
// is released only after every worker is blocked on it, so each batch really
// runs concurrently. Results are written to distinct indices, which is
// race-free without additional locking. fn must not call t.Fatalf: outcomes
// are collected and asserted by the caller after the WaitGroup completes.
func replayConcurrentRun[T any](
	jobs []replayConcurrentJob,
	workers int,
	fn func(replayConcurrentJob) (T, error),
) []replayConcurrentResult[T] {
	if workers > len(jobs) {
		workers = len(jobs)
	}
	if workers < 1 {
		workers = 1
	}

	type indexedJob struct {
		index int
		job   replayConcurrentJob
	}
	jobCh := make(chan indexedJob)
	start := make(chan struct{})
	ready := make(chan struct{}, workers)

	results := make([]replayConcurrentResult[T], len(jobs))
	var wg sync.WaitGroup
	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			ready <- struct{}{}
			<-start
			for job := range jobCh {
				value, err := fn(job.job)
				results[job.index] = replayConcurrentResult[T]{
					seq:   job.job.seq,
					value: value,
					err:   err,
				}
			}
		}()
	}
	for w := 0; w < workers; w++ {
		<-ready
	}
	close(start)

	go func() {
		defer close(jobCh)
		for i, job := range jobs {
			jobCh <- indexedJob{index: i, job: job}
		}
	}()
	wg.Wait()
	return results
}

// replayConcurrencyWindowState is a consistent snapshot of the receiver window.
type replayConcurrencyWindowState struct {
	maxSeq      uint64
	floor       uint64
	windowSize  uint64
	initialized bool
	bits        [replayWindowWords]uint64
}

// replayConcurrencySnapshot locks the session's replay mutex so the bitmap and
// high-water mark cannot be observed mid-update by a concurrent decryptor.
func (s *HybridSession) replayConcurrencySnapshot() replayConcurrencyWindowState {
	s.replayMu.Lock()
	defer s.replayMu.Unlock()
	w := s.replay
	return replayConcurrencyWindowState{
		maxSeq:      w.maxSeq,
		floor:       w.floor,
		windowSize:  w.windowSize,
		initialized: w.initialized,
		bits:        w.bits,
	}
}

// replayConcurrencyContains reports whether seq is recorded, under the same
// lock DecryptInPlace holds while updating the window.
func (s *HybridSession) replayConcurrencyContains(seq uint64) bool {
	s.replayMu.Lock()
	defer s.replayMu.Unlock()
	return s.replay.Contains(seq)
}

// TestHybridSessionReplayConcurrentUniqueAndReplay exercises the opt-in
// replay-enabled DecryptInPlace path under concurrency:
//
//  1. 256 uniquely sequenced packets (0..255) with distinct payloads are
//     encrypted and pre-flight verified with the paired no-replay sender.
//  2. All 256 unique ciphertexts are decrypted concurrently in ascending
//     batches of 64, each batch released by a barrier and emitted in reverse
//     sequence order (new high first, then descending in-window gap fills). A
//     single 256-way barrier is not usable here: the receiver window is only
//     64 deep, so whichever high packet is accepted first moves the floor to
//     191 and packets 0..190 decrypting afterwards would be rejected as
//     below-floor. Within a 64-packet batch every sequence lies in the window
//     defined by that batch's own high-water mark (floor == batch start), so
//     all 256 unique packets are accepted regardless of intra-batch order.
//  3. All 256 original ciphertexts are then decrypted concurrently behind a
//     second barrier. Sequences 191..255 are in-window duplicates and 0..190
//     are below-floor stale packets; every call must return ErrReplayDetected
//     and leave both the caller buffer and the window unchanged.
//
// The test relies on the documented opt-in guarantee that a rejected packet
// is authenticated on a scratch copy and never advances or prunes the window.
func TestHybridSessionReplayConcurrentUniqueAndReplay(t *testing.T) {
	const (
		packetCount = 256
		windowSize  = 64
		batchSize   = 64
		workerCount = 16
	)

	combined := make([]byte, 32)
	if _, err := rand.Read(combined); err != nil {
		t.Fatalf("rand.Read: %v", err)
	}
	sessionInfo := []byte("concurrent-replay-window-regression")

	sender, err := NewHybridSession(combined, sessionInfo)
	if err != nil {
		t.Fatalf("NewHybridSession (sender): %v", err)
	}
	receiver, err := NewHybridSessionWithReplay(combined, sessionInfo, windowSize)
	if err != nil {
		t.Fatalf("NewHybridSessionWithReplay (receiver, window %d): %v", windowSize, err)
	}
	if receiver.replay == nil {
		t.Fatal("receiver session unexpectedly has no replay window")
	}

	type testPacket struct {
		seq        uint64
		plaintext  []byte
		ciphertext []byte
	}
	packets := make([]testPacket, packetCount)
	originals := make([][]byte, packetCount)
	seen := make(map[string]struct{}, packetCount)

	for i := range packets {
		seq := uint64(i)
		plaintext := []byte("concurrent-replay-packet-" + strconv.Itoa(i))
		ciphertext, err := sender.Encrypt(plaintext, seq)
		if err != nil {
			t.Fatalf("encrypt seq %d: %v", seq, err)
		}
		if want := len(plaintext) + TagSize; len(ciphertext) != want {
			t.Fatalf("seq %d: ciphertext length = %d, want %d", seq, len(ciphertext), want)
		}
		key := string(ciphertext)
		if _, dup := seen[key]; dup {
			t.Fatalf("seq %d: ciphertext collides with an earlier sequence", seq)
		}
		seen[key] = struct{}{}
		packets[i] = testPacket{seq: seq, plaintext: plaintext, ciphertext: ciphertext}
		// Keep the original ciphertext for the rejection phase: a successful
		// in-place decryption rewrites the caller buffer with plaintext.
		originals[i] = append([]byte(nil), ciphertext...)
	}

	// Pre-flight verify every ciphertext authenticates under the shared keys
	// with the paired no-replay session. This touches no receiver window state.
	for i := range packets {
		got, err := sender.Decrypt(packets[i].ciphertext, packets[i].seq)
		if err != nil {
			t.Fatalf("pre-flight decrypt seq %d: %v", i, err)
		}
		if !bytes.Equal(got, packets[i].plaintext) {
			t.Fatalf("pre-flight decrypt seq %d: plaintext mismatch", i)
		}
	}

	// Phase 1: decrypt every unique ciphertext concurrently in ascending
	// batches of windowSize. Each batch is fully concurrent behind a barrier,
	// and the WaitGroup in replayConcurrentRun completes the batch before the
	// next starts, so the window cannot move past the current batch while its
	// packets are still in flight. Jobs within a batch are emitted in reverse
	// sequence order so the first acceptance is the batch maximum followed by
	// descending in-window gap fills; every sequence in the batch is still in
	// the window defined by that maximum (floor == batch start).
	uniqueBySeq := make([]replayConcurrentResult[[]byte], packetCount)
	for batchStart := 0; batchStart < packetCount; batchStart += batchSize {
		end := batchStart + batchSize
		if end > packetCount {
			end = packetCount
		}
		jobs := make([]replayConcurrentJob, 0, end-batchStart)
		for i := end - 1; i >= batchStart; i-- {
			// Private copy per job: a successful decryption replaces the
			// ciphertext with plaintext in the caller buffer.
			jobs = append(jobs, replayConcurrentJob{
				seq:    packets[i].seq,
				buffer: append([]byte(nil), packets[i].ciphertext...),
			})
		}
		results := replayConcurrentRun(jobs, workerCount, func(job replayConcurrentJob) ([]byte, error) {
			return receiver.DecryptInPlace(job.buffer, job.seq)
		})
		for _, result := range results {
			uniqueBySeq[result.seq] = result
		}
	}

	// Assert the whole unique phase after the workers exit; no goroutine calls
	// t.Fatalf and every failure is attributed to its sequence number.
	for seq := uint64(0); seq < packetCount; seq++ {
		result := uniqueBySeq[seq]
		if result.err != nil {
			t.Fatalf("unique seq %d: unexpected decryption error: %v", seq, result.err)
		}
		if !bytes.Equal(result.value, packets[seq].plaintext) {
			t.Fatalf("unique seq %d: plaintext mismatch", seq)
		}
	}

	// The unique phase must establish the high-water mark at 255 with the
	// 64-deep floor at 191 (the floor is inclusive), retaining 191..255 and
	// pruning 0..190.
	afterUnique := receiver.replayConcurrencySnapshot()
	if want := uint64(packetCount - 1); afterUnique.maxSeq != want {
		t.Fatalf("window maxSeq = %d after unique phase, want %d", afterUnique.maxSeq, want)
	}
	if want := uint64(packetCount-1) - windowSize; afterUnique.floor != want {
		t.Fatalf("window floor = %d after unique phase, want %d", afterUnique.floor, want)
	}
	if afterUnique.windowSize != windowSize {
		t.Fatalf("window size = %d after unique phase, want %d", afterUnique.windowSize, windowSize)
	}
	if !afterUnique.initialized {
		t.Fatal("window not initialized after unique phase")
	}
	if !receiver.replayConcurrencyContains(uint64(packetCount - 1)) {
		t.Error("window does not contain the high-water mark 255")
	}
	if !receiver.replayConcurrencyContains(uint64(packetCount-1) - windowSize) {
		t.Errorf("window does not contain the inclusive floor %d", uint64(packetCount-1)-windowSize)
	}
	if receiver.replayConcurrencyContains(uint64(packetCount-1) - windowSize - 1) {
		t.Errorf("window contains below-floor seq %d after unique phase", uint64(packetCount-1)-windowSize-1)
	}

	// Phase 2: concurrently replay every original ciphertext behind a second
	// barrier. Sequences 191..255 are in-window duplicates; 0..190 are
	// below-floor stale packets. Every rejection must leave the caller buffer
	// and the window untouched.
	floor := afterUnique.floor
	duplicateJobs := make([]replayConcurrentJob, packetCount)
	for i := range originals {
		duplicateJobs[i] = replayConcurrentJob{
			seq:    uint64(i),
			buffer: append([]byte(nil), originals[i]...),
		}
	}
	duplicateResults := replayConcurrentRun(duplicateJobs, workerCount*2, func(job replayConcurrentJob) ([]byte, error) {
		return receiver.DecryptInPlace(job.buffer, job.seq)
	})

	belowFloor, inWindowDuplicates := 0, 0
	for i, result := range duplicateResults {
		seq := uint64(i)
		if !errors.Is(result.err, ErrReplayDetected) {
			t.Errorf("replay seq %d: error = %v, want ErrReplayDetected", seq, result.err)
			continue
		}
		if !bytes.Equal(duplicateJobs[i].buffer, originals[i]) {
			t.Errorf("rejected seq %d modified the caller's ciphertext buffer", seq)
		}
		if seq < floor {
			belowFloor++
		} else {
			inWindowDuplicates++
		}
	}
	if want := int(floor); belowFloor != want {
		t.Errorf("below-floor rejections = %d, want %d (seqs 0..%d)", belowFloor, want, floor-1)
	}
	if want := packetCount - int(floor); inWindowDuplicates != want {
		t.Errorf("in-window duplicate rejections = %d, want %d (seqs %d..%d)", inWindowDuplicates, want, floor, packetCount-1)
	}

	// The contract under test: rejections must not mutate the window at all.
	afterReplay := receiver.replayConcurrencySnapshot()
	if afterReplay != afterUnique {
		t.Fatalf("window mutated by rejected replays:\n before %+v\n after  %+v", afterUnique, afterReplay)
	}

	// Control, run after the no-mutation assertion above: rejections must not
	// stall the window, so a genuinely new high sequence is still accepted.
	freshPlaintext := []byte("concurrent replay control packet")
	freshCiphertext, err := sender.Encrypt(freshPlaintext, uint64(packetCount))
	if err != nil {
		t.Fatalf("encrypt control seq %d: %v", packetCount, err)
	}
	freshBuffer := append([]byte(nil), freshCiphertext...)
	freshPlaintextOut, err := receiver.DecryptInPlace(freshBuffer, uint64(packetCount))
	if err != nil {
		t.Fatalf("control new-high seq %d after replays: %v", packetCount, err)
	}
	if !bytes.Equal(freshPlaintextOut, freshPlaintext) {
		t.Fatalf("control seq %d: plaintext mismatch", packetCount)
	}
	afterControl := receiver.replayConcurrencySnapshot()
	if want := uint64(packetCount); afterControl.maxSeq != want {
		t.Errorf("control window maxSeq = %d, want %d", afterControl.maxSeq, want)
	}
	if want := uint64(packetCount) - windowSize; afterControl.floor != want {
		t.Errorf("control window floor = %d, want %d", afterControl.floor, want)
	}
}
