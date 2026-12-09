import Smip.CryptoHandshakeSpec

/-!
# Abstract handshake security and amplification model

This file models the *control flow* of a cookie-based handshake at an
abstract level. It is **not** a proof about a concrete post-quantum hybrid
handshake: no X25519/ML-KEM/HKDF operations, transcript bytes, certificate
parsing, or timing are modeled. `Bool` values stand for the results of
unmodeled verification procedures. The Go implementation's concrete cookie
logic is likewise not modeled here.

Two independent abstract models are included:

1. A four-phase handshake state machine (`Init`, `HandshakePending`,
   `Established`, `Failed`) whose `advance` step requires both a valid peer
   authentication and a valid transcript before `Established`.
2. A responder amplification model tracking `bytesReceived`, `bytesSent`,
   `cookieValid`, and a 3x pre-verification budget.

The design goal is fail-closed behaviour: every transition into `Established`
is guarded by both checks, and pre-cookie responder traffic is bounded by
three times the bytes received.
-/

namespace Smip

/-!
## 1. Abstract handshake state machine
-/

/-- Abstract handshake phases: `init` (Init), `pending` (HandshakePending),
    `established` (Established), and `failed` (Failed).

Named `HandshakeControlPhase` rather than `HandshakePhase` to avoid a name
clash with `Smip.HandshakePhase` in `CryptoHandshakeSpec`, which models the
Go controller's retry/timeout lifecycle (`uninitialized`,
`awaitingPeerPubkey`, `readyForAuth`, `timedOut`) and has no distinct
`Failed` state. This model needs an explicit failure state for fail-closed
reasoning. -/
inductive HandshakeControlPhase where
  | init
  | pending
  | established
  | failed
  deriving Repr, DecidableEq

/-- One handshake input: the result of authenticating the peer and checking
    the transcript. Both must hold for `Established`. -/
structure HandshakeInput where
  authValid : Bool
  transcriptValid : Bool
  deriving Repr, DecidableEq

/-- Abstract controller state. The `Bool` fields are the strongest
    verification results observed so far; they are bookkeeping only, since
    every transition is driven by the current `HandshakeInput`. -/
structure HandshakeState where
  phase : HandshakeControlPhase
  authenticated : Bool
  transcriptVerified : Bool
  deriving Repr, DecidableEq

/-- Initial controller state: no phase has been attempted. -/
def initialHandshakeState : HandshakeState :=
  { phase := .init, authenticated := false, transcriptVerified := false }

/-- One controller step.

From `Init` or `Pending`, `Established` is reachable only when the incoming
input carries both `authValid` and `transcriptValid`. Otherwise `Init` moves
to `Pending` (verification still outstanding) and `Pending` moves to
`Failed` (the handshake cannot proceed without both checks). `Established`
and `Failed` are terminal. -/
def advance (s : HandshakeState) (i : HandshakeInput) : HandshakeState :=
  match s.phase with
  | .init =>
      if i.authValid && i.transcriptValid then
        { s with phase := .established, authenticated := true, transcriptVerified := true }
      else
        { s with phase := .pending, authenticated := i.authValid, transcriptVerified := i.transcriptValid }
  | .pending =>
      if i.authValid && i.transcriptValid then
        { s with phase := .established, authenticated := true, transcriptVerified := true }
      else
        { s with phase := .failed, authenticated := i.authValid, transcriptVerified := i.transcriptValid }
  | .established => s
  | .failed => s

/-- Fold a list of inputs through the controller. -/
def advanceN (s : HandshakeState) : List HandshakeInput → HandshakeState
  | [] => s
  | i :: is => advanceN (advance s i) is

/-- If a step from `Init`/`Pending` reaches `Established`, the input carried
    both a valid authentication and a valid transcript. -/
theorem established_requires_verification (s : HandshakeState) (i : HandshakeInput)
    (hs : s.phase = .init ∨ s.phase = .pending)
    (h : (advance s i).phase = .established) :
    i.authValid = true ∧ i.transcriptValid = true := by
  cases s with
  | mk phase authenticated transcriptVerified =>
    cases phase with
    | init =>
        by_cases hC : i.authValid = true ∧ i.transcriptValid = true
        · simp [advance, hC] at h
          exact hC
        · simp [advance, hC] at h
    | pending =>
        by_cases hC : i.authValid = true ∧ i.transcriptValid = true
        · simp [advance, hC] at h
          exact hC
        · simp [advance, hC] at h
    | established =>
        exfalso
        simp at hs
    | failed =>
        exfalso
        simp at hs

/-- Fail-closed single-step version: from `Init`/`Pending`, if either check
    fails, the step cannot reach `Established`. -/
theorem established_requires_auth (s : HandshakeState) (i : HandshakeInput)
    (hs : s.phase = .init ∨ s.phase = .pending)
    (h : i.authValid = false ∨ i.transcriptValid = false) :
    (advance s i).phase ≠ .established := by
  intro hest
  obtain ⟨ha, ht⟩ := established_requires_verification s i hs hest
  rcases h with h | h
  · simp [ha] at h
  · simp [ht] at h

/-- Corollary: authentication is necessary for establishment. -/
theorem not_established_without_auth (s : HandshakeState) (i : HandshakeInput)
    (hs : s.phase = .init ∨ s.phase = .pending)
    (h : i.authValid = false) :
    (advance s i).phase ≠ .established :=
  established_requires_auth s i hs (Or.inl h)

/-- Corollary: transcript verification is necessary for establishment. -/
theorem not_established_without_transcript (s : HandshakeState) (i : HandshakeInput)
    (hs : s.phase = .init ∨ s.phase = .pending)
    (h : i.transcriptValid = false) :
    (advance s i).phase ≠ .established :=
  established_requires_auth s i hs (Or.inr h)

/-- Corollary: the transcript check is implied by establishment. -/
theorem established_requires_transcript (s : HandshakeState) (i : HandshakeInput)
    (hs : s.phase = .init ∨ s.phase = .pending)
    (h : (advance s i).phase = .established) :
    i.transcriptValid = true :=
  (established_requires_verification s i hs h).2

/-- A single step from a non-established state with an invalid transcript
    cannot establish the handshake, whatever the authentication result. -/
theorem advance_preserves_not_established (s : HandshakeState) (i : HandshakeInput)
    (h : s.phase ≠ .established) (ht : i.transcriptValid = false) :
    (advance s i).phase ≠ .established := by
  cases s with
  | mk phase authenticated transcriptVerified =>
    cases phase with
    | init => simp [advance, ht]
    | pending => simp [advance, ht]
    | established => exact h
    | failed => simp [advance]

/-- Any finite sequence of inputs, all lacking a valid transcript, can never
    reach `Established` from a non-established state. -/
theorem fail_closed_gen (s : HandshakeState) (inputs : List HandshakeInput)
    (h : s.phase ≠ .established)
    (hall : ∀ i ∈ inputs, i.transcriptValid = false) :
    (advanceN s inputs).phase ≠ .established := by
  induction inputs generalizing s with
  | nil => simpa [advanceN] using h
  | cons i rest ih =>
      simp only [advanceN]
      apply ih
      · exact advance_preserves_not_established s i h (hall i (List.mem_cons_self ..))
      · intro j hj
        exact hall j (List.mem_cons_of_mem _ hj)

/-- Fail-closed reachability: from `Init` or `Pending`, no path consisting
    entirely of inputs without a valid transcript reaches `Established`. -/
theorem fail_closed (s : HandshakeState) (inputs : List HandshakeInput)
    (hs : s.phase = .init ∨ s.phase = .pending)
    (hall : ∀ i ∈ inputs, i.transcriptValid = false) :
    (advanceN s inputs).phase ≠ .established := by
  apply fail_closed_gen s inputs
  · intro hest
    cases hs with
    | inl h => simp [h] at hest
    | inr h => simp [h] at hest
  · exact hall

/-- A well-formed input from the initial state establishes the handshake. -/
theorem initial_valid_establishes :
    (advance initialHandshakeState { authValid := true, transcriptValid := true }).phase =
      .established := by
  simp [advance, initialHandshakeState]

/-- From `Init` or `Pending`, an input carrying both checks establishes the
    handshake (the positive counterpart of the fail-closed theorems). -/
theorem valid_input_establishes (s : HandshakeState)
    (hs : s.phase = .init ∨ s.phase = .pending)
    (i : HandshakeInput)
    (h : i.authValid = true ∧ i.transcriptValid = true) :
    (advance s i).phase = .established := by
  obtain ⟨ha, ht⟩ := h
  cases s with
  | mk phase authenticated transcriptVerified =>
    cases phase with
    | init => simp [advance, ha, ht]
    | pending => simp [advance, ha, ht]
    | established => simp [advance]
    | failed => exfalso; simp at hs

/-!
## 2. Responder amplification model
-/

/-- Responder state in the abstract cookie exchange.

`bytesReceived` counts bytes the client has sent to the responder,
`bytesSent` counts bytes the responder has sent back, and `cookieValid`
records whether the client's cookie has been validated. -/
structure ResponderState where
  bytesReceived : Nat
  bytesSent : Nat
  cookieValid : Bool
  deriving Repr, DecidableEq

/-- Initial responder state: nothing received or sent, cookie unvalidated. -/
def initialResponderState (bytesReceived : Nat) : ResponderState :=
  { bytesReceived := bytesReceived, bytesSent := 0, cookieValid := false }

/-- 3x pre-verification budget: before the client's cookie is validated, the
    responder may send at most three bytes for every byte it received. -/
def preVerificationBudget (bytesReceived : Nat) : Nat := 3 * bytesReceived

/-- A responder send transition.

`preVerification` models a send before the client's cookie is validated; it
is only available when the cookie is unvalidated and the cumulative send
stays within the 3x budget. `postValidation` models a send after cookie
validation, which is not subject to that budget. -/
inductive ResponderStep (s : ResponderState) : ResponderState → Prop where
  | preVerification (response : Nat)
      (hcookie : s.cookieValid = false)
      (hbudget : s.bytesSent + response ≤ preVerificationBudget s.bytesReceived) :
      ResponderStep s { s with bytesSent := s.bytesSent + response }
  | postValidation (response : Nat)
      (hcookie : s.cookieValid = true) :
      ResponderStep s { s with bytesSent := s.bytesSent + response }

/-- **Pre-verification amplification bound.** Every pre-cookie send keeps
    total responder traffic within three times the bytes received. This is
    the fail-closed budget before cookie validation. -/
theorem pre_verification_amplification_bound {s s' : ResponderState}
    (h : ResponderStep s s') (hcookie : s.cookieValid = false) :
    s'.bytesSent ≤ 3 * s'.bytesReceived := by
  cases h with
  | preVerification response hcookie' hbudget =>
      simpa [preVerificationBudget] using hbudget
  | postValidation response hcookie' =>
      exfalso
      rw [hcookie] at hcookie'
      contradiction

/-- The initial responder state is unvalidated and within the 3x budget. -/
theorem initialResponderState_pre_verification (n : Nat) :
    (initialResponderState n).cookieValid = false ∧
    (initialResponderState n).bytesSent ≤ 3 * (initialResponderState n).bytesReceived := by
  simp [initialResponderState]

/-- A pre-cookie send within budget is a valid pre-verification step. -/
theorem initial_preVerification_step (n response : Nat)
    (h : response ≤ 3 * n) :
    ResponderStep (initialResponderState n)
      { (initialResponderState n) with bytesSent := (initialResponderState n).bytesSent + response } := by
  refine ResponderStep.preVerification response ?_ ?_
  · simp [initialResponderState]
  · simpa [initialResponderState, preVerificationBudget] using h

/-- Cookie validation records the validated cookie. -/
def validateCookie (s : ResponderState) (cookieOk : Bool) : ResponderState :=
  if cookieOk then { s with cookieValid := true } else s

theorem validateCookie_true (s : ResponderState) :
    (validateCookie s true).cookieValid = true := by
  simp [validateCookie]

/-- **After validation the bound need not hold.** A validated cookie permits
    a response larger than 3x the bytes received, so the pre-verification
    bound is not a post-validation invariant. -/
theorem post_validation_amplification_exceeds_bound (s : ResponderState) (response : Nat)
    (hcookie : s.cookieValid = true)
    (hbig : 3 * s.bytesReceived < response) :
    ∃ s', ResponderStep s s' ∧ s'.bytesSent > 3 * s'.bytesReceived := by
  refine ⟨{ s with bytesSent := s.bytesSent + response }, ResponderStep.postValidation response hcookie, ?_⟩
  have hgt : s.bytesSent + response > 3 * s.bytesReceived := by omega
  simpa using hgt

end Smip