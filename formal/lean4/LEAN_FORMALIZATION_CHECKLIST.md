# Lean Formalization Checklist

This checklist tracks the Phase 3 and Phase 4 formalization work for SMIP-MWP.
It is scoped to the current Lean model in [Lean/Smip/Phase3.lean](Lean/Smip/Phase3.lean) and the Go modules it is intended to mirror.

## Current Status

- [x] Lean project scaffold exists and builds as a standalone Lake project.
- [x] Current Lean file parses cleanly with no reported syntax errors.
- [x] Current model inventory completed for routing, crypto, wire, AF_XDP, and CLI Go surfaces.
- [x] Remove the remaining proof hole in the Fin-based fmap lemma and keep the Lean source free of `sorry`, `admit`, and `axiom`.
- [x] Add a Lean routing-policy spec for exact lookup and default policy seeding.
- [x] Add a Lean wire-header spec for layout, marshal length, offset bounds, and the full marshal/parse round-trip inverse (`Smip.WireSpec.parse_marshal_roundtrip`).
- [x] Add a Lean route-table spec for RouteEntry, exact lookup, and fallback lookup shape.
- [x] Add a Lean crypto constants spec for HKDF cache and handshake lengths.
- [x] Add a Lean AF_XDP lifecycle spec for shard bounds and start/stop behavior.
- [x] Replace the routing skeleton with a model that matches the Go routing table and policy lookup behavior.
- [x] Add explicit formal specs for the wire header layout and marshal/parse invariants.
- [x] Add formal specs for crypto handshake constants, HKDF cache bounds, and session-secret length checks.
- [x] Add formal specs for crypto handshake cleanup/state lifecycle behavior.
- [x] Add formal specs for crypto cache key derivation and lookup determinism.
- [x] Add formal specs for AF_XDP session sharding and run/stop behavior.
- [x] Add formal specs for AF_XDP queue assignment.
- [x] Add formal specs for AF_XDP buffer ownership and reuse invariants.
- [x] Add CI enforcement so Lean builds fail on any `sorry`, `admit`, or `axiom`.
- [x] Lean source under `formal/lean4/Lean` currently contains no `sorry`, `admit`, or `axiom`.
- [x] Add conformance tests that compare Go behavior against Lean-specified cases.
	- Parity status: `lookupOrPredict_parity` is proven by setting
	  `combHash := sha256_model_be32`, so the Lean predictive index follows
	  the modeled SHA-256 extraction. The remaining fidelity gap is that
	  the model uses a SHA-256 abstraction, not a verified SHA-256
	  implementation; full fidelity needs a verified SHA-256 port or
	  conformance vectors against Go's SHA-256. Sample vectors are in
	  `formal/lean4/SmipSha256Vectors_sample.csv`.

## Module Coverage

### Routing

- [x] Add [Lean/Smip/RoutingSpec.lean](Lean/Smip/RoutingSpec.lean) for default policy and exact-match lookup.
- [x] Add `lookupPolicyOrDefault` and priority lemmas to model Router default-fallback semantics.
- [x] Add [Lean/Smip/RouterModel.lean](Lean/Smip/RouterModel.lean) for route entries and lookup/update behavior.
- [x] Formalize [internal/routing/router.go](../../internal/routing/router.go) RouteEntry fields.
- [x] Formalize [internal/routing/router.go](../../internal/routing/router.go) exact lookup behavior.
- [x] Formalize [internal/routing/router.go](../../internal/routing/router.go) predictive fallback selection.
	- Routing parity status: `predictiveIndex_eq_sha256`, `lookupOrPredict_sha256_parity`, and `lookupOrPredict_parity` are in place.
- [x] Formalize [internal/routing/router.go](../../internal/routing/router.go) policy priority/update invariants.
	- Routing policy status: `lookupPolicyOrDefault_hit` and `lookupOrPredict_policy_correct` are in place.
- [x] Formalize [internal/routing/router_enhanced.go](../../internal/routing/router_enhanced.go) additive wrapper behavior.
- [x] Add [Lean/Smip/RoutingSecuritySpec.lean](Lean/Smip/RoutingSecuritySpec.lean) for route-action totality/determinism and snapshot congruence (`lookupRoute_total`, `lookupRoute_congr_table`, `resolve_congr`).
- [x] Add flow invariants for path switching and sequence monotonicity (`switchPath_preserves_seq`, `advanceSeq_switchPath_commute`, `flowSequence_seq_eq`).
- [x] Harden `router_enhanced.go` with an RWMutex around `lpmEntries` and add concurrent add/lookup coverage (`TestEnhancedTableConcurrentLPM`); the race detector is unavailable on the host.
- [x] Add concurrent opt-in replay-window coverage (`TestHybridSessionReplayConcurrentUniqueAndReplay`) for unique/replay phases and no-mutation snapshots.

### Wire Format

- [x] Add [Lean/Smip/WireSpec.lean](Lean/Smip/WireSpec.lean) for header size, offsets, marshal length, strict-length parsing, and the full marshal/parse round-trip inverse (`Smip.WireSpec.parse_marshal_roundtrip`).
- [x] Formalize [internal/wire/header.go](../../internal/wire/header.go) header size and field offsets.
- [x] Formalize [internal/wire/header.go](../../internal/wire/header.go) Marshal/Parse field extraction, strict-length rejection, and the full marshal/parse round-trip inverse (`Smip.WireSpec.parse_marshal_roundtrip`).
- [x] Formalize [internal/wire/header.go](../../internal/wire/header.go) marshal length and fixed-size bounds.
- [x] Formalize [internal/wire/header.go](../../internal/wire/header.go) zero-copy view/setter invariants.
- [x] Add [Lean/Smip/WireSecuritySpec.lean](Lean/Smip/WireSecuritySpec.lean) for canonical 96-byte parse injectivity (`parse_injective_on_header_len`), exact-frame framing soundness (`parseFrame_length_sound`), and reserved-flag fail-closed validation (`parseValid_rejects_reserved_flags`).
	- Model note: `Smip.WireSpec.Byte` is `Fin 256`, so the type itself enforces
  canonical uint8 values; `parse_injective_on_header_len` and
  `parse_injective_of_fixed_length` carry no `∀ x ∈ b, x < 256` hypotheses.

### Crypto

- [x] Add [Lean/Smip/CryptoSpec.lean](Lean/Smip/CryptoSpec.lean) for HKDF cache and handshake constants.
- [x] Formalize [internal/crypto/hybrid.go](../../internal/crypto/hybrid.go) HKDF cache bounds.
- [x] Formalize [internal/crypto/hybrid.go](../../internal/crypto/hybrid.go) cache key derivation and lookup determinism.
- [x] Formalize [kex.go](../../kex.go) session-secret derivation and length checks.
- [x] Formalize [internal/crypto/handshake.go](../../internal/crypto/handshake.go) cleanup/state lifecycle behavior.
- [x] Add [Lean/Smip/ReplaySpec.lean](Lean/Smip/ReplaySpec.lean) for sliding-window duplicate/floor rejection without mutation (`replay_window_rejects_duplicate`, `replay_window_rejects_out_of_window`) and sender nonce freshness (`send_nonce_never_reused`, `sendBatch_nodup`).
- [x] Add [Lean/Smip/ReplayBitmapSpec.lean](Lean/Smip/ReplayBitmapSpec.lean) modeling the Go two-word bitmap and proving per-step correspondence with `Smip.ReplaySpec` (high, in-window, below-floor, duplicate, zero-value/init), plus `goSteps_recvSteps_corresp` for boolean equality and final `CorrespFull` over arbitrary finite sequences, and `goRecv_unsigned_corresp`/`goRecv_authenticated_corresp` for the two `goRecv` auth branches.
- [x] Add [Lean/Smip/NonceEpochSpec.lean](Lean/Smip/NonceEpochSpec.lean) for send-side nonce freshness, counter monotonicity, batch injectivity, and cleanup preserving the counter; add Go regression tests for Cleanup/duplicate/max-exhausted no-mutation (`TestCleanupPreservesCounterAndDoesNotReissueNonces`, `TestIncrementSeqCounterDuplicateNoMutation`, `TestIncrementSeqCounterMaxExhaustedNoMutation`).
- [x] Add [Lean/Smip/HandshakeSecuritySpec.lean](Lean/Smip/HandshakeSecuritySpec.lean) for fail-closed establishment (`established_requires_auth`, `fail_closed`), the per-step 3x pre-verification bound (`pre_verification_amplification_bound`), and the trace-level cumulative bound (`pre_verification_amplification_trace_bound`, `responderTrace_bound_until_validation`) with the explicit post-validation exception (`responderTrace_post_validation_can_exceed_bound`, `responderTrace_post_validation_valid`).

### AF_XDP

- [x] Add [Lean/Smip/AFXDPSpec.lean](Lean/Smip/AFXDPSpec.lean) for session sharding and forwarder lifecycle.
- [x] Formalize [internal/datapath/afxdp/forwarder.go](../../internal/datapath/afxdp/forwarder.go) run/stop lifecycle.
- [x] Formalize [internal/datapath/afxdp/forwarder.go](../../internal/datapath/afxdp/forwarder.go) session shard soundness.
- [x] Formalize [internal/datapath/afxdp/forwarder.go](../../internal/datapath/afxdp/forwarder.go) queue and worker assignment.
- [x] Formalize [internal/datapath/afxdp/metrics.go](../../internal/datapath/afxdp/metrics.go) metrics label stability.
- [x] Formalize [internal/datapath/afxdp/worker_pool.go](../../internal/datapath/afxdp/worker_pool.go) buffer ownership and reuse invariants.

### Verification Gates

- [x] Add Lean CI that runs `lake build` for [formal/lean4](.).
- [x] Add a repository check that rejects new `sorry`, `admit`, and `axiom` usage.
- [x] Add Go-to-Lean conformance tests for the formalized surfaces.
- [x] Add a release gate that requires the Lean checklist to be fully checked before merge.

## Completion Notes

- The Lean model now covers routing policy/default lookup, route-table parity, wire-header packing, crypto constants, cache determinism, handshake lifecycle/lengths, and AF_XDP lifecycle/shard/queue/buffer-reuse basics.
- Abstract security models now cover canonical wire injectivity/frame framing/reserved flags, replay-window rejection and sender nonce freshness, handshake fail-closed establishment and pre-verification amplification, and routing action determinism/flow sequence preservation.
- The sprint closed the remaining Lean and gate items: routing wrapper behavior, wire zero-copy invariants, Go-to-Lean conformance tests, and the release gate.
- Validation performance: `lake build` completed successfully; targeted Go conformance packages passed in about 6.1s total, with `internal/datapath/afxdp` taking the longest at about 0.317s package time.

## One-Sprint Execution Plan

Goal: document the sprint that closed the last four checklist items by treating routing wrapper behavior, wire zero-copy safety, conformance tests, and the release gate as a single finish sequence.

| Sprint Day | Focus | Output |
| --- | --- | --- |
| Day 1 | Routing wrapper behavior | Lean model + theorem(s) for `router_enhanced.go` parity |
| Day 2 | Wire zero-copy safety | Minimal view/setter model + safety lemmas |
| Day 3 | Conformance tests | Go tests driven by Lean vectors and parity cases |
| Day 4 | Conformance hardening | Fix drift, re-run Lean build, stabilize vector coverage |
| Day 5 | Release gate | Merge gate wired to checklist + CI + conformance results |

### Sprint Completion Report

- Completed baseline: routing parity, wire round-trips, crypto bounds/lifecycle, AF_XDP lifecycle/sharding/queue/buffer reuse, and Lean no-sorry CI.
- Sprint deliverables completed: `router_enhanced` additive wrapper behavior, wire zero-copy view/setter invariants, Go-to-Lean conformance tests, and the release gate.
- Sprint result: all checklist items are checked, `lake build` still passes, and no new `sorry`, `admit`, or `axiom` were introduced.

## Phase 3 Formalization Plan (Recommended Order)

| Phase | Focus | Key Deliverables | Estimated Effort | Priority |
| --- | --- | --- | --- | --- |
| 1 | Routing Parity (Current hotspot) | Finish `RouterModel.lean` + `RoutingSpec.lean` | 1–2 days | Highest |
| 2 | Wire Protocol | Complete `WireSpec.lean` (headers, marshal/parse) | 2–3 days | High |
| 3 | Crypto | `CryptoSpec.lean` + `CryptoHandshakeSpec.lean` | 3–4 days | High |
| 4 | AF_XDP | `AFXDPSpec.lean` (lifecycle, sharding, safety) | 4–5 days | Medium |
| 5 | Global Properties + Gates | No-sorry CI, conformance tests, high-level theorems | 3–5 days | Medium |

### Detailed Plan + Next Proofs

#### Phase 1: Finish Routing

Current status: `lookupOrPredict_sha256_parity` is now aligned through the modeled SHA256 extractor and `combHash := sha256_model_be32`.

Next proofs to draft:

- Zero-copy routing wrapper behavior in `router_enhanced.go`.
- Update invariants for no duplicates, replacement order, and priority preservation.
- Conformance vectors for Go `router.go` parity.

Recommended next theorem shape:

```lean
theorem lookupOrPredict_correct {table : RouteTable} {key : FlowKey} :
    match lookupOrPredict table key with
    | some entry => entry ∈ table ∧ satisfiesPolicy entry key
    | none => table.isEmpty := by
  sorry
```

#### Phase 2: Wire Format

Focus on header layout, marshal/parse inverses, and the zero-copy view/setter invariants that still need a stronger model.

Next proofs to draft:

- Zero-copy safety properties for views and setters.
- Length bounds and overflow safety for narrowed numeric fields.
- Session ID and sequence number monotonicity / update discipline.

#### Phase 3: Crypto

Focus on HKDF cache bounds, handshake length invariants, and session key lifecycle.

Next proofs to draft:

- HKDF cache cardinality and lookup determinism.
- Hybrid handshake length and session-secret derivation checks.
- No-reuse / cleanup behavior after session close.

#### Phase 4: AF_XDP

Focus on lifecycle, sharding, and queue assignment.

Next proofs to draft:

- Start/stop lifecycle and state transitions.
- Session shard soundness and bounded shard selection.
- Queue/worker ownership, buffer reuse, and metrics label stability.

#### Phase 5: Global Properties + Gates

Focus on proof hygiene and end-to-end validation.

- Keep Lean CI locked to no `sorry`, `admit`, or `axiom`.
- Add Go-to-Lean conformance tests for the now-formalized surfaces.
- Add a release gate that prevents merge until the checklist is fully checked.

### Execution Notes

- Use `lake build` after each Lean change.
- Prefer small, incremental lemmas that mirror the Go control flow.
- Treat the Lean tracker as the source of truth for what is complete versus still planned.
