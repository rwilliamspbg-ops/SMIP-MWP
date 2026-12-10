# SMIP-MWP Lean Security Model Scope

This document tracks what the abstract Lean models prove and what they do not.
The models are specification/protocol models, not proofs about a concrete
cryptographic implementation or the Go control plane's concurrency.

## Covered by the current Lean models

- `Smip.WireSpec`: header layout, fixed marshal length, strict 96-byte parsing,
  and the full marshal/parse round-trip under per-field width bounds.
- `Smip.WireSecuritySpec`: exact-frame framing soundness, truncated/mismatched
  frame rejection, and reserved-flag fail-closed validation. Parse injectivity
  currently carries canonical-byte hypotheses (`∀ x ∈ b, x < 256`) because
  `Smip.WireSpec.Byte` is an abbreviation for `Nat`; this is the known model
  soundness gap being closed.
- `Smip.ReplaySpec`: abstract sliding-window duplicate/floor rejection without
  state mutation, sender nonce freshness, and batch nonce uniqueness.
- `Smip.HandshakeSecuritySpec`: fail-closed establishment requiring both
  authentication and transcript verification, and the per-step 3x
  pre-verification amplification bound (with the post-validation exception).
- `Smip.RoutingSecuritySpec`: route-action totality/determinism/snapshot
  congruence and path-switch/sequence preservation.

## Not proved / out of scope

- Concrete ML-KEM, X25519, HKDF, or AEAD security; those are represented by
  abstract states/`Bool` verification results.
- Go control-plane concurrency, linearizability, or scheduler behavior.
- Global nonce uniqueness across batches/rekeys; the current batch theorem
  proves pairwise uniqueness within one batch.
- Cumulative handshake amplification over a full message trace (the current
  bound is per-step; a trace-level proof is the follow-up).
- Receive-side replay is opt-in in Go: `NewHybridSessionWithReplay` /
  `WithReplayWindow` installs `ReplayWindow`; `DecryptInPlace` authenticates a
  scratch copy, checks the window after AEAD success, and leaves the caller
  buffer/window unchanged on rejection. Default `NewHybridSession` remains
  allocation- and lock-free with the previous behavior. `IncrementSeqCounter`
  is a send-side allocator and now checks duplicates before mutating the
  counter/ledger. Remaining gaps: global nonce uniqueness across rekeys and a
  formal proof that the Go bitmap window matches `Smip.ReplaySpec` (Go tests
  include a reference-model differential test).

## Verification gates

- `lake build Smip` must pass with no `sorry`, `admit`, or `axiom`.
- `#print axioms` on security theorems should show only standard axioms
  (`propext`, `Classical.choice`, `Quot.sound`), not `sorryAx` or custom axioms.
- Targeted Go conformance packages must pass:
  `go test ./internal/routing ./internal/wire ./internal/crypto ./internal/datapath/afxdp -count=1`.