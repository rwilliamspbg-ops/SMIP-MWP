# SMIP-MWP Lean Security Model Scope

This document tracks what the abstract Lean models prove and what they do not.
The models are specification/protocol models, not proofs about a concrete
cryptographic implementation or the Go control plane's concurrency.

## Covered by the current Lean models

- `Smip.WireSpec`: header layout, fixed marshal length, strict 96-byte parsing,
  and the full marshal/parse round-trip under per-field width bounds. `Byte` is
  `Fin 256`, so the type itself enforces canonical `uint8` values.
- `Smip.WireSecuritySpec`: exact-frame framing soundness, truncated/mismatched
  frame rejection, reserved-flag fail-closed validation, and parse injectivity
  for fixed-length canonical buffers. The injectivity theorems carry no
  `∀ x ∈ b, x < 256` hypotheses; the `Byte = Fin 256` type supplies that
  invariant directly (`parse_injective_of_fixed_length`,
  `parse_injective_on_header_len`).
- `Smip.ReplaySpec`: abstract sliding-window duplicate/floor rejection without
  state mutation, sender nonce freshness, and batch nonce uniqueness.
- `Smip.NonceEpochSpec`: send-side nonce-epoch freshness (returned nonce not
  in the used ledger), counter increment by one, batch injectivity, and cleanup
  clearing the ledger while preserving the counter (so old nonces cannot be
  reissued). Cross-epoch uniqueness after a real rekey remains an operational
  key-rotation/new-session assumption.
- `Smip.ReplayBitmapSpec`: models the Go two-word bitmap as a 128-bit `Nat`
  and proves per-step correspondence with `Smip.ReplaySpec` for high, in-window,
  below-floor, duplicate, zero-value, and init cases. `goSteps_recvSteps_corresp`
  proves the boolean sequence and final `CorrespFull` for arbitrary finite
  packet sequences; `goRecv_unsigned_corresp` and
  `goRecv_authenticated_corresp` cover the two `goRecv` authentication branches
  per step (a mixed-sequence fold is not claimed).
- `Smip.HandshakeSecuritySpec`: fail-closed establishment requiring both
  authentication and transcript verification, the per-step 3x pre-verification
  bound, and a trace-level cumulative bound
  (`pre_verification_amplification_trace_bound`,
  `responderTrace_bound_until_validation`). The post-validation exception is
  explicit: after cookie validation, a larger response is legal
  (`responderTrace_post_validation_can_exceed_bound`,
  `responderTrace_post_validation_valid`).
- `Smip.RoutingSecuritySpec`: route-action totality/determinism/snapshot
  congruence and path-switch/sequence preservation.

## Not proved / out of scope

- Concrete ML-KEM, X25519, HKDF, or AEAD security; those are represented by
  abstract states/`Bool` verification results.
- Go control-plane concurrency, linearizability, or scheduler behavior.
- Global nonce uniqueness across rekeys: `NonceEpochSpec` proves within-epoch
  freshness/injectivity and that cleanup preserves the counter/cannot reissue
  old nonces, but cross-epoch uniqueness after a real rekey is an operational
  key-rotation/new-session assumption. The batch theorem proves pairwise
  uniqueness within one batch. `IncrementSeqCounter` is a send-side allocator,
  not a receive replay check.
- A direct formalization of the Go source (as opposed to the modeled 128-bit
  `Nat` bitmap) and the unauthenticated `goRecv` path; the model covers the
  authenticated `goStep` path, finite sequences, and zero-value/init behavior.
  Go tests include a reference-model differential test.
- Default `NewHybridSession` remains unprotected. Replay protection is
  opt-in; production receive paths must use `NewHybridSessionWithReplay` /
  `WithReplayWindow`.
- The bitmap model is a 128-bit `Nat` abstraction of Go's two `uint64`
  words; the concrete size-4 Go test is not separately instantiated, and the
  the `goRecv` per-branch theorems cover authenticated and unauthenticated steps, but a mixed authenticated/unauthenticated fold is not claimed.

## Go runtime follow-up (implemented, not Lean-proved)

- `internal/crypto/replay.go` provides a bitmap sliding window with
  duplicate/old-sequence rejection without mutation, pruning on jumps,
  zero-value/default handling, and reset.
- `internal/crypto/hybrid.go` adds an opt-in replay path:
  `NewHybridSessionWithReplay`/`WithReplayWindow`, with
  `DecryptInPlace` authenticating a scratch copy and checking the window after
  AEAD success, leaving the caller buffer/window unchanged on rejection.
  The default path keeps the previous zero-copy behavior.
- `internal/crypto/handshake.go` hardens `IncrementSeqCounter` to enforce the
  max sequence and check duplicates before mutating the counter/ledger,
  returning 0 on error.
- `internal/crypto/nonce_epoch_test.go` covers Cleanup preserving the counter
  and not reissuing nonces, duplicate/max-exhausted rejection without
  mutation, and the full ledger after cleanup.
- `internal/crypto/replay_fuzz_test.go` fuzzes the bitmap against the map-based
  reference after every step, comparing decisions, maxSeq, floor, and the full
  retained set.
- Tests cover window bounds, duplicates, below-floor rejection, pruning,
  bitmap shift boundaries, the reference-model differential test, default
  behavior preservation, and an AF_XDP-style receive path.
- `internal/routing/router_enhanced.go` guards `lpmEntries` with an RWMutex;
  `TestEnhancedTableConcurrentLPM` stresses concurrent additions/lookups and
  verifies the first longest-match route after the writes.
- `internal/crypto/replay_concurrency_test.go` stresses 256 unique decryptions
  in concurrent batches and a 256-way replay barrier, checking rejected
  packets leave the window snapshot/buffers unchanged while a fresh sequence
  still advances the window.
- `internal/crypto/hybrid.go` uses a `sync.Pool` of per-call nonce buffers
  (`withNonce`); `TestHybridSessionConcurrentEncryptDecrypt` covers concurrent
  encrypt/decrypt and concurrent replay rejection, and the Linux CI `-race`
  job runs the package.
- Residual gaps: global nonce uniqueness across rekeys, a direct formal
  proof from the Go source (the Lean model covers the authenticated bitmap
  algorithm), and the default unprotected `NewHybridSession` path. Encrypt/decrypt
  nonces are pooled per call and concurrency-tested; data-race freedom is
  covered by the Linux CI `-race` job (not runnable on this Windows host).

## Verification gates

- `lake build Smip` must pass with no `sorry`, `admit`, or `axiom`.
- `#print axioms` on security theorems should show only standard axioms
  (`propext`, `Classical.choice`, `Quot.sound`), not `sorryAx` or custom axioms.
- Targeted Go conformance packages must pass:
  `go test ./internal/routing ./internal/wire ./internal/crypto ./internal/datapath/afxdp -count=1`.
