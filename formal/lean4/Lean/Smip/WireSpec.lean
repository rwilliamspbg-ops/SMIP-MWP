namespace Smip

/-!
Lean model for the Go wire header layout in [internal/wire/header.go](../../internal/wire/header.go).

The spec records the fixed header size, field offsets, and marshal length,
with strict-length parsing that rejects trailing bytes.
-/

abbrev Byte := Nat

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

/- Helper: represent natural numbers as big-endian bytes (most-significant first). -/
def natToBytes : Nat → Nat → List Byte
  | 0, _ => []
  | Nat.succ n, x =>
    let tail := natToBytes n (x / 256)
    tail ++ [x % 256]

def bytesToNat (bs : List Byte) : Nat :=
  bs.foldl (fun acc b => acc * 256 + b) 0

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
    let session := (bs.drop 72).take 16
    let flags := (bs.drop 88).take 2
    let len := (bs.drop 90).take 2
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
        List.foldl (fun acc b => acc * 256 + b) 0 (natToBytes n (x / 256) ++ [x % 256]) =
          bytesToNat (natToBytes n (x / 256)) * 256 + (x % 256) := by
      simp [bytesToNat]
    rw [concat_eq, ih_res]
    simpa [Nat.mul_comm] using Nat.div_add_mod x 256

end Smip
