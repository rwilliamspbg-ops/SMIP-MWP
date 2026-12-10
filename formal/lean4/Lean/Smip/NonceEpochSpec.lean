import Lake

namespace Smip

/-!!
Nonce-epoch model for the send-side allocator.

Model scope
-----------
This file models the *abstract* bookkeeping of SMIP-MWP's send-side nonce
epoch (`HybridKEXState.seqCounter` / `seqWindow`, see
`internal/crypto/handshake.go`):

* `counter` is the next nonce to hand out (the high-water mark plus one);
* `used` is the ledger of nonces already issued;
* `allocate` returns the current counter, records it, and increments the
  counter;
* `cleanup` empties the ledger but deliberately preserves the counter, exactly
  like `HybridKEXState.Cleanup`.

What this model does *not* cover
-------------------------------
* AEAD nonce construction, key derivation, rekey schedules, or any concrete
  cipher.
* The `2^48 - 1` exhaustion boundary: the model uses unbounded `Nat`, so
  `ErrSessionExhausted` and the `MaxSequenceNumber` cap are covered by the Go
  test `TestIncrementSeqCounterMaxExhaustedNoMutation`, not here.
* The bounded Go ledger: `IncrementSeqCounter` retains only the newest
  `MaxReplayWindow` (64) nonces and evicts the oldest. This model keeps the
  full issued list, which is conservative: it proves freshness against the
  entire history and ignores eviction. Eviction is safe only because the
  counter is monotonic; `Cleanup` clearing the ledger but not the counter is
  what prevents old nonces from being reissued.
* **Cross-epoch / global nonce uniqueness after a real rekey.** The counter
  and ledger are per-session state. Cleanup only preserves the counter within
  the current session/keys; global uniqueness across epochs is guaranteed by
  key rotation or a new session, not by this counter. This is recorded here as
  a residual *operational assumption* and is deliberately not proved by the
  theorems below.
-/

/-- Send-side nonce epoch: next counter plus the ledger of issued nonces. -/
structure NonceEpoch where
  /-- Next nonce to hand out (monotone; never rewound by cleanup). -/
  counter : Nat
  /-- Nonces already issued in this epoch. -/
  used : List Nat
  /-- The ledger contains no duplicates. -/
  used_nodup : used.Nodup
  /-- Every issued nonce is strictly below the next counter. -/
  used_lt_counter : ∀ n, n ∈ used → n < counter

namespace NonceEpoch

/-- The initial epoch: counter 0 and an empty ledger. -/
def initial : NonceEpoch :=
  { counter := 0,
    used := [],
    used_nodup := by simp,
    used_lt_counter := by intro n h; cases h }

/-- The next counter can never already be in the ledger, because every used
nonce is below the counter. -/
theorem counter_not_mem_used (s : NonceEpoch) : s.counter ∉ s.used := by
  intro h
  have hlt := s.used_lt_counter s.counter h
  omega

/-- Allocate the current nonce, record it, and advance the counter by one. -/
def allocate (s : NonceEpoch) : NonceEpoch × Nat := by
  refine ⟨{ counter := s.counter + 1,
            used := s.counter :: s.used,
            used_nodup := ?_,
            used_lt_counter := ?_ }, s.counter⟩
  · exact List.nodup_cons.mpr ⟨s.counter_not_mem_used, s.used_nodup⟩
  · intro n hn
    rw [List.mem_cons] at hn
    rcases hn with rfl | hn
    · omega
    · have hlt := s.used_lt_counter n hn
      omega

/-- The nonce returned by `allocate` is the current counter. -/
theorem allocate_nonce (s : NonceEpoch) : (allocate s).2 = s.counter := rfl

/-- `allocate` increments the counter by exactly one. -/
theorem allocate_counter_inc (s : NonceEpoch) : (allocate s).1.counter = s.counter + 1 := rfl

/-- `allocate` adds the returned nonce to the ledger, in front of the old ones. -/
theorem allocate_used (s : NonceEpoch) : (allocate s).1.used = s.counter :: s.used := rfl

/-- Freshness: the returned nonce was not in the old used set. -/
theorem allocate_nonce_not_in_used (s : NonceEpoch) : (allocate s).2 ∉ s.used :=
  by simpa [allocate] using s.counter_not_mem_used

/-- The ledger produced by `allocate` is duplicate-free. -/
theorem allocate_ledger_nodup (s : NonceEpoch) : ((allocate s).1).used.Nodup :=
  (allocate s).1.used_nodup

/-- The ledger produced by `allocate` is still below the new counter. -/
theorem allocate_ledger_below_counter (s : NonceEpoch) :
    ∀ n, n ∈ ((allocate s).1).used → n < (allocate s).1.counter :=
  (allocate s).1.used_lt_counter

/-- Allocate `k` nonces, returning the final epoch and the nonces in issue order. -/
def allocBatch (s : NonceEpoch) (k : Nat) : NonceEpoch × List Nat :=
  match k with
  | 0 => (s, [])
  | k + 1 =>
    let p := allocate s
    let rest := allocBatch p.1 k
    (rest.1, s.counter :: rest.2)

/-- After `k` allocations the counter has advanced by exactly `k`. -/
theorem allocBatch_counter (s : NonceEpoch) (k : Nat) :
    (allocBatch s k).1.counter = s.counter + k := by
  induction k generalizing s with
  | zero => simp [allocBatch]
  | succ k ih =>
    simp [allocBatch]
    rw [ih (allocate s).1]
    simp [allocate]
    omega

/-- The counter never decreases over a batch of allocations. -/
theorem allocCounter_monotone (s : NonceEpoch) (k : Nat) :
    s.counter ≤ (allocBatch s k).1.counter := by
  rw [allocBatch_counter]
  omega

/-- The counter strictly increases with every additional allocation. -/
theorem allocCounter_strict (s : NonceEpoch) (k : Nat) :
    (allocBatch s k).1.counter < (allocBatch s (k + 1)).1.counter := by
  rw [allocBatch_counter, allocBatch_counter]
  omega

/-- Every nonce issued by a batch is at least the starting counter. -/
theorem mem_allocBatch_ge (s : NonceEpoch) (k : Nat) {n : Nat}
    (h : n ∈ (allocBatch s k).2) : s.counter ≤ n := by
  induction k generalizing s with
  | zero => simp [allocBatch] at h
  | succ k ih =>
    simp [allocBatch, allocate] at h
    rcases h with rfl | h
    · omega
    · have h' := ih (allocate s).1 h
      simp [allocate] at h'
      omega

/-- A batch of issued nonces is duplicate-free (used-set uniqueness within an
epoch). -/
theorem allocBatch_nodup (s : NonceEpoch) (k : Nat) : (allocBatch s k).2.Nodup := by
  induction k generalizing s with
  | zero => simp [allocBatch]
  | succ k ih =>
    dsimp only [allocBatch]
    exact List.nodup_cons.mpr ⟨by
      intro hmem
      have hge := mem_allocBatch_ge (allocate s).1 k hmem
      simp [allocate] at hge
      omega, ih (allocate s).1⟩

/-- The step-index mapping `k ↦ nonce issued at step k` is injective: distinct
steps yield distinct nonces. -/
def nonceAt (s : NonceEpoch) : Nat → Nat
  | 0 => s.counter
  | k + 1 => nonceAt (allocate s).1 k

/-- `nonceAt s k` is exactly the starting counter plus `k`. -/
theorem nonceAt_eq (s : NonceEpoch) (k : Nat) : nonceAt s k = s.counter + k := by
  induction k generalizing s with
  | zero => simp [nonceAt]
  | succ k ih =>
    simp [nonceAt]
    rw [ih (allocate s).1]
    simp [allocate]
    omega

/-- Injectivity of the step-index map within one epoch. -/
theorem nonceAt_injective (s : NonceEpoch) {a b : Nat}
    (h : nonceAt s a = nonceAt s b) : a = b := by
  rw [nonceAt_eq s a, nonceAt_eq s b] at h
  omega

/-- `cleanup` preserves the counter and empties the ledger, mirroring
`HybridKEXState.Cleanup`. -/
def cleanup (s : NonceEpoch) : NonceEpoch :=
  { counter := s.counter,
    used := [],
    used_nodup := by simp,
    used_lt_counter := by intro n h; cases h }

/-- Cleanup preserves the counter (no rewind). -/
theorem cleanup_preserves_counter (s : NonceEpoch) : (cleanup s).counter = s.counter := rfl

/-- Cleanup clears the used-nonce ledger. -/
theorem cleanup_clears_used (s : NonceEpoch) : (cleanup s).used = [] := rfl

/-- After cleanup, the next nonce equals the preserved counter, which is still
above every nonce used before cleanup (hence above the old high-water mark,
the maximum used nonce). -/
theorem cleanup_new_nonce_above_all_used (s : NonceEpoch) (n : Nat) (hn : n ∈ s.used) :
    (allocate (cleanup s)).2 > n := by
  have h := s.used_lt_counter n hn
  simp [cleanup, allocate]
  omega

/-- Cleanup cannot reissue a nonce that was used before cleanup. -/
theorem cleanup_new_nonce_ne_old (s : NonceEpoch) (n : Nat) (hn : n ∈ s.used) :
    (allocate (cleanup s)).2 ≠ n := by
  have h := s.used_lt_counter n hn
  simp [cleanup, allocate]
  omega

/-- After cleanup, every nonce issued by a batch is above every pre-cleanup
nonce, so no pre-cleanup nonce can reappear in the new ledger. -/
theorem cleanup_batch_above_old (s : NonceEpoch) (k n m : Nat)
    (hn : n ∈ (allocBatch (cleanup s) k).2) (hm : m ∈ s.used) :
    m < n := by
  have h1 := mem_allocBatch_ge (cleanup s) k hn
  have h2 := s.used_lt_counter m hm
  simp [cleanup] at h1
  omega

/-- Roadmap name: single allocation is fresh. -/
theorem send_nonce_epoch_fresh (s : NonceEpoch) : (allocate s).2 ∉ s.used :=
  allocate_nonce_not_in_used s

/-- Roadmap name: allocation advances the counter by one. -/
theorem send_nonce_epoch_counter_increments (s : NonceEpoch) :
    (allocate s).1.counter = s.counter + 1 :=
  allocate_counter_inc s

/-- Roadmap name: cleanup keeps the counter. -/
theorem send_nonce_epoch_cleanup_preserves_counter (s : NonceEpoch) :
    (cleanup s).counter = s.counter :=
  cleanup_preserves_counter s

/-- Roadmap name: cleanup cannot reissue a used nonce. -/
theorem send_nonce_epoch_cleanup_no_reuse (s : NonceEpoch) (n : Nat) (hn : n ∈ s.used) :
    (allocate (cleanup s)).2 ≠ n :=
  cleanup_new_nonce_ne_old s n hn

/-- Roadmap name: step-index map is injective within an epoch. -/
theorem send_nonce_epoch_step_injective (s : NonceEpoch) {a b : Nat}
    (h : nonceAt s a = nonceAt s b) : a = b :=
  nonceAt_injective s h

/- Axiom audit: every theorem above should depend only on standard Lean
axioms (`propext`, `Quot.sound`; possibly `Classical.choice`), never on
unproved placeholders or custom axioms. -/
#print axioms allocate_nonce_not_in_used
#print axioms allocBatch_counter
#print axioms allocBatch_nodup
#print axioms nonceAt_eq
#print axioms nonceAt_injective
#print axioms cleanup_preserves_counter
#print axioms cleanup_new_nonce_ne_old
#print axioms cleanup_batch_above_old
#print axioms send_nonce_epoch_step_injective

end NonceEpoch

end Smip