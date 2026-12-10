import Smip.WireSpec

namespace Smip

/-!
# Layer-1 wire security specification

This file extends the abstract byte-level model of `Smip.WireSpec` with
Layer-1 framing and fail-closed validation properties.

**Model scope.** `Smip.WireSpec.Byte` is `Fin 256`, i.e. the type of canonical
`uint8` values, so every element of a `List Byte` is automatically in `0..255`.
No canonical-byte hypothesis is needed on reconstruction or injectivity:
`eq_natToBytes_canonical` (below) shows any byte list is the big-endian encoding
of its numeric value, and hence a parsed 96-byte buffer equals `marshal h`.

This is an abstract security model, not a claim about the exact control flow of
the real Go parser.  `reservedFlags` and `parseValid` model a stricter
validator; they do not assert what the current Go implementation does.
-/

/-- Helper: folding the big-endian accumulator over a list. -/
private theorem foldl_bytesToNat (acc : Nat) (l : List Byte) :
    l.foldl (fun (acc : Nat) (b : Byte) => acc * 256 + (b : Nat)) acc =
      acc * 256 ^ l.length + bytesToNat l := by
  induction l generalizing acc with
  | nil => simp [bytesToNat]
  | cons b l ih =>
      rw [List.foldl_cons, ih (acc * 256 + (b : Nat))]
      rw [show bytesToNat (b :: l) =
            l.foldl (fun (acc : Nat) (b : Byte) => acc * 256 + (b : Nat)) b by
          simp [bytesToNat, List.foldl_cons]]
      rw [ih b, List.length_cons, Nat.pow_succ']
      rw [Nat.add_mul]
      ac_rfl

/-- Helper: `bytesToNat` of a cons cell. -/
private theorem bytesToNat_cons (a : Byte) (l : List Byte) :
    bytesToNat (a :: l) = (a : Nat) * 256 ^ l.length + bytesToNat l := by
  have h := foldl_bytesToNat (a : Nat) l
  simpa [bytesToNat, List.foldl_cons] using h

/-- Helper: `bytesToNat` respects concatenation, shifting the left part by the
    length of the right part. -/
private theorem bytesToNat_append (l₁ l₂ : List Byte) :
    bytesToNat (l₁ ++ l₂) = bytesToNat l₁ * 256 ^ l₂.length + bytesToNat l₂ := by
  induction l₁ with
  | nil => simp [bytesToNat]
  | cons b l ih =>
      rw [List.cons_append, bytesToNat_cons b (l ++ l₂), ih, List.length_append, Nat.pow_add,
        bytesToNat_cons b l, Nat.add_mul]
      simp only [Nat.add_comm, Nat.add_left_comm, Nat.mul_comm, Nat.mul_left_comm]

/-- Helper: removing the last element appends it back. -/
private theorem dropLast_append_getLast (l : List Byte) (h : l ≠ []) :
    l = l.dropLast ++ [l.getLast h] := by
  induction l with
  | nil => cases h rfl
  | cons b l ih =>
      cases l with
      | nil => simp [List.dropLast, List.getLast]
      | cons b' l' =>
          have h' : b' :: l' ≠ [] := by simp
          conv =>
            lhs
            rw [ih h']
          rfl

/-- Helper: membership in a suffix implies membership in the list. -/
private theorem mem_dropLast_mem (l : List Byte) (x : Byte) (hx : x ∈ l.dropLast) : x ∈ l := by
  cases l with
  | nil => simp at hx
  | cons b l' =>
      have hne : b :: l' ≠ [] := by simp
      have h := dropLast_append_getLast (b :: l') hne
      rw [h]
      exact List.mem_append_left _ hx

/-- Any canonical list is the big-endian encoding of its numeric value. -/
private theorem eq_natToBytes_of_all_lt_aux (n : Nat) (l : List Byte) (hl : l.length = n)
    (hbytes : ∀ x ∈ l, (x : Nat) < 256) : l = natToBytes n (bytesToNat l) := by
  induction n generalizing l with
  | zero =>
      have hl0 : l = [] := List.length_eq_zero_iff.mp hl
      subst l
      rfl
  | succ n ih =>
      cases l with
      | nil =>
          exfalso
          have h0 : (0 : Nat) = n + 1 := hl
          omega
      | cons b l' =>
          cases l' with
          | nil =>
              have hn : n = 0 := by
                have := hl
                simp at this
                omega
              subst n
              have hb : (b : Nat) < 256 := hbytes b (by simp : b ∈ [b])
              simp [natToBytes, bytesToNat, lowByte, Nat.mod_eq_of_lt hb]
          | cons b' l'' =>
              have htail : b' :: l'' ≠ [] := by simp
              have hpre : (b :: (b' :: l'').dropLast).length = n := by
                have h1 : (b :: (b' :: l'').dropLast).length = (b :: b' :: l'').length - 1 := by
                  simp [List.length_dropLast]
                rw [h1, hl]
                simp
              have hsplit : b :: b' :: l'' =
                  (b :: (b' :: l'').dropLast) ++ [(b' :: l'').getLast htail] := by
                have htail' := dropLast_append_getLast (b' :: l'') htail
                conv =>
                  lhs
                  rw [htail']
                simp
              have hmem : ∀ x ∈ (b :: (b' :: l'').dropLast), (x : Nat) < 256 := by
                intro x hx
                exact hbytes x (by rw [hsplit]; exact List.mem_append_left _ hx)
              have hIH := ih (b :: (b' :: l'').dropLast) hpre hmem
              have hx : bytesToNat (b :: b' :: l'') =
                  bytesToNat (b :: (b' :: l'').dropLast) * 256 + (b' :: l'').getLast htail := by
                rw [hsplit, bytesToNat_append]
                simp [bytesToNat]
              have hlz : ((b' :: l'').getLast htail : Nat) < 256 :=
                hbytes _ (by rw [hsplit]; simp)
              have hhi : bytesToNat (b :: (b' :: l'').dropLast) * 256 + (b' :: l'').getLast htail
                  < (bytesToNat (b :: (b' :: l'').dropLast) + 1) * 256 := by
                rw [Nat.add_mul, Nat.one_mul]
                exact Nat.add_lt_add_left hlz _
              have hdiv : bytesToNat (b :: b' :: l'') / 256
                  = bytesToNat (b :: (b' :: l'').dropLast) := by
                rw [hx]
                exact Nat.div_eq_of_lt_le
                  (k := bytesToNat (b :: (b' :: l'').dropLast))
                  (n := 256)
                  (m := bytesToNat (b :: (b' :: l'').dropLast) * 256 + (b' :: l'').getLast htail)
                  (Nat.le_add_right _ _) hhi
              have hmod : bytesToNat (b :: b' :: l'') % 256 = (b' :: l'').getLast htail := by
                rw [hx, Nat.mul_comm (bytesToNat (b :: (b' :: l'').dropLast)) 256,
                  Nat.mul_add_mod, Nat.mod_eq_of_lt hlz]
              have hdiv' : bytesToNat
                  ((b :: (b' :: l'').dropLast) ++ [(b' :: l'').getLast htail]) / 256
                  = bytesToNat (b :: (b' :: l'').dropLast) := by
                rw [← hsplit]
                exact hdiv
              have hmod' : bytesToNat
                  ((b :: (b' :: l'').dropLast) ++ [(b' :: l'').getLast htail]) % 256
                  = (b' :: l'').getLast htail := by
                rw [← hsplit]
                exact hmod
              have hlow : lowByte (bytesToNat
                  ((b :: (b' :: l'').dropLast) ++ [(b' :: l'').getLast htail]))
                  = (b' :: l'').getLast htail := by
                apply Fin.ext
                rw [← hsplit]
                exact hmod
              have hnat : natToBytes (n + 1)
                  (bytesToNat ((b :: (b' :: l'').dropLast) ++ [(b' :: l'').getLast htail]))
                  = natToBytes n (bytesToNat (b :: (b' :: l'').dropLast))
                    ++ [(b' :: l'').getLast htail] := by
                rw [show natToBytes (n + 1)
                    (bytesToNat ((b :: (b' :: l'').dropLast) ++ [(b' :: l'').getLast htail]))
                    = natToBytes n
                        ((bytesToNat ((b :: (b' :: l'').dropLast) ++ [(b' :: l'').getLast htail])) / 256)
                        ++ [lowByte (bytesToNat ((b :: (b' :: l'').dropLast) ++ [(b' :: l'').getLast htail]))]
                    by simp [natToBytes]]
                rw [hdiv', hlow]
              calc
                b :: b' :: l'' = (b :: (b' :: l'').dropLast) ++ [(b' :: l'').getLast htail] := hsplit
                _ = natToBytes n (bytesToNat (b :: (b' :: l'').dropLast))
                    ++ [(b' :: l'').getLast htail] := by
                      conv =>
                        lhs
                        rw [hIH]
                _ = natToBytes (n + 1) (bytesToNat (b :: b' :: l'')) := by
                      rw [hsplit, hnat]

/-- Any canonical list is the big-endian encoding of its numeric value. -/
private theorem eq_natToBytes_of_all_lt (l : List Byte) (h : ∀ x ∈ l, (x : Nat) < 256) :
    l = natToBytes l.length (bytesToNat l) :=
  eq_natToBytes_of_all_lt_aux l.length l rfl h

/-- Any canonical byte list (`Byte = Fin 256`) is the big-endian encoding of
    its numeric value; no extra canonicality hypothesis is required. -/
private theorem eq_natToBytes_canonical (l : List Byte) :
    l = natToBytes l.length (bytesToNat l) :=
  eq_natToBytes_of_all_lt l (fun x _ => x.isLt)

/-- A fixed-length slice of a canonical buffer is the big-endian encoding of
    the natural number it holds. -/
private theorem drop_take_eq_natToBytes (b : List Byte) (hb : b.length = headerSize)
    (off len : Nat) (hoff : off + len ≤ headerSize) :
    (b.drop off).take len = natToBytes len (bytesToNat ((b.drop off).take len)) := by
  have hlen : ((b.drop off).take len).length = len := by
    rw [List.length_take, List.length_drop, hb]
    have hmin : min len (headerSize - off) = len := by
      have : len ≤ headerSize - off := by omega
      exact Nat.min_eq_left this
    rw [hmin]
  have h := eq_natToBytes_canonical ((b.drop off).take len)
  rwa [hlen] at h

/-- Decompose a 96-byte buffer into its seven fixed-width field slices. -/
private theorem split96 (b : List Byte) (hb : b.length = headerSize) :
    b = b.take 32 ++ (b.drop 32).take 32 ++ (b.drop 64).take 4
      ++ (b.drop 68).take 8 ++ (b.drop 76).take 16
      ++ (b.drop 92).take 2 ++ (b.drop 94).take 2 := by
  have h1 : b.drop 32 = (b.drop 32).take 32 ++ b.drop 64 := by
    simpa [List.drop_drop] using (List.take_append_drop 32 (b.drop 32)).symm
  have h2 : b.drop 64 = (b.drop 64).take 4 ++ b.drop 68 := by
    simpa [List.drop_drop] using (List.take_append_drop 4 (b.drop 64)).symm
  have h3 : b.drop 68 = (b.drop 68).take 8 ++ b.drop 76 := by
    simpa [List.drop_drop] using (List.take_append_drop 8 (b.drop 68)).symm
  have h4 : b.drop 76 = (b.drop 76).take 16 ++ b.drop 92 := by
    simpa [List.drop_drop] using (List.take_append_drop 16 (b.drop 76)).symm
  have h5 : b.drop 92 = (b.drop 92).take 2 ++ b.drop 94 := by
    simpa [List.drop_drop] using (List.take_append_drop 2 (b.drop 92)).symm
  have h6 : b.drop 94 = (b.drop 94).take 2 ++ b.drop 96 := by
    simpa [List.drop_drop] using (List.take_append_drop 2 (b.drop 94)).symm
  have h7 : b.drop 96 = [] := by
    simp [headerSize, hb]
  conv =>
    lhs
    rw [← List.take_append_drop 32 b]
    rw [h1]
    rw [← List.append_assoc]
    rw [h2]
    rw [← List.append_assoc]
    rw [h3]
    rw [← List.append_assoc]
    rw [h4]
    rw [← List.append_assoc]
    rw [h5]
    rw [← List.append_assoc]
    rw [h6]
    rw [← List.append_assoc]
    rw [h7]
    rw [List.append_nil]

/-- A canonical 96-byte buffer that parses to `h` is exactly `marshal h`. -/
private theorem parse_eq_marshal_of_length (b : List Byte) (h : WireHeader)
    (hb : b.length = headerSize)
    (hp : parse b = some h) : b = marshal h := by
  simp [parse, headerSize, hb] at hp
  conv =>
    lhs
    rw [split96 b hb]
  rw [← hp]
  simp only [marshal]
  conv =>
    lhs
    rw [drop_take_eq_natToBytes b hb 64 4 (by decide),
      drop_take_eq_natToBytes b hb 68 8 (by decide),
      drop_take_eq_natToBytes b hb 92 2 (by decide),
      drop_take_eq_natToBytes b hb 94 2 (by decide)]
  simp [vecOfList]

/-- **Parse injectivity on fixed 96-byte headers.**  If two 96-byte buffers
    (canonical bytes by construction) both parse to the same header, they are
    equal. -/
theorem parse_injective_of_fixed_length (b₁ b₂ : List Byte) (h : WireHeader)
    (h₁ : b₁.length = headerSize) (h₂ : b₂.length = headerSize)
    (hp₁ : parse b₁ = some h) (hp₂ : parse b₂ = some h) : b₁ = b₂ := by
  have r₁ : b₁ = marshal h := parse_eq_marshal_of_length b₁ h h₁ hp₁
  have r₂ : b₂ = marshal h := parse_eq_marshal_of_length b₂ h h₂ hp₂
  rw [r₁, r₂]

/-- A wire frame: a fixed 96-byte header plus a payload whose length is
    declared by the header's `Length` field. -/
structure Frame where
  header : WireHeader
  payload : List Byte
  deriving Repr

/-- Parse the fixed 96-byte prefix of `buf` and accept the frame only when the
    remaining payload length equals the header's declared `Length`.  Buffers
    shorter than the header are rejected, as are trailing bytes whose length
    disagrees with the declared length. -/
def parseFrame (buf : List Byte) : Option Frame :=
  match parse (buf.take headerSize) with
  | some h =>
      let payload := buf.drop headerSize
      if h.Length = payload.length then some { header := h, payload := payload } else none
  | none => none

/-- **Framing soundness.**  If `parseFrame` accepts a frame, the payload length
    equals the header's declared `Length` and the buffer length is exactly the
    header plus the payload. -/
theorem parseFrame_sound (buf : List Byte) (h : WireHeader) (p : List Byte)
    (hf : parseFrame buf = some { header := h, payload := p }) :
    p.length = h.Length ∧ buf.length = headerSize + p.length := by
  unfold parseFrame at hf
  cases hparse : parse (buf.take headerSize) with
  | some h' =>
      rw [hparse] at hf
      simp at hf
      rcases hf with ⟨hcond, hh, hp⟩
      have htake_len : (buf.take headerSize).length = headerSize := by
        by_cases hne : (buf.take headerSize).length = headerSize
        · exact hne
        · exfalso
          have hnone : parse (buf.take headerSize) = none :=
            parse_rejects_non_canonical_length _ hne
          have hsome : parse (buf.take headerSize) = some h' := hparse
          rw [hnone] at hsome
          cases hsome
      have hge : headerSize ≤ buf.length := by
        have hmin : min headerSize buf.length = headerSize := by
          have h := htake_len
          rw [List.length_take] at h
          exact h
        rw [Nat.min_def] at hmin
        by_cases hab : headerSize ≤ buf.length
        · simp [hab] at hmin
          exact hab
        · simp [hab] at hmin
          omega
      constructor
      · rw [← hp, List.length_drop, ← hcond, hh]
      · rw [← hp, List.length_drop]
        omega
  | none => simp [hparse] at hf

/-- A buffer shorter than the fixed header is rejected. -/
theorem parseFrame_truncated (buf : List Byte) (hl : buf.length < headerSize) :
    parseFrame buf = none := by
  have hparse : parse (buf.take headerSize) = none :=
    parse_rejects_non_canonical_length _ (by
      rw [List.length_take]
      have hmin : min headerSize buf.length = buf.length :=
        Nat.min_eq_right (by omega)
      rw [hmin]
      omega)
  simp [parseFrame, hparse]

/-- A buffer of length `96 + n` whose header declares a length different from
    `n` is rejected. -/
theorem parseFrame_rejects_length_mismatch (buf : List Byte) (n : Nat) (h : WireHeader)
    (hlen : buf.length = headerSize + n)
    (hparse : parse (buf.take headerSize) = some h)
    (hmismatch : h.Length ≠ n) :
    parseFrame buf = none := by
  have hdrop : (buf.drop headerSize).length = n := by
    rw [List.length_drop, hlen]
    omega
  simp [parseFrame, hparse, hdrop, hmismatch]

/-- A marshaled header followed by a payload of the declared length is accepted
    with exactly that payload. -/
theorem parseFrame_marshal (h : WireHeader) (p : List Byte)
    (h_flow : h.FlowLabel < 256 ^ 4) (h_seq : h.SeqNum < 256 ^ 8)
    (h_flags : h.Flags < 256 ^ 2) (h_len : h.Length < 256 ^ 2)
    (hp : p.length = h.Length) :
    parseFrame (marshal h ++ p) = some { header := h, payload := p } := by
  have hparse : parse (marshal h) = some h :=
    parse_marshal_roundtrip h h_flow h_seq h_flags h_len
  have htake : (marshal h ++ p).take headerSize = marshal h := by
    rw [← marshal_length h]
    exact List.take_append_length
  have hdrop : (marshal h ++ p).drop headerSize = p := by
    have hlen : (marshal h).length = headerSize := marshal_length h
    rw [List.drop_append, hlen]
    have hnil : (marshal h).drop headerSize = [] := by
      apply List.eq_nil_of_length_eq_zero
      simp [List.length_drop, hlen]
    simp [hnil]
  simp [parseFrame, htake, hdrop, hparse, hp]


/-- Reserved flag bits that must be clear for the fail-closed validator. -/
def reservedFlags : Nat := 0xFFFC

/-- The 16-bit flags field of a 96-byte buffer, read big-endian. -/
def flagsOf (bs : List Byte) : Nat := bytesToNat (List.take 2 (bs.drop 92))

/-- Fail-closed validation: accept a 96-byte buffer only when its reserved flag
    bits are clear; otherwise return `none`.  This is an abstract security-model
    extension, not a claim about the exact behaviour of the real Go parser. -/
def parseValid (bs : List Byte) : Option WireHeader :=
  if bs.length = headerSize ∧ Nat.land (flagsOf bs) reservedFlags = 0 then parse bs else none

/-- **Reserved-flag fail-closed.**  A canonical-length buffer with any reserved
    flag bit set is rejected with `none`. -/
theorem parseValid_rejects_reserved_flags (bs : List Byte)
    (hlen : bs.length = headerSize)
    (hflags : Nat.land (flagsOf bs) reservedFlags ≠ 0) :
    parseValid bs = none := by
  unfold parseValid
  rw [hlen]
  simp only [true_and]
  rw [if_neg hflags]

/-- With the reserved bits clear, strict validation agrees with `parse`. -/
theorem parseValid_eq_parse (bs : List Byte) (hlen : bs.length = headerSize)
    (hflags : Nat.land (flagsOf bs) reservedFlags = 0) :
    parseValid bs = parse bs := by
  unfold parseValid
  rw [hlen]
  simp only [true_and]
  rw [if_pos hflags]

/-- The flags field of a marshaled header is exactly the header's `Flags`. -/
theorem flagsOf_marshal (h : WireHeader) (hh : h.Flags < 256 ^ 2) :
    flagsOf (marshal h) = h.Flags := by
  simp [flagsOf, marshal_flags h, bytesToNat_natToBytes_inverse 2 h.Flags hh]

/-- A marshaled header with clear reserved flags validates to the header itself. -/
theorem parseValid_marshal_some (h : WireHeader)
    (h_flow : h.FlowLabel < 256 ^ 4) (h_seq : h.SeqNum < 256 ^ 8)
    (h_flags : h.Flags < 256 ^ 2) (h_len : h.Length < 256 ^ 2)
    (hres : Nat.land h.Flags reservedFlags = 0) :
    parseValid (marshal h) = some h := by
  have hlen : (marshal h).length = headerSize := marshal_length h
  have hflags : Nat.land (flagsOf (marshal h)) reservedFlags = 0 := by
    rw [flagsOf_marshal h h_flags]
    exact hres
  unfold parseValid
  rw [hlen]
  simp only [true_and]
  rw [if_pos hflags]
  exact parse_marshal_roundtrip h h_flow h_seq h_flags h_len


/-- Roadmap-name alias for the fixed-length injectivity theorem. -/
theorem parse_injective_on_header_len (b₁ b₂ : List Byte) (h : WireHeader)
    (h₁ : b₁.length = headerSize) (h₂ : b₂.length = headerSize)
    (hp₁ : parse b₁ = some h) (hp₂ : parse b₂ = some h) : b₁ = b₂ :=
  parse_injective_of_fixed_length b₁ b₂ h h₁ h₂ hp₁ hp₂

/-- Roadmap-name alias for the frame framing soundness theorem. -/
theorem parseFrame_length_sound (buf : List Byte) (h : WireHeader) (p : List Byte)
    (hf : parseFrame buf = some { header := h, payload := p }) :
    p.length = h.Length ∧ buf.length = headerSize + p.length :=
  parseFrame_sound buf h p hf
end Smip
