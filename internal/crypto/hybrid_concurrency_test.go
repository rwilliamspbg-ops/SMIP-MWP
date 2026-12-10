// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright 2026 rwilliamspbg-ops
//
// This file is part of SMIP-MWP.

package crypto

import (
	"bytes"
	"errors"
	"fmt"
	"sync"
	"testing"
)

// TestHybridSessionConcurrentEncryptDecrypt exercises concurrent Encrypt and
// concurrent replay-enabled Decrypt on shared HybridSession values. The send
// path must not share a mutable nonce buffer, and the receive path must not
// mutate the replay window when rejecting duplicates.
func TestHybridSessionConcurrentEncryptDecrypt(t *testing.T) {
	const (
		workers      = 8
		perWorker    = 8
		totalPackets = workers * perWorker // 64, exactly MaxReplayWindow
	)

	combined := bytes.Repeat([]byte{0x42}, 32)
	sessionInfo := []byte("concurrent-encrypt-decrypt")

	for _, replayWindow := range []uint64{0, MaxReplayWindow} {
		t.Run(fmt.Sprintf("replayWindow=%d", replayWindow), func(t *testing.T) {
			sender, err := NewHybridSession(combined, sessionInfo)
			if err != nil {
				t.Fatalf("NewHybridSession: %v", err)
			}

			var receiver *HybridSession
			if replayWindow == 0 {
				receiver, err = NewHybridSession(combined, sessionInfo)
			} else {
				receiver, err = NewHybridSessionWithReplay(combined, sessionInfo, replayWindow)
			}
			if err != nil {
				t.Fatalf("NewHybridSession receiver: %v", err)
			}

			plaintexts := make([][]byte, totalPackets)
			ciphertexts := make([][]byte, totalPackets)
			seqs := make([]uint64, totalPackets)
			for i := range seqs {
				seqs[i] = uint64(i)
				plaintexts[i] = []byte(fmt.Sprintf("packet-%02d", i))
			}

			start := make(chan struct{})
			var wg sync.WaitGroup

			// Concurrent encryption on one sender: this is the path that
			// shares the nonce buffer when sequences are distinct.
			for w := 0; w < workers; w++ {
				wg.Add(1)
				go func(w int) {
					defer wg.Done()
					<-start
					for j := 0; j < perWorker; j++ {
						i := w*perWorker + j
						ct, err := sender.Encrypt(plaintexts[i], seqs[i])
						if err != nil {
							t.Errorf("encrypt seq %d: %v", seqs[i], err)
							return
						}
						ciphertexts[i] = ct
					}
				}(w)
			}
			close(start)
			wg.Wait()

			for i := range ciphertexts {
				if ciphertexts[i] == nil {
					t.Fatalf("missing ciphertext for seq %d", seqs[i])
				}
			}

			// Concurrent decryption on one receiver, including replay-enabled
			// windows. The receiver must accept every unique sequence even when
			// arrivals are reordered within the window.
			for w := 0; w < workers; w++ {
				wg.Add(1)
				go func(w int) {
					defer wg.Done()
					<-start
					for j := 0; j < perWorker; j++ {
						i := w*perWorker + j
						got, err := receiver.Decrypt(ciphertexts[i], seqs[i])
						if err != nil {
							t.Errorf("decrypt seq %d: %v", seqs[i], err)
							return
						}
						if !bytes.Equal(got, plaintexts[i]) {
							t.Errorf("decrypt seq %d: got %q, want %q", seqs[i], got, plaintexts[i])
							return
						}
					}
				}(w)
			}
			wg.Wait()

			if replayWindow == 0 {
				return
			}

			// Replay phase: every original packet is now a duplicate. Concurrent
			// replays must all be rejected, must not modify the caller's buffers,
			// and must leave the window snapshot unchanged.
			before := receiver.replayConcurrencySnapshot()
			duplicates := make([][]byte, totalPackets)
			for i := range duplicates {
				duplicates[i] = append([]byte(nil), ciphertexts[i]...)
			}

			for w := 0; w < workers; w++ {
				wg.Add(1)
				go func(w int) {
					defer wg.Done()
					<-start
					for j := 0; j < perWorker; j++ {
						i := w*perWorker + j
						if _, err := receiver.Decrypt(duplicates[i], seqs[i]); !errors.Is(err, ErrReplayDetected) {
							t.Errorf("replay seq %d: err = %v, want ErrReplayDetected", seqs[i], err)
						}
						if !bytes.Equal(duplicates[i], ciphertexts[i]) {
							t.Errorf("replay seq %d modified caller ciphertext buffer", seqs[i])
						}
					}
				}(w)
			}
			wg.Wait()

			after := receiver.replayConcurrencySnapshot()
			if before != after {
				t.Fatalf("rejected replays mutated the replay window:\n before %+v\n after  %+v", before, after)
			}
		})
	}
}
