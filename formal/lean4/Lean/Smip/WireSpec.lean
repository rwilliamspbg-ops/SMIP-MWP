namespace Smip

/-!
Lean model for the Go wire header layout in [internal/wire/header.go](../../internal/wire/header.go).

The spec records the fixed header size, field offsets, and marshal length,
with strict-length parsing that rejects trailing bytes.
-/

/-- A wire byte: a canonical byte value in the range `0..255`.

The real Go header uses `uint8`, so every byte is guaranteed to be below 256.
Modeling `Byte` as `Fin 256` puts that invariant in the type itself, so the
marshal/parse theorems no longer need an extra `∀ x ∈ b, x < 256`
hypothesis.  (Previously this was `abbrev Byte := Nat`, which allowed
non-canonical values such as `257` and made the reconstruction/injectivity
statements false without a canonicality assumption.) -/
abbrev Byte := Fin 256

/-- Fixed header size in bytes. -/
def headerSize : Nat := 96

/-- Field offsets in the packed wire header. -/
def srcOffset : Nat := 0
def dstOffset : Nat := 32
def flowOffset : Nat := 64
def seqOffset : Nat := 68
def sessionOffset : Nat := 76
def flagsOffset : Nat := 92
def lenOffset : Nat := 94

/-- The copy-structured wire header. -/
structure WireHeader where
  SrcID : Vector Byte 32
  DstID : Vector Byte 32
  FlowLabel : Nat
  SeqNum : Nat
  SessionID : Vector Byte 16
  Flags : Nat
  Length : Nat
  deriving Repr

/-- Packed bytes are modeled abstractly as the structured header itself. -/
abbrev PackedHeader := WireHeader
/- Concrete byte-level packing for the header. -/

/-- A zero-copy header view over a mutable byte buffer. -/
structure HeaderView where
  buf : List Byte

/-- Zero-copy source-ID setter, modeled as slice replacement in the backing buffer. -/
def setSrcID (v : HeaderView) (id : Vector Byte 32) : HeaderView :=
  { buf := id.toList ++ v.buf.drop 32 }

/-- Zero-copy destination-ID setter, modeled as slice replacement in the backing buffer. -/
def setDstID (v : HeaderView) (id : Vector Byte 32) : HeaderView :=
  { buf := v.buf.take 32 ++ id.toList ++ v.buf.drop 64 }

/-- Zero-copy setters preserve the overall buffer length in the abstract model. -/
theorem setSrcID_preserves_length (v : HeaderView) (id : Vector Byte 32)
    (h : 32 ≤ v.buf.length) :
    (setSrcID v id).buf.length = v.buf.length := by
  simp [setSrcID, List.length_append, List.length_drop, Vector.length_toList]
  omega

/-- Zero-copy setters preserve the overall buffer length in the abstract model. -/
theorem setDstID_preserves_length (v : HeaderView) (id : Vector Byte 32)
    (h : 64 ≤ v.buf.length) :
    (setDstID v id).buf.length = v.buf.length := by
  have hmin : min 32 v.buf.length = 32 := by omega
  simp [setDstID, hmin, List.length_append, List.length_drop, Vector.length_toList]
  omega

/-- Setting the source ID updates the modeled source slice. -/
theorem setSrcID_readback (v : HeaderView) (id : Vector Byte 32) :
    (setSrcID v id).buf.take 32 = id.toList := by
  simp [setSrcID]

/-- Setting the destination ID updates the modeled destination slice. -/
theorem setDstID_readback (v : HeaderView) (id : Vector Byte 32)
    (h : 64 ≤ v.buf.length) :
    ((setDstID v id).buf.drop 32).take 32 = id.toList := by
  have hmin : min 32 v.buf.length = 32 := by omega
  simp [setDstID, hmin]

/-- The low byte of `x`, as a canonical byte (`x % 256 < 256`). -/
def lowByte (x : Nat) : Byte := ⟨x % 256, Nat.mod_lt x (by decide)⟩

/-- Helper: represent natural numbers as big-endian bytes (most-significant first). -/
def natToBytes : Nat → Nat → List Byte
  | 0, _ => []
  | Nat.succ n, x =>
    let tail := natToBytes n (x / 256)
    tail ++ [lowByte x]

def bytesToNat (bs : List Byte) : Nat :=
  bs.foldl (fun (acc : Nat) (b : Byte) => acc * 256 + (b : Nat)) 0

/- Pack a `WireHeader` into a byte list of length `headerSize`. -/
def marshal (h : WireHeader) : List Byte :=
  (h.SrcID.toList) ++ (h.DstID.toList) ++ (natToBytes 4 h.FlowLabel) ++
  (natToBytes 8 h.SeqNum) ++ (h.SessionID.toList) ++ (natToBytes 2 h.Flags) ++ (natToBytes 2 h.Length)

/-- Build a fixed-length vector from a list, carrying the length proof. -/
def vecOfList {α : Type} (l : List α) (n : Nat) (h : l.length = n) : Vector α n :=
  ⟨l.toArray, by simp [h]⟩

/-- Parse a byte list back into a `WireHeader` when its length is exactly
    `headerSize`; any other length returns `none`. -/
def parse (bs : List Byte) : Option WireHeader :=
  if hlt : bs.length < headerSize then none
  else if hgt : headerSize < bs.length then none
  else
    let src := bs.take 32
    let dst := (bs.drop 32).take 32
    let flow := (bs.drop 64).take 4
    let seq := (bs.drop 68).take 8
    let session := (bs.drop 76).take 16
    let flags := (bs.drop 92).take 2
    let len := (bs.drop 94).take 2
    have hge : headerSize ≤ bs.length := by omega
    have h96 : 96 ≤ bs.length := by simpa [headerSize] using hge
    some {
      SrcID := vecOfList src 32 (by
        dsimp [src]
        rw [List.length_take]
        omega),
      DstID := vecOfList dst 32 (by
        dsimp [dst]
        rw [List.length_take, List.length_drop]
        omega),
      FlowLabel := bytesToNat flow,
      SeqNum := bytesToNat seq,
      SessionID := vecOfList session 16 (by
        dsimp [session]
        rw [List.length_take, List.length_drop]
        omega),
      Flags := bytesToNat flags,
      Length := bytesToNat len
    }

/-- The modeled wire header has the same fixed-size layout as the Go struct. -/
theorem header_layout :
    srcOffset = 0 ∧
    dstOffset = 32 ∧
    flowOffset = 64 ∧
    seqOffset = 68 ∧
    sessionOffset = 76 ∧
    flagsOffset = 92 ∧
    lenOffset = 94 ∧
    headerSize = 96 := by
  simp [srcOffset, dstOffset, flowOffset, seqOffset, sessionOffset, flagsOffset, lenOffset, headerSize]

theorem natToBytes_length (n x : Nat) : (natToBytes n x).length = n := by
  induction n generalizing x with
  | zero => simp [natToBytes]
  | succ n ih =>
      simp [natToBytes, ih (x / 256), List.length_append]

/-- Marshalling a header always produces the fixed-size wire representation. -/
theorem marshal_length (h : WireHeader) : (marshal h).length = headerSize := by
  dsimp [marshal, headerSize]
  simp only [List.length_append, Vector.length_toList, natToBytes_length]

/-- `parse` rejects any length other than the fixed 96-byte header, including
    trailing bytes, matching the Go strict-length checks. -/
theorem parse_rejects_non_canonical_length (bs : List Byte) (h : bs.length ≠ headerSize) :
    parse bs = none := by
  by_cases hlt : bs.length < headerSize
  · simp [parse, hlt]
  · by_cases hgt : headerSize < bs.length
    · simp [parse, hgt]
    · exfalso
      apply h
      omega

/-- Marshalling a header always produces a 96-byte input that `parse` accepts. -/
theorem parse_marshal_some (h : WireHeader) : (parse (marshal h)).isSome = true := by
  simp [parse, marshal_length h]

/-- Helper: bytesToNat . natToBytes inverse for fixed-length big-endian representations. -/
theorem bytesToNat_natToBytes_inverse :
  ∀ n x, x < 256 ^ n → bytesToNat (natToBytes n x) = x := by
  intro n
  induction n with
  | zero =>
    intro x hx
    have hp : 256 ^ 0 = 1 := by simp
    have hx0 : x = 0 := by
      simp [hp] at hx
      omega
    dsimp [natToBytes, bytesToNat]
    simp [hx0]
  | succ n ih =>
    intro x hx
    dsimp [natToBytes]
    -- natToBytes (n+1) x = natToBytes n (x / 256) ++ [x % 256]
    have bound_div : x / 256 < 256 ^ n := by
      have hpow : 256 ^ (Nat.succ n) = 256 * 256 ^ n := Nat.pow_succ' (m := 256) (n := n)
      have h' : x < 256 * 256 ^ n := by simpa [hpow] using hx
      rw [Nat.div_lt_iff_lt_mul (by decide : 0 < 256)]
      simpa [Nat.mul_comm] using h'
    have ih_res := ih (x / 256) bound_div
    dsimp [bytesToNat]
    -- bytesToNat (l ++ [b]) = bytesToNat l * 256 + b
    have concat_eq :
            List.foldl (fun (acc : Nat) (b : Byte) => acc * 256 + (b : Nat)) 0
                          (natToBytes n (x / 256) ++ [lowByte x]) =
              bytesToNat (natToBytes n (x / 256)) * 256 + (x % 256) := by
          simp [bytesToNat, lowByte]
    rw [concat_eq, ih_res]
    simpa [Nat.mul_comm] using Nat.div_add_mod x 256


/-- Helper: take a prefix of an append. -/
private theorem smip_take_append_of_length {l₁ l₂ : List α} {n : Nat}
    (h : n = l₁.length) : (l₁ ++ l₂).take n = l₁ := by
  rw [h, List.take_append_length]

/-- Helper: drop a prefix of an append. -/
private theorem smip_drop_append_of_length {l₁ l₂ : List α} {n : Nat}
    (h : n = l₁.length) : (l₁ ++ l₂).drop n = l₂ := by
  rw [h, List.drop_append_length]

/-- Helper: drop two consecutive prefixes from a right-associated append. -/
private theorem smip_drop_append_length_add_right {l₁ l₂ l₃ : List α} {n m k : Nat}
    (h₁ : n = l₁.length) (h₂ : m = l₂.length) (hsum : n + m = k) :
    (l₁ ++ (l₂ ++ l₃)).drop k = l₃ := by
  rw [show k = n + m by rw [hsum]]
  have hdrop : (l₁ ++ (l₂ ++ l₃)).drop (n + m) =
      ((l₁ ++ (l₂ ++ l₃)).drop n).drop m := by
    rw [List.drop_drop]
  rw [hdrop]
  rw [smip_drop_append_of_length (l₁ := l₁) (l₂ := l₂ ++ l₃) h₁]
  rw [smip_drop_append_of_length (l₁ := l₂) (l₂ := l₃) h₂]

/-- `vecOfList` is the vector built from a list and its length proof. -/
private theorem smip_vecOfList_eq {l : List α} {n : Nat} (h : l.length = n)
    (v : Vector α n) (hl : v.toList = l) : Smip.vecOfList l n h = v := by
  cases v with
  | mk toArray size =>
    simp only [Smip.vecOfList] at hl ⊢
    subst l
    simp

theorem marshal_src (h : WireHeader) :
    (marshal h).take 32 = h.SrcID.toList := by
  have hsrc : 32 = h.SrcID.toList.length := by simp [Vector.length_toList]
  rw [marshal]
  simp only [List.append_assoc]
  rw [smip_take_append_of_length (l₁ := h.SrcID.toList)
    (l₂ := h.DstID.toList ++
      (natToBytes 4 h.FlowLabel ++
        (natToBytes 8 h.SeqNum ++
          (h.SessionID.toList ++
            (natToBytes 2 h.Flags ++ natToBytes 2 h.Length)))))
    (n := 32) hsrc]

theorem marshal_dst (h : WireHeader) :
    ((marshal h).drop 32).take 32 = h.DstID.toList := by
  have hsrc : 32 = h.SrcID.toList.length := by simp [Vector.length_toList]
  have hdst : 32 = h.DstID.toList.length := by simp [Vector.length_toList]
  rw [marshal]
  simp only [List.append_assoc]
  rw [smip_drop_append_of_length (l₁ := h.SrcID.toList)
    (l₂ := h.DstID.toList ++
      (natToBytes 4 h.FlowLabel ++
        (natToBytes 8 h.SeqNum ++
          (h.SessionID.toList ++
            (natToBytes 2 h.Flags ++ natToBytes 2 h.Length)))))
    (n := 32) hsrc]
  rw [smip_take_append_of_length (l₁ := h.DstID.toList)
    (l₂ := natToBytes 4 h.FlowLabel ++
      (natToBytes 8 h.SeqNum ++
        (h.SessionID.toList ++
          (natToBytes 2 h.Flags ++ natToBytes 2 h.Length))))
    (n := 32) hdst]

theorem marshal_flow (h : WireHeader) :
    ((marshal h).drop 64).take 4 = natToBytes 4 h.FlowLabel := by
  have hsrc : 32 = h.SrcID.toList.length := by simp [Vector.length_toList]
  have hdst : 32 = h.DstID.toList.length := by simp [Vector.length_toList]
  have hflow : 4 = (natToBytes 4 h.FlowLabel).length := by
    simp [natToBytes_length]
  rw [marshal]
  simp only [List.append_assoc]
  rw [smip_drop_append_length_add_right (l₁ := h.SrcID.toList) (l₂ := h.DstID.toList)
    (l₃ := natToBytes 4 h.FlowLabel ++
      (natToBytes 8 h.SeqNum ++
        (h.SessionID.toList ++
          (natToBytes 2 h.Flags ++ natToBytes 2 h.Length))))
    (n := 32) (m := 32) (k := 64) hsrc hdst (by decide)]
  rw [smip_take_append_of_length (l₁ := natToBytes 4 h.FlowLabel)
    (l₂ := natToBytes 8 h.SeqNum ++
      (h.SessionID.toList ++
        (natToBytes 2 h.Flags ++ natToBytes 2 h.Length)))
    (n := 4) hflow]

theorem marshal_seq (h : WireHeader) :
    ((marshal h).drop 68).take 8 = natToBytes 8 h.SeqNum := by
  have hsrc : 32 = h.SrcID.toList.length := by simp [Vector.length_toList]
  have hdst : 32 = h.DstID.toList.length := by simp [Vector.length_toList]
  have hflow : 4 = (natToBytes 4 h.FlowLabel).length := by
    simp [natToBytes_length]
  have hseq : 8 = (natToBytes 8 h.SeqNum).length := by
    simp [natToBytes_length]
  rw [marshal]
  simp only [List.append_assoc]
  rw [show 68 = 64 + 4 by decide]
  rw [← List.drop_drop]
  rw [smip_drop_append_length_add_right (l₁ := h.SrcID.toList) (l₂ := h.DstID.toList)
    (l₃ := natToBytes 4 h.FlowLabel ++
      (natToBytes 8 h.SeqNum ++
        (h.SessionID.toList ++
          (natToBytes 2 h.Flags ++ natToBytes 2 h.Length))))
    (n := 32) (m := 32) (k := 64) hsrc hdst (by decide)]
  rw [smip_drop_append_of_length (l₁ := natToBytes 4 h.FlowLabel)
    (l₂ := natToBytes 8 h.SeqNum ++
      (h.SessionID.toList ++
        (natToBytes 2 h.Flags ++ natToBytes 2 h.Length)))
    (n := 4) hflow]
  rw [smip_take_append_of_length (l₁ := natToBytes 8 h.SeqNum)
    (l₂ := h.SessionID.toList ++
      (natToBytes 2 h.Flags ++ natToBytes 2 h.Length))
    (n := 8) hseq]

theorem marshal_session (h : WireHeader) :
    ((marshal h).drop 76).take 16 = h.SessionID.toList := by
  have hsrc : 32 = h.SrcID.toList.length := by simp [Vector.length_toList]
  have hdst : 32 = h.DstID.toList.length := by simp [Vector.length_toList]
  have hflow : 4 = (natToBytes 4 h.FlowLabel).length := by
    simp [natToBytes_length]
  have hseq : 8 = (natToBytes 8 h.SeqNum).length := by
    simp [natToBytes_length]
  rw [marshal]
  simp only [List.append_assoc]
  rw [show 76 = 64 + 12 by decide]
  rw [← List.drop_drop]
  rw [smip_drop_append_length_add_right (l₁ := h.SrcID.toList) (l₂ := h.DstID.toList)
    (l₃ := natToBytes 4 h.FlowLabel ++
      (natToBytes 8 h.SeqNum ++
        (h.SessionID.toList ++
          (natToBytes 2 h.Flags ++ natToBytes 2 h.Length))))
    (n := 32) (m := 32) (k := 64) hsrc hdst (by decide)]
  rw [smip_drop_append_length_add_right
    (l₁ := natToBytes 4 h.FlowLabel)
    (l₂ := natToBytes 8 h.SeqNum)
    (l₃ := h.SessionID.toList ++
      (natToBytes 2 h.Flags ++ natToBytes 2 h.Length))
    (n := 4) (m := 8) (k := 12) hflow hseq (by decide)]
  rw [smip_take_append_of_length (l₁ := h.SessionID.toList)
    (l₂ := natToBytes 2 h.Flags ++ natToBytes 2 h.Length)
    (n := 16) (by simp [Vector.length_toList])]

theorem marshal_flags (h : WireHeader) :
    ((marshal h).drop 92).take 2 = natToBytes 2 h.Flags := by
  have hsrc : 32 = h.SrcID.toList.length := by simp [Vector.length_toList]
  have hdst : 32 = h.DstID.toList.length := by simp [Vector.length_toList]
  have hflow : 4 = (natToBytes 4 h.FlowLabel).length := by
    simp [natToBytes_length]
  have hseq : 8 = (natToBytes 8 h.SeqNum).length := by
    simp [natToBytes_length]
  have hsess : 16 = h.SessionID.toList.length := by simp [Vector.length_toList]
  have hflags : 2 = (natToBytes 2 h.Flags).length := by
    simp [natToBytes_length]
  rw [marshal]
  simp only [List.append_assoc]
  rw [show 92 = 76 + 16 by decide]
  rw [← List.drop_drop]
  rw [show 76 = 64 + 12 by decide]
  rw [← List.drop_drop]
  rw [smip_drop_append_length_add_right (l₁ := h.SrcID.toList) (l₂ := h.DstID.toList)
    (l₃ := natToBytes 4 h.FlowLabel ++
      (natToBytes 8 h.SeqNum ++
        (h.SessionID.toList ++
          (natToBytes 2 h.Flags ++ natToBytes 2 h.Length))))
    (n := 32) (m := 32) (k := 64) hsrc hdst (by decide)]
  rw [smip_drop_append_length_add_right
    (l₁ := natToBytes 4 h.FlowLabel)
    (l₂ := natToBytes 8 h.SeqNum)
    (l₃ := h.SessionID.toList ++
      (natToBytes 2 h.Flags ++ natToBytes 2 h.Length))
    (n := 4) (m := 8) (k := 12) hflow hseq (by decide)]
  rw [smip_drop_append_of_length (l₁ := h.SessionID.toList)
    (l₂ := natToBytes 2 h.Flags ++ natToBytes 2 h.Length)
    (n := 16) hsess]
  rw [smip_take_append_of_length (l₁ := natToBytes 2 h.Flags)
    (l₂ := natToBytes 2 h.Length)
    (n := 2) hflags]

theorem marshal_len (h : WireHeader) :
    ((marshal h).drop 94).take 2 = natToBytes 2 h.Length := by
  have hsrc : 32 = h.SrcID.toList.length := by simp [Vector.length_toList]
  have hdst : 32 = h.DstID.toList.length := by simp [Vector.length_toList]
  have hflow : 4 = (natToBytes 4 h.FlowLabel).length := by
    simp [natToBytes_length]
  have hseq : 8 = (natToBytes 8 h.SeqNum).length := by
    simp [natToBytes_length]
  have hsess : 16 = h.SessionID.toList.length := by simp [Vector.length_toList]
  have hflags : 2 = (natToBytes 2 h.Flags).length := by
    simp [natToBytes_length]
  rw [marshal]
  simp only [List.append_assoc]
  rw [show 94 = 92 + 2 by decide]
  rw [← List.drop_drop]
  rw [show 92 = 76 + 16 by decide]
  rw [← List.drop_drop]
  rw [show 76 = 64 + 12 by decide]
  rw [← List.drop_drop]
  rw [smip_drop_append_length_add_right (l₁ := h.SrcID.toList) (l₂ := h.DstID.toList)
    (l₃ := natToBytes 4 h.FlowLabel ++
      (natToBytes 8 h.SeqNum ++
        (h.SessionID.toList ++
          (natToBytes 2 h.Flags ++ natToBytes 2 h.Length))))
    (n := 32) (m := 32) (k := 64) hsrc hdst (by decide)]
  rw [smip_drop_append_length_add_right
    (l₁ := natToBytes 4 h.FlowLabel)
    (l₂ := natToBytes 8 h.SeqNum)
    (l₃ := h.SessionID.toList ++
      (natToBytes 2 h.Flags ++ natToBytes 2 h.Length))
    (n := 4) (m := 8) (k := 12) hflow hseq (by decide)]
  rw [smip_drop_append_of_length (l₁ := h.SessionID.toList)
    (l₂ := natToBytes 2 h.Flags ++ natToBytes 2 h.Length)
    (n := 16) hsess]
  rw [smip_drop_append_of_length (l₁ := natToBytes 2 h.Flags)
    (l₂ := natToBytes 2 h.Length)
    (n := 2) hflags]
  simpa [natToBytes_length] using
    (List.take_length (l := natToBytes 2 h.Length))


/-- Round-trip: parsing a marshaled header recovers the header when every
    numeric field fits its declared width. -/
theorem parse_marshal_roundtrip (h : WireHeader)
    (h_flow_bound : h.FlowLabel < 256 ^ 4)
    (h_seq_bound : h.SeqNum < 256 ^ 8)
    (h_flags_bound : h.Flags < 256 ^ 2)
    (h_len_bound : h.Length < 256 ^ 2) :
    parse (marshal h) = some h := by
  have hsrc := marshal_src h
  have hdst := marshal_dst h
  have hflow := marshal_flow h
  have hseq := marshal_seq h
  have hsess := marshal_session h
  have hflags := marshal_flags h
  have hlen := marshal_len h
  have hsrc' : List.take 32 (marshal h) = h.SrcID.toList := hsrc
  have hdst' : List.take 32 (List.drop 32 (marshal h)) = h.DstID.toList := hdst
  have hflow' : List.take 4 (List.drop 64 (marshal h)) = natToBytes 4 h.FlowLabel := hflow
  have hseq' : List.take 8 (List.drop 68 (marshal h)) = natToBytes 8 h.SeqNum := hseq
  have hsess' : List.take 16 (List.drop 76 (marshal h)) = h.SessionID.toList := hsess
  have hflags' : List.take 2 (List.drop 92 (marshal h)) = natToBytes 2 h.Flags := hflags
  have hlen' : List.take 2 (List.drop 94 (marshal h)) = natToBytes 2 h.Length := hlen
  have hsrcv : vecOfList h.SrcID.toList 32 (by simp [Vector.length_toList]) = h.SrcID :=
    smip_vecOfList_eq (by simp [Vector.length_toList]) h.SrcID rfl
  have hdstv : vecOfList h.DstID.toList 32 (by simp [Vector.length_toList]) = h.DstID :=
    smip_vecOfList_eq (by simp [Vector.length_toList]) h.DstID rfl
  have hsessv : vecOfList h.SessionID.toList 16 (by simp [Vector.length_toList]) = h.SessionID :=
    smip_vecOfList_eq (by simp [Vector.length_toList]) h.SessionID rfl
  have hflow_inv := bytesToNat_natToBytes_inverse 4 h.FlowLabel h_flow_bound
  have hseq_inv := bytesToNat_natToBytes_inverse 8 h.SeqNum h_seq_bound
  have hflags_inv := bytesToNat_natToBytes_inverse 2 h.Flags h_flags_bound
  have hlen_inv := bytesToNat_natToBytes_inverse 2 h.Length h_len_bound
  dsimp [parse]
  simp only [marshal_length h]
  simp [hsrc', hdst', hflow', hseq', hsess', hflags', hlen',
    hsrcv, hdstv, hsessv, hflow_inv, hseq_inv, hflags_inv, hlen_inv]

end Smip
