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

/-!
## 3. Finite trace-level pre-validation bound

The single-step theorem composes over a finite trace, but the composition is
not stated. This section models a finite pre-validation trace as a list of
response sizes plus a proof that every send respects the per-step budget at
the state it is sent from, folds the trace with `runPreVerification`, and
proves the cumulative bound by induction on the trace.
-/

/-- A finite pre-validation trace: the sequence of response sizes sent by the
    responder before the client's cookie is validated. -/
abbrev PreVerificationTrace := List Nat

/-- `PreVerificationTraceValid s responses` means that sending `responses` from
    `s` as a sequence of `ResponderStep.preVerification` steps is legal: the
    cookie stays unvalidated and every send keeps the cumulative send within
    the 3x budget at the current state. -/
def PreVerificationTraceValid (s : ResponderState) : List Nat → Prop
  | [] => True
  | response :: responses =>
      s.cookieValid = false ∧
      s.bytesSent + response ≤ preVerificationBudget s.bytesReceived ∧
      PreVerificationTraceValid { s with bytesSent := s.bytesSent + response } responses

/-- Fold a pre-validation trace, threading the responder state. -/
def runPreVerification (s : ResponderState) : List Nat → ResponderState
  | [] => s
  | response :: responses =>
      runPreVerification { s with bytesSent := s.bytesSent + response } responses

/-- The bytes sent by a pre-validation trace are the initial bytes plus the
    sum of its response sizes. -/
theorem runPreVerification_bytesSent (s : ResponderState) (responses : List Nat) :
    (runPreVerification s responses).bytesSent = s.bytesSent + responses.sum := by
  induction responses generalizing s with
  | nil => simp [runPreVerification]
  | cons response responses ih =>
      simp only [runPreVerification, List.sum_cons]
      have hstep := ih (s := { s with bytesSent := s.bytesSent + response })
      rw [hstep]
      simp [Nat.add_assoc]

/-- A pre-validation trace never changes `cookieValid`. -/
theorem runPreVerification_cookieValid (s : ResponderState) (responses : List Nat) :
    (runPreVerification s responses).cookieValid = s.cookieValid := by
  induction responses generalizing s with
  | nil => simp [runPreVerification]
  | cons response responses ih => simp [runPreVerification, ih]

/-- Trace-level bound from an arbitrary unvalidated, within-budget state. -/
theorem pre_verification_trace_bound_aux (s : ResponderState)
    (hcookie : s.cookieValid = false)
    (hinit : s.bytesSent ≤ preVerificationBudget s.bytesReceived)
    (responses : List Nat) :
    PreVerificationTraceValid s responses →
    (runPreVerification s responses).bytesSent ≤
      3 * (runPreVerification s responses).bytesReceived := by
  induction responses generalizing s hcookie hinit with
  | nil =>
      intro h
      simpa [runPreVerification, preVerificationBudget] using hinit
  | cons response responses ih =>
      intro h
      simp only [PreVerificationTraceValid] at h
      rcases h with ⟨hcookie', hbudget, hrest⟩
      simp only [runPreVerification]
      exact ih { s with bytesSent := s.bytesSent + response } hcookie'
        (by simpa [preVerificationBudget] using hbudget) hrest

/-- **Trace-level pre-verification amplification bound.** Starting from an
    unvalidated responder state that is already within the 3x budget, every
    finite sequence of pre-cookie sends that respects the existing per-step
    budget keeps cumulative `bytesSent` within `3 * bytesReceived`. -/
theorem pre_verification_amplification_trace_bound (s : ResponderState)
    (hcookie : s.cookieValid = false)
    (hinit : s.bytesSent ≤ preVerificationBudget s.bytesReceived)
    (responses : List Nat)
    (h : PreVerificationTraceValid s responses) :
    (runPreVerification s responses).bytesSent ≤
      3 * (runPreVerification s responses).bytesReceived :=
  pre_verification_trace_bound_aux s hcookie hinit responses h

/-- Same bound starting from the canonical initial responder state, which is
    unvalidated and within budget for every received size. -/
theorem pre_verification_amplification_trace_bound_initial (n : Nat) (responses : List Nat)
    (h : PreVerificationTraceValid (initialResponderState n) responses) :
    (runPreVerification (initialResponderState n) responses).bytesSent ≤
      3 * (runPreVerification (initialResponderState n) responses).bytesReceived :=
  pre_verification_amplification_trace_bound (initialResponderState n)
    (by simp [initialResponderState])
    (by simp [initialResponderState, preVerificationBudget])
    responses h

/-- Alias with the camelCase naming used elsewhere in this file. -/
theorem preVerification_amplification_trace_bound (s : ResponderState)
    (hcookie : s.cookieValid = false)
    (hinit : s.bytesSent ≤ preVerificationBudget s.bytesReceived)
    (responses : List Nat)
    (h : PreVerificationTraceValid s responses) :
    (runPreVerification s responses).bytesSent ≤
      3 * (runPreVerification s responses).bytesReceived :=
  pre_verification_amplification_trace_bound s hcookie hinit responses h

/-!
## 4. Explicit cookie-validation transition and the post-validation exception

The previous section models only pre-verification sends. This section adds
cookie validation as an explicit trace event (`validate`) and post-validation
sends (`respond`), and shows that the 3x bound holds up to the first such event
but need not hold afterward.
-/

/-- One event in an abstract responder trace.

`preVerify r` is a send before cookie validation and must respect the 3x
budget. `validate b` records an explicit cookie check; it does not move bytes.
`respond r` is a send after cookie validation and is not subject to the
pre-verification budget. -/
inductive ResponderEvent where
  | preVerify (response : Nat)
  | validate (cookieOk : Bool)
  | respond (response : Nat)
  deriving Repr, DecidableEq

/-- `ResponderTraceValid s events s'` means replaying `events` from `s` is a
    legal responder trace ending at `s'`: every `preVerify` is a
    budget-respecting pre-cookie send, `validate` records the cookie check,
    and every `respond` occurs only when the cookie is valid. -/
inductive ResponderTraceValid : ResponderState → List ResponderEvent → ResponderState → Prop where
  | nil (s : ResponderState) :
      ResponderTraceValid s [] s
  | preVerify (s : ResponderState) (response : Nat) (events : List ResponderEvent) (s' : ResponderState)
      (hcookie : s.cookieValid = false)
      (hbudget : s.bytesSent + response ≤ preVerificationBudget s.bytesReceived)
      (hrun : ResponderTraceValid { s with bytesSent := s.bytesSent + response } events s') :
      ResponderTraceValid s (.preVerify response :: events) s'
  | validate (s : ResponderState) (cookieOk : Bool) (events : List ResponderEvent) (s' : ResponderState)
      (hrun : ResponderTraceValid (validateCookie s cookieOk) events s') :
      ResponderTraceValid s (.validate cookieOk :: events) s'
  | respond (s : ResponderState) (response : Nat) (events : List ResponderEvent) (s' : ResponderState)
      (hcookie : s.cookieValid = true)
      (hrun : ResponderTraceValid { s with bytesSent := s.bytesSent + response } events s') :
      ResponderTraceValid s (.respond response :: events) s'

/-- Fold a responder trace, threading the responder state. -/
def runResponderTrace (s : ResponderState) : List ResponderEvent → ResponderState
  | [] => s
  | ResponderEvent.preVerify response :: events =>
      runResponderTrace { s with bytesSent := s.bytesSent + response } events
  | ResponderEvent.validate cookieOk :: events =>
      runResponderTrace (validateCookie s cookieOk) events
  | ResponderEvent.respond response :: events =>
      runResponderTrace { s with bytesSent := s.bytesSent + response } events

/-- A valid trace runs to its declared final state. -/
theorem responderTraceValid_run_eq (s : ResponderState) {events : List ResponderEvent} {s' : ResponderState}
    (h : ResponderTraceValid s events s') :
    runResponderTrace s events = s' := by
  induction h with
  | nil s => rfl
  | preVerify s response events s' hcookie hbudget hrun ih =>
      simp [runResponderTrace, ih]
  | validate s cookieOk events s' hrun ih =>
      simpa [runResponderTrace, validateCookie] using ih
  | respond s response events s' hcookie hrun ih =>
      simp [runResponderTrace, ih]

/-- Validation itself moves no bytes. -/
theorem validateCookie_bytes (s : ResponderState) (cookieOk : Bool) :
    (validateCookie s cookieOk).bytesReceived = s.bytesReceived ∧
    (validateCookie s cookieOk).bytesSent = s.bytesSent := by
  cases cookieOk <;> simp [validateCookie]

/-- Run a trace but stop before the first event that is not a pre-verification
    send, i.e. before the first cookie validation or post-validation send. -/
def runPreValidationOnly (s : ResponderState) : List ResponderEvent → ResponderState
  | [] => s
  | ResponderEvent.preVerify response :: events =>
      runPreValidationOnly { s with bytesSent := s.bytesSent + response } events
  | _ :: _ => s

/-- Auxiliary induction for the up-to-validation bound: the 3x bound holds for
    the state reached by processing only pre-verification sends, assuming the
    current state is unvalidated and within budget. -/
theorem responderTraceBound_aux (s : ResponderState) {events : List ResponderEvent} {s' : ResponderState}
    (h : ResponderTraceValid s events s') :
    s.cookieValid = false → s.bytesSent ≤ preVerificationBudget s.bytesReceived →
    (runPreValidationOnly s events).bytesSent ≤
      3 * (runPreValidationOnly s events).bytesReceived := by
  induction h with
  | nil s =>
      intro hcookie hinit
      simpa [runPreValidationOnly, preVerificationBudget] using hinit
  | preVerify s response events s' hcookie0 hbudget hrun ih =>
      intro hcookie0 hinit0
      exact ih (by simpa using hcookie0) (by simpa [preVerificationBudget] using hbudget)
  | validate s cookieOk events s' hrun ih =>
      intro hcookie0 hinit0
      simpa [runPreValidationOnly, preVerificationBudget] using hinit0
  | respond s response events s' hcookie0 hrun ih =>
      intro hcookie0 hinit0
      simpa [runPreValidationOnly, preVerificationBudget] using hinit0

/-- **Bound up to validation.** For a valid trace, the state reached by
    processing only pre-verification sends — i.e. the state immediately before
    the first cookie validation or post-validation send — satisfies the 3x
    bound, provided the initial state is unvalidated and within budget. -/
theorem responderTrace_bound_until_validation (s : ResponderState)
    (hcookie : s.cookieValid = false)
    (hinit : s.bytesSent ≤ preVerificationBudget s.bytesReceived)
    {events : List ResponderEvent} {s' : ResponderState}
    (h : ResponderTraceValid s events s') :
    (runPreValidationOnly s events).bytesSent ≤
      3 * (runPreValidationOnly s events).bytesReceived :=
  responderTraceBound_aux s h hcookie hinit

/-- **Post-validation exception at the trace level.** After validating the
    cookie, a response larger than 3x the bytes received is still a legal
    responder step, and the resulting trace ends outside the pre-verification
    bound. -/
theorem responderTrace_post_validation_can_exceed_bound (n response : Nat)
    (hbig : 3 * n < response) :
    (runResponderTrace (initialResponderState n)
      [ResponderEvent.validate true, ResponderEvent.respond response]).bytesSent >
      3 * (runResponderTrace (initialResponderState n)
        [ResponderEvent.validate true, ResponderEvent.respond response]).bytesReceived := by
  have hrun : runResponderTrace (initialResponderState n)
      [ResponderEvent.validate true, ResponderEvent.respond response]
      = { (initialResponderState n) with cookieValid := true, bytesSent := response } := by
    simp [runResponderTrace, initialResponderState, validateCookie]
  rw [hrun]
  simp [initialResponderState]
  omega

/-- The post-validation counterexample is itself a valid trace: the cookie is
    validated first, so the later `respond` is permitted and budget-free. -/
theorem responderTrace_post_validation_valid' (n response : Nat) :
    ResponderTraceValid (initialResponderState n)
      [ResponderEvent.validate true, ResponderEvent.respond response]
      ({ (initialResponderState n) with cookieValid := true, bytesSent := response } : ResponderState) := by
  refine ResponderTraceValid.validate (initialResponderState n) true [ResponderEvent.respond response]
    { (initialResponderState n) with cookieValid := true, bytesSent := response } ?_
  · refine ResponderTraceValid.respond (validateCookie (initialResponderState n) true) response []
      { (initialResponderState n) with cookieValid := true, bytesSent := response } ?_ ?_
    · simp [validateCookie]
    · simpa [validateCookie, initialResponderState] using
        (ResponderTraceValid.nil ({ validateCookie (initialResponderState n) true with bytesSent := response } : ResponderState))

theorem responderTrace_post_validation_valid (n response : Nat) :
    ResponderTraceValid (initialResponderState n)
      [ResponderEvent.validate true, ResponderEvent.respond response]
      (runResponderTrace (initialResponderState n)
        [ResponderEvent.validate true, ResponderEvent.respond response]) := by
  rw [responderTraceValid_run_eq (s := initialResponderState n)
    (events := [ResponderEvent.validate true, ResponderEvent.respond response])
    (s' := { (initialResponderState n) with cookieValid := true, bytesSent := response })
    (responderTrace_post_validation_valid' n response)]
  exact responderTrace_post_validation_valid' n response

end Smip