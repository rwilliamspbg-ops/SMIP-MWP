namespace Smip

/-!
Abstract per-session replay/nonce state machine.

This is a **protocol model**, not a proof about a specific ML-KEM/AEAD
implementation, key schedule, or Go code path. It captures the sequence-number
bookkeeping an authenticated datapath must perform:

* a receiver-side sliding window that rejects unauthenticated packets,
  duplicates, and old sequence numbers; and
* a sender-side counter that hands out monotonically increasing nonces and
  remembers which nonces have been used.

No claim is made about any concrete cipher's nonce-misuse resistance, key
evolution, or rekeying policy; those are abstract here. The only properties
proved are about these abstract state transitions.

The replay window is a sliding window over natural-number sequence numbers:
`maxSeq` is the high-water mark (largest accepted sequence number), `bits` is
the set of sequence numbers in the current window that have been seen, and
`windowSize` is the window depth. A packet is accepted only when it is
authenticated, not a duplicate, and not below the floor `maxSeq - windowSize`.
The subtraction is total (saturating), so no side condition such as
`maxSeq ≥ windowSize` is needed.

Lean 4.30's core library in this environment does not ship `Finset`, and the
project has no Mathlib dependency, so `Smip.Finset` is a minimal abstract
finite-set model (duplicate-free list) providing just membership, insertion,
and filtering. It is used only as the window's set of seen sequence numbers.
-/

/-- A finite set of elements of `α`, modeled as a duplicate-free list.

This stands in for the standard library's `Finset`; the environment's core
Lean does not provide it and adding a Mathlib dependency is out of scope. -/
structure Finset (α : Type) where
  toList : List α
  nodup : toList.Nodup

namespace Finset

variable {α : Type} [DecidableEq α]

/-- Membership in the abstract finite set. -/
def mem (s : Finset α) (a : α) : Prop := a ∈ s.toList

/-- Insert an element, leaving the set unchanged if it is already present. -/
def insert (s : Finset α) (a : α) : Finset α :=
  if h : a ∈ s.toList then s
  else { toList := a :: s.toList, nodup := List.nodup_cons.mpr ⟨h, s.nodup⟩ }

/-- Filter a finite set by a proposition. -/
def filter (s : Finset α) (p : α → Prop) [DecidablePred p] : Finset α :=
  { toList := s.toList.filter (fun a => decide (p a)),
    nodup := s.nodup.filter (fun a => decide (p a)) }

theorem mem_insert (s : Finset α) (a b : α) :
    mem (insert s a) b ↔ b = a ∨ mem s b := by
  unfold mem insert
  split
  · constructor
    · intro hb; exact Or.inr hb
    · intro h; rcases h with rfl | hb
      · assumption
      · exact hb
  · simp only [List.mem_cons]

omit [DecidableEq α] in
theorem mem_filter (s : Finset α) (p : α → Prop) [DecidablePred p] (a : α) :
    mem (filter s p) a ↔ mem s a ∧ p a := by
  simp only [mem, filter, List.mem_filter, decide_eq_true_eq]

instance (s : Finset α) (a : α) : Decidable (mem s a) :=
  decidable_of_iff (a ∈ s.toList) Iff.rfl

end Finset

/-- Per-session replay window. -/
structure ReplayWindow where
  /-- Highest sequence number accepted so far. -/
  maxSeq : Nat
  /-- Sequence numbers in the current window that have been seen. -/
  bits : Finset Nat
  /-- Sliding-window depth. -/
  windowSize : Nat
  windowSize_pos : 0 < windowSize
  /-- The window never tracks sequence numbers above the high-water mark. -/
  bits_le_maxSeq : ∀ b, Finset.mem bits b → b ≤ maxSeq

namespace ReplayWindow

/-- Lowest sequence number still accepted: the saturating difference
    `maxSeq - windowSize`. -/
def floor (w : ReplayWindow) : Nat := w.maxSeq - w.windowSize

end ReplayWindow

/-- Advance the window so that it contains `n`, inserting it and pruning every
    old bit below the new floor `max' - windowSize`, where `max' = max maxSeq n`.

    For a new high sequence (`maxSeq < n`) this advances `maxSeq` to `n` and
    uses the new floor `n - windowSize`; for an in-window gap fill (`n ≤ maxSeq`)
    the high-water mark is unchanged and the existing floor is kept. -/
def accept (w : ReplayWindow) (n : Nat) : ReplayWindow :=
  let max' := max w.maxSeq n
  let bits' := Finset.insert (Finset.filter w.bits (fun b => max' - w.windowSize ≤ b)) n
  { maxSeq := max',
    bits := bits',
    windowSize := w.windowSize,
    windowSize_pos := w.windowSize_pos,
    bits_le_maxSeq := by
      intro b hb
      rw [Finset.mem_insert] at hb
      rcases hb with rfl | hb
      · exact Nat.le_max_right w.maxSeq _
      · rw [Finset.mem_filter] at hb
        exact Nat.le_trans (w.bits_le_maxSeq b hb.1) (Nat.le_max_left w.maxSeq _) }

/-- Process one packet. Returns the updated window and `true` iff the packet was
    accepted. Unauthenticated packets, duplicates (`n ∈ bits`), and packets below
    the sliding-window floor are rejected and leave the state unchanged. -/
def recvPacket (w : ReplayWindow) (n : Nat) (authenticated : Bool) : ReplayWindow × Bool :=
  if !authenticated then (w, false)
  else if Finset.mem w.bits n then (w, false)
  else if n < w.floor then (w, false)
  else (accept w n, true)

/-- Unauthenticated packets are always rejected without changing state. -/
theorem recvPacket_reject_unsigned (w : ReplayWindow) (n : Nat) :
    recvPacket w n false = (w, false) := by
  simp [recvPacket]

/-- Duplicates are rejected without changing state. -/
theorem recvPacket_reject_duplicate (w : ReplayWindow) (n : Nat)
    (h : Finset.mem w.bits n) :
    recvPacket w n true = (w, false) := by
  simp [recvPacket, h]

/-- Sequence numbers below the sliding-window floor are rejected without
    changing state. -/
theorem recvPacket_reject_below_floor (w : ReplayWindow) (n : Nat)
    (h : n < w.floor) :
    recvPacket w n true = (w, false) := by
  by_cases hmem : Finset.mem w.bits n
  · simp [recvPacket, hmem]
  · simp [recvPacket, hmem, h]

/-- An accepted, non-duplicate packet at or above the floor is admitted and the
    window advanced to `accept w n`. -/
theorem recvPacket_accept (w : ReplayWindow) (n : Nat)
    (hnotmem : ¬ Finset.mem w.bits n) (hfloor : w.floor ≤ n) :
    recvPacket w n true = (accept w n, true) := by
  have hnlt : ¬ n < w.floor := by omega
  simp [recvPacket, hnotmem, hnlt]

/-- Accepting a new high sequence advances the high-water mark to `n`. -/
theorem accept_maxSeq_of_high (w : ReplayWindow) (n : Nat) (h : w.maxSeq < n) :
    (accept w n).maxSeq = n := by
  simp [accept, Nat.max_eq_right (Nat.le_of_lt h)]

/-- The new high sequence is recorded in the window. -/
theorem accept_mem (w : ReplayWindow) (n : Nat) :
    Finset.mem (accept w n).bits n := by
  simp [accept, Finset.mem_insert]

/-- Accepting a high sequence moves the floor to `n - windowSize`. -/
theorem accept_floor_of_high (w : ReplayWindow) (n : Nat) (h : w.maxSeq < n) :
    (accept w n).floor = n - w.windowSize := by
  simp [ReplayWindow.floor, accept, Nat.max_eq_right (Nat.le_of_lt h)]

/-- Accepting a high sequence prunes every old bit below the new floor. -/
theorem accept_prunes (w : ReplayWindow) (n b : Nat) (hhigh : w.maxSeq < n)
    (hbelow : b < n - w.windowSize) :
    ¬ Finset.mem (accept w n).bits b := by
  have hbits : (accept w n).bits =
      Finset.insert (Finset.filter w.bits (fun b => n - w.windowSize ≤ b)) n := by
    simp [accept, Nat.max_eq_right (Nat.le_of_lt hhigh)]
  rw [hbits]
  intro hb'
  rw [Finset.mem_insert] at hb'
  rcases hb' with rfl | hb'
  · omega
  · rw [Finset.mem_filter] at hb'
    omega

/-- The window size is preserved by acceptance. -/
theorem accept_preserves_windowSize (w : ReplayWindow) (n : Nat) :
    (accept w n).windowSize = w.windowSize := by
  simp [accept]

/-- Every bit of an accepted window stays within the new high-water mark. -/
theorem accept_bits_le_maxSeq (w : ReplayWindow) (n : Nat) :
    ∀ b, Finset.mem (accept w n).bits b → b ≤ (accept w n).maxSeq :=
  (accept w n).bits_le_maxSeq

/-- Combined acceptance spec for a new high sequence: the packet is accepted,
    `maxSeq` advances, `n` is recorded, and old bits below the new floor are
    pruned. -/
theorem recvPacket_accept_high (w : ReplayWindow) (n : Nat)
    (hhigh : w.maxSeq < n) (hnotmem : ¬ Finset.mem w.bits n) :
    (recvPacket w n true).1 = accept w n ∧
    (recvPacket w n true).2 = true ∧
    (recvPacket w n true).1.maxSeq = n ∧
    Finset.mem (recvPacket w n true).1.bits n ∧
    (∀ b, Finset.mem w.bits b → b < n - w.windowSize →
      ¬ Finset.mem (recvPacket w n true).1.bits b) := by
  have hfloor : w.floor ≤ n := by
    simp [ReplayWindow.floor]
    omega
  rw [recvPacket_accept w n hnotmem hfloor]
  constructor
  · rfl
  constructor
  · rfl
  constructor
  · exact accept_maxSeq_of_high w n hhigh
  constructor
  · exact accept_mem w n
  · intro b hb hbelow
    exact accept_prunes w n b hhigh hbelow

/-- Sender nonce state: the next counter and the set of nonces already used. -/
structure SendState where
  /-- Next nonce to hand out. -/
  counter : Nat
  /-- Nonces already issued (and therefore must not be reused). -/
  used : Finset Nat
  counter_not_mem_used : ¬ Finset.mem used counter
  used_lt_counter : ∀ n, Finset.mem used n → n < counter

/-- Advance the counter and record the current nonce as used. -/
def advanceNonce (s : SendState) : SendState :=
  have hcounter : ¬ Finset.mem (Finset.insert s.used s.counter) (s.counter + 1) := by
    intro hmem
    rw [Finset.mem_insert (s := s.used) (a := s.counter) (b := s.counter + 1)] at hmem
    rcases hmem with h | h
    · omega
    · have := s.used_lt_counter (s.counter + 1) h
      omega
  have hlt : ∀ n, Finset.mem (Finset.insert s.used s.counter) n → n < s.counter + 1 := by
    intro n hn
    rw [Finset.mem_insert (s := s.used) (a := s.counter) (b := n)] at hn
    rcases hn with rfl | hn
    · omega
    · have hnlt := s.used_lt_counter n hn
      omega
  { counter := s.counter + 1,
    used := Finset.insert s.used s.counter,
    counter_not_mem_used := hcounter,
    used_lt_counter := hlt }

/-- Allocate the current counter and return the updated state plus the nonce. -/
def nextNonce (s : SendState) : SendState × Nat :=
  (advanceNonce s, s.counter)

/-- The nonce returned by `nextNonce` is the current counter. -/
theorem nextNonce_nonce (s : SendState) : (nextNonce s).2 = s.counter := rfl

/-- The state returned by `nextNonce` has counter incremented by one. -/
theorem nextNonce_counter (s : SendState) : (nextNonce s).1.counter = s.counter + 1 := rfl

/-- The result of sending under a freshly allocated nonce. -/
structure Sent (α : Type) where
  state : SendState
  nonce : Nat
  payload : α

/-- Allocate a nonce and apply a sender function to it. -/
def send (s : SendState) (f : Nat → α) : Sent α :=
  let p := nextNonce s
  { state := p.1, nonce := p.2, payload := f p.2 }

/-- Sending preserves the "counter is unused" invariant. -/
theorem send_preserves_counter_not_mem_used (s : SendState) (f : Nat → α) :
    ¬ Finset.mem (send s f).state.used (send s f).state.counter :=
  by simpa [send, nextNonce] using (advanceNonce s).counter_not_mem_used

/-- Sending preserves "every used nonce is below the counter". -/
theorem send_preserves_used_lt_counter (s : SendState) (f : Nat → α) :
    ∀ n, Finset.mem (send s f).state.used n → n < (send s f).state.counter :=
  by simpa [send, nextNonce] using (advanceNonce s).used_lt_counter

/-- The nonce returned by a send is the current counter. -/
theorem send_nonce (s : SendState) (f : Nat → α) : (send s f).nonce = s.counter := rfl

/-- The returned nonce is not in the old used set, so it cannot be a reuse
    before rekeying. -/
theorem send_nonce_not_in_old_used (s : SendState) (f : Nat → α) :
    ¬ Finset.mem s.used (send s f).nonce := by
  simp only [send, nextNonce]
  exact s.counter_not_mem_used

/-- The state after a send is exactly the advanced state. -/
theorem send_state (s : SendState) (f : Nat → α) : (send s f).state = advanceNonce s := rfl

/-- Nonces issued by `k` consecutive sends, in order. -/
def sendBatch (s : SendState) (k : Nat) : SendState × List Nat :=
  match k with
  | 0 => (s, [])
  | k + 1 =>
    let p := nextNonce s
    let rest := sendBatch p.1 k
    (rest.1, p.2 :: rest.2)

/-- Every nonce issued by a batch is at least the starting counter. -/
theorem sendBatch_mem_ge (s : SendState) (k : Nat) {x : Nat}
    (hx : x ∈ (sendBatch s k).2) :
    s.counter ≤ x := by
  induction k generalizing s with
  | zero =>
    simp [sendBatch] at hx
  | succ k ih =>
    simp [sendBatch] at hx
    rcases hx with rfl | hx
    · rw [nextNonce_nonce s]; omega
    · exact Nat.le_trans (by rw [nextNonce_counter s]; omega) (ih (nextNonce s).1 hx)

/-- A batch of sends never issues the same nonce twice. -/
theorem sendBatch_nodup (s : SendState) (k : Nat) :
    (sendBatch s k).2.Nodup := by
  induction k generalizing s with
  | zero => simp [sendBatch]
  | succ k ih =>
    simp only [sendBatch]
    exact List.nodup_cons.mpr ⟨by
      intro hn
      have hge := sendBatch_mem_ge (nextNonce s).1 k hn
      have hlt : (nextNonce s).2 < (nextNonce s).1.counter := by
        rw [nextNonce_nonce s, nextNonce_counter s]
        omega
      omega, ih (nextNonce s).1⟩


/-- Roadmap-name alias for duplicate rejection. -/
theorem replay_window_rejects_duplicate (w : ReplayWindow) (n : Nat)
    (h : Finset.mem w.bits n) : recvPacket w n true = (w, false) :=
  recvPacket_reject_duplicate w n h

/-- Roadmap-name alias for rejection below the sliding-window floor. -/
theorem replay_window_rejects_out_of_window (w : ReplayWindow) (n : Nat)
    (h : n < w.floor) : recvPacket w n true = (w, false) :=
  recvPacket_reject_below_floor w n h

/-- Roadmap-name alias for the combined high-sequence acceptance spec. -/
theorem replay_window_accepts_high (w : ReplayWindow) (n : Nat)
    (hhigh : w.maxSeq < n) (hnotmem : ¬ Finset.mem w.bits n) :
    (recvPacket w n true).1 = accept w n ∧
    (recvPacket w n true).2 = true ∧
    (recvPacket w n true).1.maxSeq = n ∧
    Finset.mem (recvPacket w n true).1.bits n ∧
    (∀ b, Finset.mem w.bits b → b < n - w.windowSize →
      ¬ Finset.mem (recvPacket w n true).1.bits b) :=
  recvPacket_accept_high w n hhigh hnotmem

/-- Roadmap-name alias for single-send nonce freshness. -/
theorem send_nonce_never_reused (s : SendState) (f : Nat → α) :
    ¬ Finset.mem s.used (send s f).nonce :=
  send_nonce_not_in_old_used s f
end Smip
