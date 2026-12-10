import Smip.ReplaySpec

/-!
# Concrete model of the Go two-word replay bitmap

This file models `internal/crypto/replay.go` (the `ReplayWindow` bitmap with
`replayWindowWords = 2`, `MaxReplayWindow = 64`, `floor = maxSeq - windowSize`
saturating, and the shift-right-on-new-high / mask-to-`windowSize+1` logic) and
proves that its accept/reject decisions and retained set agree with the abstract
`Smip.ReplaySpec` window.

The bitmap is modelled as a single `Nat` whose low `128` bits are the little
endian concatenation of Go's two `uint64` words.  All sequence indices used by
the algorithm are below 65, so the one-`Nat` presentation is exactly the
two-word representation; the word split is not needed by the algorithm.

The `authenticated` argument of `goRecv` is modelled as a bare `Bool`: this
file proves correspondence for both branches (`goRecv_unsigned_corresp` and
`goRecv_corresp`), but makes no claim about how that flag is computed (for
example MAC verification) or about any Go authentication code path beyond the
boolean parameter.  The abstract `Smip.recvPacket` has the same `!authenticated`
early-return branch.

No placeholders or unchecked assumptions are used.
-/

namespace Smip.ReplayBitmapSpec

/-- Window depth used by the Go default and by `MaxReplayWindow`. -/
def winSize : Nat := 64

/-- Number of slots retained: `windowSize + 1` (the floor is inclusive). -/
def winSlots : Nat := winSize + 1

/-- Bit at index `i` of the bitmap. -/
def bit (v i : Nat) : Bool := v.testBit i

/-- Set bit `i` (logical OR with a single bit). -/
def setBit (v i : Nat) : Nat :=
  Nat.bitwise (fun (a b : Bool) => a || b) v (Nat.shiftLeft 1 i)

/-- Keep only the low `n` bits. -/
def maskTo (v n : Nat) : Nat :=
  Nat.bitwise (fun (a b : Bool) => a && b) v (2 ^ n - 1)

/-! ## Basic bitmap lemmas -/

theorem testBit_setBit (v i j : Nat) :
    (setBit v i).testBit j = (v.testBit j || decide (j = i)) := by
  unfold setBit
  rw [Nat.testBit_bitwise (f := fun (a b : Bool) => a || b) (by simp) v (Nat.shiftLeft 1 i) j]
  change (v.testBit j || (1 <<< i).testBit j) = (v.testBit j || decide (j = i))
  rw [Nat.testBit_shiftLeft]
  have h1 : (1 : Nat).testBit (j - i) = decide (j - i = 0) := by
    simpa [eq_comm] using (Nat.testBit_two_pow (n := 0) (m := j - i))
  rw [h1]
  by_cases hji : j = i
  · subst hji
    simp
  · have hne : (decide (j ≥ i) && decide (j - i = 0)) = false := by
      by_cases hge : j ≥ i
      · have hpos : j - i ≠ 0 := by omega
        simp [hge, hpos]
      · simp [hge]
    rw [hne]
    simp [hji]

theorem setBit_bit (v i : Nat) : (setBit v i).testBit i = true := by
  rw [testBit_setBit]
  simp

theorem setBit_of_ne {v i j : Nat} (h : j ≠ i) :
    (setBit v i).testBit j = v.testBit j := by
  rw [testBit_setBit]
  simp [h]

theorem maskTestBit (v n j : Nat) :
    (maskTo v n).testBit j = (v.testBit j && decide (j < n)) := by
  unfold maskTo
  rw [Nat.testBit_bitwise (f := fun (a b : Bool) => a && b) (by simp),
    Nat.testBit_two_pow_sub_one]

theorem shiftTestBit (v delta j : Nat) :
    (v >>> delta).testBit j = v.testBit (delta + j) := by
  rw [Nat.testBit_shiftRight]

/-- If all bits at or above `n` are zero, the value is below `2^n`. -/
theorem lt_two_pow_of_no_bits_above {v n : Nat}
    (h : ∀ j, n ≤ j → v.testBit j = false) : v < 2 ^ n := by
  have hmod : v = v % 2 ^ n := by
    apply Nat.eq_of_testBit_eq
    intro j
    by_cases hj : j < n
    · rw [Nat.testBit_mod_two_pow]
      simp [hj]
    · rw [Nat.testBit_mod_two_pow, h j (by omega)]
      simp
  rw [hmod]
  exact Nat.mod_lt v (Nat.pow_pos (a := 2) (n := n) (by decide))

/-- The concrete bitmap state: the Go `ReplayWindow` fields relevant to the
algorithm, with the bit vector packed into a `Nat`. -/
structure GoWindow where
  /-- Configured window depth (64 under the correspondence). -/
  ws : Nat
  /-- High-water mark `maxSeq`. -/
  maxSeq : Nat
  /-- Inclusive floor `maxSeq - windowSize`, saturating. -/
  floor : Nat
  /-- Bitmap: bit `i` corresponds to sequence `floor + i`. -/
  bits : Nat
  /-- Whether the first packet has seeded the window. -/
  initialized : Bool
  deriving Repr

/-- A sequence is retained by the Go window iff it is in `[floor, maxSeq]` and
its bit is set. -/
def goRecorded (g : GoWindow) (n : Nat) : Prop :=
  g.floor ≤ n ∧ n ≤ g.maxSeq ∧ g.bits.testBit (n - g.floor) = true

/-- No set bits above the current window's high index. -/
def goClean (g : GoWindow) : Prop :=
  ∀ i, g.maxSeq - g.floor < i → g.bits.testBit i = false

/-- Shift the bitmap right by `delta` and re-anchor it at the new floor
`floor + delta`; bits at indices `≥ windowSize + 1` are masked off. -/
def shiftBitsTo (g : GoWindow) (delta : Nat) : GoWindow :=
  { ws := g.ws, maxSeq := g.maxSeq, floor := g.floor + delta,
    bits := maskTo (g.bits >>> delta) (g.ws + 1), initialized := g.initialized }

/-- First packet: seed `maxSeq` and the floor, and record the new high bit. -/
def goSeed (w : GoWindow) (n : Nat) : GoWindow :=
  let floor' := n - w.ws
  { ws := w.ws, maxSeq := n, floor := floor',
    bits := setBit 0 (n - floor'), initialized := true }

/-- In-window gap fill: set the bit for `n`, leaving the high-water mark and
floor unchanged. -/
def goInWindow (g : GoWindow) (n : Nat) : GoWindow :=
  { ws := g.ws, maxSeq := g.maxSeq, floor := g.floor,
    bits := setBit g.bits (n - g.floor), initialized := g.initialized }

/-- New high-water mark: shift the bitmap right by the floor movement, re-anchor
it at the new floor, mask to `windowSize + 1`, and record `n`. -/
def goHigh (g : GoWindow) (n : Nat) : GoWindow :=
  let delta := (n - g.ws) - g.floor
  { ws := g.ws, maxSeq := n, floor := g.floor + delta,
    bits := setBit (maskTo (g.bits >>> delta) (g.ws + 1)) (n - (g.floor + delta)),
    initialized := true }

/-- The Go `Accept` algorithm, with the zero-value normalization `windowSize = 0
→ 64` applied first.  Rejections return the original state unchanged. -/
def goStepAux (w : GoWindow) (n : Nat) : GoWindow × Bool :=
  if !w.initialized then
    (goSeed w n, true)
  else if n < w.floor then
    (w, false)
  else if n > w.maxSeq then
    (goHigh w n, true)
  else if w.bits.testBit (n - w.floor) then
    (w, false)
  else
    (goInWindow w n, true)

/-- `Accept` on the Go zero value: `windowSize = 0` is replaced by the default
depth 64 before anything else is read. -/
def goStep (w : GoWindow) (n : Nat) : GoWindow × Bool :=
  let ws := if w.ws = 0 then winSize else w.ws
  goStepAux { w with ws := ws } n

/-- Receive-side wrapper: unauthenticated packets never reach the bitmap and
leave the state unchanged. -/
def goRecv (w : GoWindow) (n : Nat) (authenticated : Bool) : GoWindow × Bool :=
  if authenticated then goStep w n else (w, false)

/-! ## Correspondence with the abstract `Smip.ReplaySpec` window -/

/-- Initial (zero-value) Go state and the corresponding empty abstract window. -/
def goInit : GoWindow :=
  { ws := winSize, maxSeq := 0, floor := 0, bits := 0, initialized := false }

def emptyFinset : Smip.Finset Nat :=
  { toList := [], nodup := List.nodup_nil }

def emptyWindow64 : Smip.ReplayWindow :=
  { maxSeq := 0,
    bits := emptyFinset,
    windowSize := winSize,
    windowSize_pos := by decide,
    bits_le_maxSeq := by intro b hb; change b ∈ [] at hb; simp at hb }

/-- Initialized Go state corresponds to the abstract window: same depth,
high-water mark, and floor; the bitmap is clean (no stale bits above the
window); and membership agrees exactly. -/
structure CorrespFull (g : GoWindow) (w : Smip.ReplayWindow) : Prop where
  initialized : g.initialized = true
  ws_eq : g.ws = w.windowSize
  ws_default : g.ws = winSize
  window_default : w.windowSize = winSize
  maxSeq_eq : g.maxSeq = w.maxSeq
  floor_eq : g.floor = w.floor
  floor_le : g.floor ≤ g.maxSeq
  window_bound : g.maxSeq - g.floor ≤ g.ws
  clean : goClean g
  recorded : ∀ n, Smip.Finset.mem w.bits n ↔ goRecorded g n

/-- The zero-value Go state corresponds to the empty abstract window. -/
structure CorrespInit (g : GoWindow) (w : Smip.ReplayWindow) : Prop where
  initialized : g.initialized = false
  ws : g.ws = winSize
  maxSeq : g.maxSeq = 0
  floor : g.floor = 0
  bits : g.bits = 0
  abs_maxSeq : w.maxSeq = 0
  abs_floor : w.floor = 0
  abs_bits : w.bits = emptyFinset
  abs_ws : w.windowSize = winSize

namespace CorrespFull

/-- Under a full correspondence the Go floor is the saturating
`maxSeq - windowSize`. -/
theorem floor_spec {g : GoWindow} {w : Smip.ReplayWindow} (h : CorrespFull g w) :
    g.floor = g.maxSeq - g.ws := by
  rw [h.floor_eq, h.maxSeq_eq, h.ws_eq]
  rfl

end CorrespFull

/-! ## Shift and cleanliness lemmas -/

theorem goRecorded_floor_of {g : GoWindow} {n : Nat} (h : goRecorded g n) :
    g.floor ≤ n := h.1

theorem goRecorded_maxSeq_of {g : GoWindow} {n : Nat} (h : goRecorded g n) :
    n ≤ g.maxSeq := h.2.1

theorem goRecorded_bit_of {g : GoWindow} {n : Nat} (h : goRecorded g n) :
    g.bits.testBit (n - g.floor) = true := h.2.2

/-- Shifting the bitmap right by `delta` and moving the floor to
`floor + delta` preserves the retained sequence set inside the new window. -/
theorem goRecorded_shiftBitsTo (g : GoWindow) (delta n : Nat)
    (hfloor : g.floor + delta ≤ n)
    (hwin : n ≤ g.floor + delta + g.ws)
    (hclean : goClean g) :
    goRecorded (shiftBitsTo g delta) n ↔ goRecorded g n := by
  simp only [goRecorded, shiftBitsTo]
  constructor
  · rintro ⟨h1, h2, hb⟩
    have hj : n - (g.floor + delta) < g.ws + 1 := by omega
    have hb' : (g.bits >>> delta).testBit (n - (g.floor + delta)) = true := by
      rw [maskTestBit] at hb
      rw [Bool.and_eq_true] at hb
      exact hb.1
    have hshift : g.bits.testBit (delta + (n - (g.floor + delta))) = true := by
      rw [← shiftTestBit]
      exact hb'
    have hidx : delta + (n - (g.floor + delta)) = n - g.floor := by omega
    rw [hidx] at hshift
    have hle : n ≤ g.maxSeq := by
      by_cases hle : n ≤ g.maxSeq
      · exact hle
      · have hgt : g.maxSeq < n := Nat.lt_of_not_ge hle
        have hbig : g.maxSeq - g.floor < n - g.floor := by omega
        have hfalse := hclean (n - g.floor) hbig
        rw [hfalse] at hshift
        exact False.elim (Bool.false_ne_true hshift)
    exact ⟨by omega, hle, hshift⟩
  · rintro ⟨hfloor', hmax', hb'⟩
    refine ⟨by omega, hmax', ?_⟩
    have hj : n - (g.floor + delta) < g.ws + 1 := by omega
    rw [maskTestBit]
    rw [show decide (n - (g.floor + delta) < g.ws + 1) = true from by simp [hj]]
    simp only [Bool.and_true]
    rw [shiftTestBit]
    have hidx : delta + (n - (g.floor + delta)) = n - g.floor := by omega
    rw [hidx]
    exact hb'

/-- Setting a bit inside the window does not create stale bits above it. -/
theorem goClean_setBit (g : GoWindow) (i : Nat) (h : i ≤ g.maxSeq - g.floor)
    (hclean : goClean g) :
    goClean { ws := g.ws, maxSeq := g.maxSeq, floor := g.floor,
              bits := setBit g.bits i, initialized := g.initialized } := by
  unfold goClean
  unfold goClean at hclean
  intro j hj
  change g.maxSeq - g.floor < j at hj
  have hji : j ≠ i := by
    intro hji
    have : i < j := by omega
    omega
  rw [setBit_of_ne hji]
  exact hclean j (by omega)

/-- The high-water advance: shift right, re-anchor the floor, raise `maxSeq`,
and mask to the window.  The result is clean when the old state was clean and
the new maximum is strictly above the old one. -/
def advanceBits (g : GoWindow) (delta n : Nat) : GoWindow :=
  { ws := g.ws, maxSeq := n, floor := g.floor + delta,
    bits := maskTo (g.bits >>> delta) (g.ws + 1), initialized := g.initialized }

theorem goClean_advanceBits (g : GoWindow) (delta n : Nat)
    (hmax : g.maxSeq < n)
    (hfloor : g.floor + delta = n - g.ws)
    (hclean : goClean g) :
    goClean (advanceBits g delta n) := by
  unfold goClean
  unfold goClean at hclean
  intro j hj
  simp only [advanceBits] at hj ⊢
  by_cases hjbig : g.ws + 1 ≤ j
  · rw [maskTestBit]
    simp [hjbig]
  · have hjmask : j < g.ws + 1 := by omega
    rw [maskTestBit]
    rw [show decide (j < g.ws + 1) = true from by simp [hjmask]]
    simp only [Bool.and_true]
    rw [shiftTestBit]
    have hsub : n - (g.floor + delta) = n - g.floor - delta := by omega
    have hjgt : g.maxSeq - g.floor < delta + j := by omega
    exact hclean (delta + j) hjgt


/-- The high-water advance, expressed with the old window's maxSeq raised to
`n`, records exactly the same sequences as the old window once shifted into
the new window. -/
theorem goRecorded_advanceBits (g : GoWindow) (delta n s : Nat)
    (hfloor : g.floor + delta ≤ s) (hwin : s ≤ g.floor + delta + g.ws)
    (hmax : g.maxSeq < n) (hfloorle : g.floor ≤ g.maxSeq)
    (hclean : goClean g) :
    goRecorded (advanceBits g delta n) s ↔ goRecorded g s := by
  unfold advanceBits
  constructor
  · rintro ⟨hfloors, hmaxs, hb⟩
    by_cases hle : s ≤ g.maxSeq
    · have hshift := (goRecorded_shiftBitsTo g delta s hfloor hwin hclean).mp
        ⟨hfloors, hle, hb⟩
      exact ⟨hshift.1, hshift.2.1, hshift.2.2⟩
    · have hgt : g.maxSeq < s := Nat.lt_of_not_ge hle
      have hbig : g.maxSeq - g.floor < s - g.floor := by omega
      have hfalse := hclean (s - g.floor) hbig
      rw [maskTestBit] at hb
      rw [Bool.and_eq_true] at hb
      have hshift : g.bits.testBit (delta + (s - (g.floor + delta))) = true := by
        rw [← shiftTestBit]
        exact hb.1
      have hidx : delta + (s - (g.floor + delta)) = s - g.floor := by omega
      rw [hidx] at hshift
      rw [hfalse] at hshift
      exact False.elim (Bool.false_ne_true hshift)
  · rintro ⟨hfloor', hmax', hb'⟩
    by_cases hle : s ≤ g.maxSeq
    · refine ⟨hfloor, Nat.le_trans hmax' (Nat.le_of_lt hmax), ?_⟩
      have hj : s - (g.floor + delta) < g.ws + 1 := by omega
      rw [maskTestBit]
      rw [show decide (s - (g.floor + delta) < g.ws + 1) = true from by simp [hj]]
      simp only [Bool.and_true]
      rw [shiftTestBit]
      have hidx : delta + (s - (g.floor + delta)) = s - g.floor := by omega
      rw [hidx]
      exact hb'
    · exfalso
      have hbig : g.maxSeq - g.floor < s - g.floor := by omega
      have hfalse := hclean (s - g.floor) hbig
      rw [hfalse] at hb'
      exact Bool.false_ne_true hb'

/-- Accepting an in-window sequence leaves the high-water mark and floor
unchanged and records `n` on top of the old window. -/
theorem accept_le_max (w : Smip.ReplayWindow) (n : Nat) (h : n ≤ w.maxSeq) :
    (Smip.accept w n).maxSeq = w.maxSeq ∧
    (Smip.accept w n).floor = w.floor ∧
    (Smip.accept w n).bits =
      Smip.Finset.insert (Smip.Finset.filter w.bits (fun b => w.floor ≤ b)) n := by
  have hmax : Nat.max w.maxSeq n = w.maxSeq := Nat.max_eq_left h
  simp [Smip.accept, hmax, Smip.ReplayWindow.floor]

/-- Accepting a new high sequence advances the high-water mark and floor to
`n` and `n - windowSize`, pruning old bits below the new floor. -/
theorem accept_gt_max (w : Smip.ReplayWindow) (n : Nat) (h : w.maxSeq < n) :
    (Smip.accept w n).maxSeq = n ∧
    (Smip.accept w n).floor = n - w.windowSize ∧
    (Smip.accept w n).bits =
      Smip.Finset.insert (Smip.Finset.filter w.bits (fun b => n - w.windowSize ≤ b)) n := by
  have hmax : Nat.max w.maxSeq n = n := Nat.max_eq_right (by omega)
  simp [Smip.accept, hmax, Smip.ReplayWindow.floor]

/-- Membership in the accepted window after an in-window insertion is exactly
the old retained set plus `n`. -/
theorem recorded_setBit_inwindow (g : GoWindow) (w : Smip.ReplayWindow)
    (h : CorrespFull g w) (n : Nat)
    (hfloor : g.floor ≤ n) (hmax : n ≤ g.maxSeq)
    (_hbit : ¬ g.bits.testBit (n - g.floor)) (s : Nat) :
    Smip.Finset.mem (Smip.accept w n).bits s ↔
      goRecorded (goInWindow g n) s := by
  have hmaxw : n ≤ w.maxSeq := by rw [← h.maxSeq_eq]; exact hmax
  rw [(accept_le_max w n hmaxw).2.2]
  rw [Smip.Finset.mem_insert]
  unfold goRecorded goInWindow
  rw [h.floor_eq] at *
  by_cases hsn : s = n
  · subst s
    simp [setBit_bit, hfloor, hmax]
  · by_cases hsF : w.floor ≤ s
    · have hidx : s - w.floor ≠ n - w.floor := by
        intro heq
        apply hsn
        omega
      rw [setBit_of_ne hidx]
      simp only [hsn]
      constructor
      · intro H
        rcases H with h | hm
        · exact False.elim h
        · rw [Smip.Finset.mem_filter] at hm
          have hg : g.floor ≤ s ∧ s ≤ g.maxSeq ∧
              g.bits.testBit (s - g.floor) = true := (h.recorded s).mp hm.1
          rwa [h.floor_eq] at hg
      · intro H
        right
        rw [Smip.Finset.mem_filter]
        have hg : g.floor ≤ s ∧ s ≤ g.maxSeq ∧
            g.bits.testBit (s - g.floor) = true := by
          refine ⟨?_, H.2.1, ?_⟩
          · rw [h.floor_eq]; exact H.1
          · rw [h.floor_eq]; exact H.right.right
        exact ⟨(h.recorded s).mpr hg, H.1⟩
    · simp [hsn, hsF, Smip.Finset.mem_filter, h.recorded]

/-- Membership in the accepted window after a new high is exactly the old
retention shifted into the new window, plus the new sequence. -/
theorem recorded_high (g : GoWindow) (w : Smip.ReplayWindow)
    (h : CorrespFull g w) (n : Nat) (hmax : g.maxSeq < n) (s : Nat) :
    Smip.Finset.mem (Smip.accept w n).bits s ↔
      goRecorded (goHigh g n) s := by
  have hFle : g.floor ≤ n - g.ws := by
    rw [h.floor_spec]
    omega
  let delta := (n - g.ws) - g.floor
  have hF : g.floor + delta = n - g.ws := by
    dsimp [delta]
    omega
  have hbound : n - w.windowSize = n - g.ws := by
    rw [h.ws_eq]
  have hmaxw : w.maxSeq < n := by rw [← h.maxSeq_eq]; exact hmax
  rw [(accept_gt_max w n hmaxw).2.2]
  rw [Smip.Finset.mem_insert]
  by_cases hsn : s = n
  · subst s
    constructor
    · intro _
      constructor
      · simp only [goHigh]; rw [hF]; omega
      · simp only [goHigh]
        rw [show n - (g.floor + delta) = n - (n - g.ws) by rw [hF]]
        constructor
        · omega
        · exact setBit_bit _ _
    · intro _; exact Or.inl rfl
  · by_cases hslt : s ≤ n
    · by_cases hsF : n - g.ws ≤ s
      · have hsFw : n - w.windowSize ≤ s := by rw [hbound]; exact hsF
        have hhigh : goRecorded (goHigh g n) s ↔
            goRecorded (advanceBits g delta n) s := by
          have hbase : g.floor + delta ≤ s := by rw [hF]; exact hsF
          have hidx : s - (g.floor + delta) ≠ n - (g.floor + delta) := by
            intro heq
            apply hsn
            omega
          unfold goRecorded goHigh advanceBits
          constructor
          · rintro ⟨h1, h2, hb⟩
            rw [setBit_of_ne hidx] at hb
            exact ⟨h1, h2, hb⟩
          · rintro ⟨h1, h2, hb⟩
            exact ⟨h1, h2, by rw [setBit_of_ne hidx]; exact hb⟩
        have hadv := goRecorded_advanceBits g delta n s
          (by rw [hF]; exact hsF)
          (by
            rw [hF]
            have hn : n ≤ n - g.ws + g.ws := by omega
            omega)
          hmax h.floor_le h.clean
        have hRhs : goRecorded (goHigh g n) s ↔ goRecorded g s :=
          hhigh.trans hadv
        constructor
        · intro H
          rcases H with h | hm
          · exact False.elim (hsn h)
          · rw [Smip.Finset.mem_filter] at hm
            exact hRhs.mpr ((h.recorded s).mp hm.1)
        · intro H
          right
          rw [Smip.Finset.mem_filter]
          exact ⟨(h.recorded s).mpr (hRhs.mp H), hsFw⟩
      · constructor
        · intro H
          rcases H with h | hm
          · exact False.elim (hsn h)
          · rw [Smip.Finset.mem_filter] at hm
            exact False.elim (hsF (by rw [← hbound]; exact hm.right))
        · intro H
          unfold goRecorded goHigh at H
          have : n - g.ws ≤ s := by rw [← hF]; exact H.1
          exact False.elim (hsF this)
    · constructor
      · intro H
        rcases H with h | hm
        · exact False.elim (hsn h)
        · rw [Smip.Finset.mem_filter] at hm
          have hsmax : s ≤ g.maxSeq := (h.recorded s).mp hm.1 |>.2.1
          exact False.elim (hslt (by omega))
      · intro H
        have hsmax : s ≤ (goHigh g n).maxSeq := goRecorded_maxSeq_of H
        exact False.elim (hslt (by simpa [goHigh] using hsmax))

/-- The zero-value Go state corresponds to the empty abstract window. -/
theorem goInit_corresp : CorrespInit goInit emptyWindow64 := by
  constructor <;> simp [goInit, emptyWindow64, emptyFinset, Smip.ReplayWindow.floor]

/-- A new high advances the Go window and agrees with the abstract
`recvPacket` acceptance and retained set. -/
theorem goStep_high_corresp (g : GoWindow) (w : Smip.ReplayWindow)
    (h : CorrespFull g w) (n : Nat) (hmax : g.maxSeq < n) :
    (goStep g n) = (goHigh g n, true) ∧
      (∀ s, Smip.Finset.mem (Smip.recvPacket w n true).1.bits s ↔
        goRecorded (goHigh g n) s) := by
  have hinit : g.initialized = true := h.initialized
  have hwsne : g.ws ≠ 0 := by rw [h.ws_default]; decide
  have hfloor : g.floor ≤ n - g.ws := by rw [h.floor_spec]; omega
  have hnotlt : ¬ n < g.floor := by omega
  have hstep : (goStep g n) = (goHigh g n, true) := by
    dsimp [goStep]
    rw [if_neg hwsne]
    change goStepAux g n = (goHigh g n, true)
    simp [goStepAux, hinit, hmax, hnotlt]
  have hnotmem : ¬ w.bits.mem n := by
    intro hmem
    have hrec : goRecorded g n := (h.recorded n).mp hmem
    have : n ≤ g.maxSeq := hrec.2.1
    omega
  have hfloor' : g.floor ≤ n := by omega
  have hfloorw : w.floor ≤ n := by rw [← h.floor_eq]; exact hfloor'
  have hrecv : Smip.recvPacket w n true = (Smip.accept w n, true) :=
    Smip.recvPacket_accept w n hnotmem hfloorw
  constructor
  · exact hstep
  · intro s
    rw [hrecv]
    exact recorded_high g w h n hmax s

/-- An in-window gap fill records the sequence without changing the high-water
mark or floor, and agrees with the abstract acceptance. -/
theorem goStep_inWindow_corresp (g : GoWindow) (w : Smip.ReplayWindow)
    (h : CorrespFull g w) (n : Nat) (hfloor : g.floor ≤ n)
    (hmax : n ≤ g.maxSeq) (hbit : ¬ g.bits.testBit (n - g.floor)) :
    (goStep g n) = (goInWindow g n, true) ∧
      (∀ s, Smip.Finset.mem (Smip.recvPacket w n true).1.bits s ↔
        goRecorded (goInWindow g n) s) := by
  have hinit : g.initialized = true := h.initialized
  have hwsne : g.ws ≠ 0 := by rw [h.ws_default]; decide
  have hnotlt : ¬ n < g.floor := by omega
  have hnotmem : ¬ w.bits.mem n := by
    intro hmem
    have hrec : goRecorded g n := (h.recorded n).mp hmem
    exact hbit hrec.2.2
  have hfloorw : w.floor ≤ n := by rw [← h.floor_eq]; exact hfloor
  have hnotgt : ¬ g.maxSeq < n := by omega
  have hstep : (goStep g n) = (goInWindow g n, true) := by
    dsimp [goStep]
    rw [if_neg hwsne]
    change goStepAux g n = (goInWindow g n, true)
    simp [goStepAux, hinit, hnotlt, if_neg hnotgt, hbit]
  have hrecv : Smip.recvPacket w n true = (Smip.accept w n, true) :=
    Smip.recvPacket_accept w n hnotmem hfloorw
  constructor
  · exact hstep
  · intro s
    rw [hrecv]
    exact recorded_setBit_inwindow g w h n hfloor hmax hbit s

/-- A below-floor sequence is rejected without mutating the Go window, and the
abstract receiver also rejects it unchanged. -/
theorem goStep_belowFloor_corresp (g : GoWindow) (w : Smip.ReplayWindow)
    (h : CorrespFull g w) (n : Nat) (hlt : n < g.floor) :
    (goStep g n) = (g, false) ∧
      Smip.recvPacket w n true = (w, false) := by
  have hinit : g.initialized = true := h.initialized
  have hwsne : g.ws ≠ 0 := by rw [h.ws_default]; decide
  have hstep : (goStep g n) = (g, false) := by
    dsimp [goStep]
    rw [if_neg hwsne]
    change goStepAux g n = (g, false)
    simp [goStepAux, hinit, if_pos hlt]
  have hfloorw : n < w.floor := by simpa [h.floor_eq] using hlt
  exact ⟨hstep, Smip.recvPacket_reject_below_floor w n hfloorw⟩

/-- A duplicate sequence is rejected without mutating the Go window, and the
abstract receiver also rejects it unchanged. -/
theorem goStep_duplicate_corresp (g : GoWindow) (w : Smip.ReplayWindow)
    (h : CorrespFull g w) (n : Nat) (hfloor : g.floor ≤ n)
    (hmax : n ≤ g.maxSeq) (hbit : g.bits.testBit (n - g.floor) = true) :
    (goStep g n) = (g, false) ∧
      Smip.recvPacket w n true = (w, false) := by
  have hinit : g.initialized = true := h.initialized
  have hwsne : g.ws ≠ 0 := by rw [h.ws_default]; decide
  have hnotlt : ¬ n < g.floor := by omega
  have hnotgt : ¬ g.maxSeq < n := by omega
  have hstep : (goStep g n) = (g, false) := by
    dsimp [goStep]
    rw [if_neg hwsne]
    change goStepAux g n = (g, false)
    simp [goStepAux, hinit, if_neg hnotgt, hbit]
  have hmem : w.bits.mem n := by
    have hrec : goRecorded g n := ⟨hfloor, hmax, hbit⟩
    exact (h.recorded n).mpr hrec
  exact ⟨hstep, Smip.recvPacket_reject_duplicate w n hmem⟩

/-- The Go zero-value normalizer replaces a zero window depth by the default
64 before the first packet is read. -/
theorem goStep_zeroValue_default (g : GoWindow) (n : Nat) (hws : g.ws = 0) :
    goStep g n = goStepAux { g with ws := winSize } n := by
  simp [goStep, hws]

/-- The first packet from the zero-value Go state seeds the window and is
accepted. -/
theorem goStep_goInit (n : Nat) :
    goStep goInit n = (goSeed goInit n, true) := by
  simp [goStep, goInit, goSeed, goStepAux, winSize]

/-- The abstract receiver on the empty depth-64 window also accepts the first
packet and returns the corresponding accepted window. -/
theorem recvPacket_emptyWindow64 (n : Nat) :
    Smip.recvPacket emptyWindow64 n true = (Smip.accept emptyWindow64 n, true) := by
  apply Smip.recvPacket_accept
  · intro hmem
    simp [emptyWindow64, emptyFinset, Smip.Finset.mem] at hmem
  · simp [emptyWindow64, Smip.ReplayWindow.floor]

/-! ## Finite-sequence folds -/

/-- The high-water advance of a clean window is clean. -/
theorem goHigh_clean (g : GoWindow) (w : Smip.ReplayWindow)
    (h : CorrespFull g w) (n : Nat) (hmax : g.maxSeq < n) : goClean (goHigh g n) := by
  have hfloor_le : g.floor ≤ n - g.ws := by rw [h.floor_spec]; omega
  let delta := (n - g.ws) - g.floor
  have hF : g.floor + delta = n - g.ws := by dsimp [delta]; omega
  have hadv := goClean_advanceBits g delta n hmax hF h.clean
  have hidx : n - (g.floor + delta) ≤
      (advanceBits g delta n).maxSeq - (advanceBits g delta n).floor := by
    simp [advanceBits]
  have hset := goClean_setBit (advanceBits g delta n) (n - (g.floor + delta)) hidx hadv
  simpa [goHigh, advanceBits, delta, h.initialized] using hset

/-- An in-window gap fill preserves cleanliness. -/
theorem goInWindow_clean (g : GoWindow) (w : Smip.ReplayWindow)
    (h : CorrespFull g w) (n : Nat) (hfloor : g.floor ≤ n)
    (hmax : n ≤ g.maxSeq) : goClean (goInWindow g n) := by
  simpa [goInWindow] using
    goClean_setBit g (n - g.floor) (by omega) h.clean

/-- A new high advances the Go window to the abstract window's acceptance of
`n`, and the two resulting windows correspond fully. -/
theorem goHigh_correspFull (g : GoWindow) (w : Smip.ReplayWindow)
    (h : CorrespFull g w) (n : Nat) (hmax : g.maxSeq < n) :
    CorrespFull (goHigh g n) (Smip.accept w n) := by
  have hseq := h.maxSeq_eq
  have hfloor := h.floor_eq
  have hspec := h.floor_spec
  have hws_pos : 0 < g.ws := by rw [h.ws_default]; decide
  have hfloor_high : (goHigh g n).floor = n - g.ws := by
    change g.floor + ((n - g.ws) - g.floor) = n - g.ws
    rw [hspec]
    omega
  have hmaxw : w.maxSeq < n := by simpa [hseq] using hmax
  exact CorrespFull.mk (g := goHigh g n) (w := Smip.accept w n)
    (initialized := by simp [goHigh])
    (ws_eq := by simp [goHigh, h.ws_eq, Smip.accept_preserves_windowSize])
    (ws_default := by simp [goHigh, h.ws_default])
    (window_default := by simp [Smip.accept_preserves_windowSize, h.window_default])
    (maxSeq_eq := by
      rw [show (goHigh g n).maxSeq = n from rfl]
      exact (Smip.accept_maxSeq_of_high w n hmaxw).symm)
    (floor_eq := by rw [hfloor_high]; rw [Smip.accept_floor_of_high w n hmaxw]; rw [h.ws_eq])
    (floor_le := by simp [goHigh]; omega)
    (window_bound := by simp [goHigh]; omega)
    (clean := by exact goHigh_clean g w h n hmax)
    (recorded := by
      intro s
      have hstep := goStep_high_corresp g w h n hmax
      have hrecv : Smip.recvPacket w n true = (Smip.accept w n, true) :=
        Smip.recvPacket_accept w n (by
          intro hmem
          have hrec : goRecorded g n := (h.recorded n).mp hmem
          have : n ≤ g.maxSeq := hrec.2.1
          omega) (by omega)
      rw [hrecv] at hstep
      exact hstep.2 s)

/-- An in-window gap fill leaves the high-water mark and floor unchanged and
the two resulting windows correspond fully. -/
theorem goInWindow_correspFull (g : GoWindow) (w : Smip.ReplayWindow)
    (h : CorrespFull g w) (n : Nat) (hfloor : g.floor ≤ n)
    (hmax : n ≤ g.maxSeq) (hbit : ¬ g.bits.testBit (n - g.floor)) :
    CorrespFull (goInWindow g n) (Smip.accept w n) := by
  have hseq := h.maxSeq_eq
  have hfloor_eq := h.floor_eq
  have hmaxw : n ≤ w.maxSeq := by omega
  have hfloorw : w.floor ≤ n := by omega
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · simp [goInWindow, h.initialized]
  · simp [goInWindow, h.ws_eq, Smip.accept_preserves_windowSize]
  · simp [goInWindow, h.ws_default]
  · simp [Smip.accept_preserves_windowSize, h.window_default]
  · simp only [goInWindow]
    rw [h.maxSeq_eq]
    exact (accept_le_max w n hmaxw).1.symm
  · simp only [goInWindow]
    rw [h.floor_eq]
    exact (accept_le_max w n hmaxw).2.1.symm
  · exact h.floor_le
  · exact h.window_bound
  · exact goInWindow_clean g w h n hfloor hmax
  · intro s
    have hstep := goStep_inWindow_corresp g w h n hfloor hmax hbit
    have hrecv : Smip.recvPacket w n true = (Smip.accept w n, true) :=
      Smip.recvPacket_accept w n (by
        intro hmem
        have hrec : goRecorded g n := (h.recorded n).mp hmem
        exact hbit hrec.2.2) hfloorw
    rw [hrecv] at hstep
    exact hstep.2 s
/-! ## Receive-side (`goRecv`) correspondence -/

/-- The unauthenticated `goRecv` path rejects without mutating the Go window,
and the abstract receiver likewise rejects without changing its window.  This
closes the residual gap in which the `false` branch of `goRecv` had no
correspondence theorem: both sides return the input window and `false`. -/
theorem goRecv_unsigned_corresp (g : GoWindow) (w : Smip.ReplayWindow)
    (h : CorrespFull g w) (n : Nat) :
    goRecv g n false = (g, false) ∧
    Smip.recvPacket w n false = (w, false) ∧
    (∀ s, Smip.Finset.mem (Smip.recvPacket w n false).1.bits s ↔
      goRecorded (goRecv g n false).1 s) := by
  have hgo : goRecv g n false = (g, false) := by simp [goRecv]
  have hrecv : Smip.recvPacket w n false = (w, false) := by simp [Smip.recvPacket]
  refine ⟨hgo, hrecv, ?_⟩
  intro s
  rw [hrecv, hgo]
  exact h.recorded s

/-- The authenticated `goRecv` path agrees with the abstract receiver's
accept/reject decision.  After the step the Go window and the abstract window
correspond fully, and the retained set (sequence numbers recorded by the Go
window) matches the abstract window's bits exactly.  The four cases are the
branches of `goStepAux`: below floor, new high, duplicate, in-window gap fill. -/
theorem goRecv_authenticated_corresp (g : GoWindow) (w : Smip.ReplayWindow)
    (h : CorrespFull g w) (n : Nat) :
    goRecv g n true = goStep g n ∧
    (Smip.recvPacket w n true).2 = (goStep g n).2 ∧
    CorrespFull (goStep g n).1 (Smip.recvPacket w n true).1 ∧
    (∀ s, Smip.Finset.mem (Smip.recvPacket w n true).1.bits s ↔
      goRecorded (goStep g n).1 s) := by
  have hstep : goRecv g n true = goStep g n := by simp [goRecv]
  by_cases hlt : n < g.floor
  · have hb := goStep_belowFloor_corresp g w h n hlt
    refine ⟨hstep, ?_, ?_, ?_⟩
    · rw [hb.1, hb.2]
    · rw [hb.1, hb.2]
      exact h
    · intro s
      rw [hb.1, hb.2]
      exact h.recorded s
  · by_cases hgt : g.maxSeq < n
    · have hb := goStep_high_corresp g w h n hgt
      have hrecv : Smip.recvPacket w n true = (Smip.accept w n, true) := by
        apply Smip.recvPacket_accept
        · intro hmem
          have hrec : goRecorded g n := (h.recorded n).mp hmem
          have : n ≤ g.maxSeq := hrec.2.1
          omega
        · rw [← h.floor_eq]
          omega
      refine ⟨hstep, ?_, ?_, ?_⟩
      · rw [hb.1, hrecv]
      · rw [hb.1, hrecv]
        exact goHigh_correspFull g w h n hgt
      · intro s
        simpa [hb.1, hrecv] using hb.2 s
    · have hle : g.floor ≤ n := by omega
      have hlemax : n ≤ g.maxSeq := by omega
      by_cases hbit : g.bits.testBit (n - g.floor)
      · have hb := goStep_duplicate_corresp g w h n hle hlemax hbit
        refine ⟨hstep, ?_, ?_, ?_⟩
        · rw [hb.1, hb.2]
        · rw [hb.1, hb.2]
          exact h
        · intro s
          rw [hb.1, hb.2]
          exact h.recorded s
      · have hb := goStep_inWindow_corresp g w h n hle hlemax hbit
        have hrecv : Smip.recvPacket w n true = (Smip.accept w n, true) := by
          apply Smip.recvPacket_accept
          · intro hmem
            have hrec : goRecorded g n := (h.recorded n).mp hmem
            exact hbit hrec.2.2
          · rw [← h.floor_eq]
            exact hle
        refine ⟨hstep, ?_, ?_, ?_⟩
        · rw [hb.1, hrecv]
        · rw [hb.1, hrecv]
          exact goInWindow_correspFull g w h n hle hlemax hbit
        · intro s
          simpa [hb.1, hrecv] using hb.2 s

/-- Fold of Go steps over a packet sequence, threading the window and
collecting accept/reject booleans in order. -/
def goStepsAux (g : GoWindow) : List Nat → GoWindow × List Bool
  | [] => (g, [])
  | n :: ns =>
      let p := goStep g n
      let q := goStepsAux p.1 ns
      (q.1, p.2 :: q.2)

/-- Fold of abstract receiver steps over a packet sequence, threading the
window and collecting accept/reject booleans in order. -/
def recvStepsAux (w : Smip.ReplayWindow) : List Nat → Smip.ReplayWindow × List Bool
  | [] => (w, [])
  | n :: ns =>
      let p := Smip.recvPacket w n true
      let q := recvStepsAux p.1 ns
      (q.1, p.2 :: q.2)

/-- Go fold over a packet sequence. -/
def goSteps (g : GoWindow) (ns : List Nat) : GoWindow × List Bool :=
  goStepsAux g ns

/-- Abstract-receiver fold over a packet sequence. -/
def recvSteps (w : Smip.ReplayWindow) (ns : List Nat) : Smip.ReplayWindow × List Bool :=
  recvStepsAux w ns

/-- Folding a packet sequence preserves the correspondence: the accept/reject
boolean sequences agree and the final windows still correspond fully. -/
theorem goSteps_recvSteps_corresp (g : GoWindow) (w : Smip.ReplayWindow)
    (h : CorrespFull g w) (ns : List Nat) :
    (goSteps g ns).2 = (recvSteps w ns).2 ∧
      CorrespFull (goSteps g ns).1 (recvSteps w ns).1 := by
  induction ns generalizing g w with
  | nil =>
      simp [goSteps, recvSteps, goStepsAux, recvStepsAux]
      exact h
  | cons n rest ih =>
      simp only [goSteps, recvSteps, goStepsAux, recvStepsAux]
      by_cases hlt : n < g.floor
      · have hstep := goStep_belowFloor_corresp g w h n hlt
        have ih' := ih g w h
        rw [hstep.1, hstep.2]
        constructor
        · simpa [goSteps, recvSteps] using ih'.1
        · simpa [goSteps, recvSteps] using ih'.2
      · by_cases hgt : g.maxSeq < n
        · have hstep := goStep_high_corresp g w h n hgt
          have hnotmem : ¬ w.bits.mem n := by
            intro hmem
            have hrec : goRecorded g n := (h.recorded n).mp hmem
            have : n ≤ g.maxSeq := hrec.2.1
            omega
          have hfloorw : w.floor ≤ n := by rw [← h.floor_eq]; omega
          have hrecv : Smip.recvPacket w n true = (Smip.accept w n, true) :=
            Smip.recvPacket_accept w n hnotmem hfloorw
          have hpres := goHigh_correspFull g w h n hgt
          have ih' := ih (goHigh g n) (Smip.accept w n) hpres
          rw [hstep.1, hrecv]
          constructor
          · simpa [goSteps, recvSteps] using ih'.1
          · simpa [goSteps, recvSteps] using ih'.2
        · have hle : g.floor ≤ n := by omega
          have hlemax : n ≤ g.maxSeq := by omega
          by_cases hbit : g.bits.testBit (n - g.floor)
          · have hstep := goStep_duplicate_corresp g w h n hle hlemax hbit
            have ih' := ih g w h
            rw [hstep.1, hstep.2]
            constructor
            · simpa [goSteps, recvSteps] using ih'.1
            · simpa [goSteps, recvSteps] using ih'.2
          · have hstep := goStep_inWindow_corresp g w h n hle hlemax hbit
            have hnotmem : ¬ w.bits.mem n := by
              intro hmem
              have hrec : goRecorded g n := (h.recorded n).mp hmem
              exact hbit hrec.2.2
            have hfloorw : w.floor ≤ n := by rw [← h.floor_eq]; exact hle
            have hrecv : Smip.recvPacket w n true = (Smip.accept w n, true) :=
              Smip.recvPacket_accept w n hnotmem hfloorw
            have hpres := goInWindow_correspFull g w h n hle hlemax hbit
            have ih' := ih (goInWindow g n) (Smip.accept w n) hpres
            rw [hstep.1, hrecv]
            constructor
            · simpa [goSteps, recvSteps] using ih'.1
            · simpa [goSteps, recvSteps] using ih'.2

end Smip.ReplayBitmapSpec
