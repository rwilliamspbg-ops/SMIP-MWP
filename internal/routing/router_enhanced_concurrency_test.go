// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright 2026 rwilliamspbg-ops
//
// This file is part of SMIP-MWP.

package routing

import (
	"fmt"
	"sync"
	"testing"
)

// TestEnhancedTableConcurrentLPM stresses concurrent LPM additions/lookups.
// EnhancedTable guards lpmEntries with an RWMutex; this test also verifies the
// first longest-match route after concurrent updates.
func TestEnhancedTableConcurrentLPM(t *testing.T) {
	et := NewEnhancedTable(NewTable())

	const (
		writers        = 8
		perWriter      = 200
		readers        = 8
		readsPerReader = 500
	)

	prefixes := make([][]byte, writers)
	prefixIDs := make([][32]byte, writers)
	firstNH := make([][32]byte, writers)

	var wg sync.WaitGroup
	for w := 0; w < writers; w++ {
		prefix := []byte{byte(w + 1), 0x01, 0x02}
		prefixes[w] = prefix
		copy(prefixIDs[w][:], prefix)
		wg.Add(1)
		go func(w int, prefix []byte) {
			defer wg.Done()
			for i := 0; i < perWriter; i++ {
				var nh [32]byte
				copy(nh[:], []byte(fmt.Sprintf("writer-%d-iter-%d", w, i)))
				if i == 0 {
					firstNH[w] = nh
				}
				et.AddLPMRoute(prefix, 24, nh, i)
			}
		}(w, prefix)
	}

	for r := 0; r < readers; r++ {
		wg.Add(1)
		go func(r int) {
			defer wg.Done()
			var dst [32]byte
			for i := 0; i < readsPerReader; i++ {
				switch i % 3 {
				case 0:
					copy(dst[:], prefixIDs[r%writers][:])
				case 1:
					dst[0] = 0xff
				default:
					copy(dst[:], prefixIDs[(r+i)%writers][:])
				}
				_, _, _ = et.LookupLPM(dst)
			}
		}(r)
	}
	wg.Wait()

	for w := 0; w < writers; w++ {
		got, _, ok := et.LookupLPM(prefixIDs[w])
		if !ok || got != firstNH[w] {
			t.Errorf("writer %d final LPM lookup = %x ok=%v, want first %x", w, got, ok, firstNH[w])
		}
	}
}
