import Smip.RouterModel

/-!
# Abstract routing and flow invariants

This module specifies abstract invariants for the routing-decision and
flow-state layers of SMIP-MWP.  It is a **specification** model: it states
properties that any correct implementation of these layers must satisfy, and
it deliberately abstracts away from the concurrent Go control plane
(`internal/routing/`).  No locks, epochs, memory model, scheduler, or
interleaving behavior is modeled here, and nothing in this file should be
read as a proof about the Go implementation's concurrency.

Routing side (`RouteAction`, `lookupRoute`, `RouteSnapshot`):
* `lookupRoute` is a total, deterministic decision function built on
  `Smip.RouterModel.lookupNextHop`.
* Equal tables, or equal snapshots, yield equal decisions.
* Updating a route for one destination does not change the decision for an
  unrelated destination (the existing `RouterModel.updateRoute_other` fact,
  restated at the `RouteAction` level and at the `resolveRoute` boundary).

Flow side (`FlowState`, `FlowStep`):
* `FlowState` carries a monotonically increasing `seqNum` and a `path`.
* `switchPath` changes only the path; `advanceSeq` increments `seqNum`.
* `switchPath` and `advanceSeq` commute, so switching never resets the
  sequence.
* Any finite sequence of advances/switches leaves `seqNum` nondecreasing, and
  the final sequence number is exactly the initial one plus the number of
  advances.

Only core Lean (no Mathlib) is used; this file is free of proof
   placeholders and axioms.
-/

namespace Smip

/-! ## Routing actions and decisions -/

/-- The outcome of resolving a destination against a routing table. -/
inductive RouteAction where
  /-- Egress via the given next hop. -/
  | egress (nextHop : ByteSeq) : RouteAction
  /-- No route; the packet is dropped. -/
  | drop : RouteAction
  deriving Repr, DecidableEq

/-- Resolve `dst` against `table` by exact lookup. A hit yields an egress
  action, a miss yields `drop`. Predictive fallback, if a policy needs one,
  is the caller's decision and is deliberately not folded in here. -/
def lookupRoute (table : RouteTable) (dst : ByteSeq) : RouteAction :=
  match lookupNextHop table dst with
  | some nextHop => .egress nextHop
  | none => .drop

/-- Totality: every table and destination yields some `RouteAction`. -/
theorem lookupRoute_total (table : RouteTable) (dst : ByteSeq) :
    ∃ a, lookupRoute table dst = a :=
  ⟨lookupRoute table dst, rfl⟩

/-- A hit becomes an egress action carrying the table's next hop. -/
theorem lookupRoute_eq_egress {table : RouteTable} {dst nh : ByteSeq}
    (h : lookupNextHop table dst = some nh) :
    lookupRoute table dst = .egress nh := by
  simp [lookupRoute, h]

/-- A miss becomes a drop. -/
theorem lookupRoute_eq_drop {table : RouteTable} {dst : ByteSeq}
    (h : lookupNextHop table dst = none) :
    lookupRoute table dst = .drop := by
  simp [lookupRoute, h]

/-- Dropping is exactly the absence of an exact route (exhaustiveness of
  `RouteAction` for this decision function). -/
theorem lookupRoute_drop_iff {table : RouteTable} {dst : ByteSeq} :
    lookupRoute table dst = .drop ↔ lookupNextHop table dst = none := by
  cases h : lookupNextHop table dst <;> simp [lookupRoute, h]

/-- Determinism/congruence: equal routing tables give equal decisions. -/
theorem lookupRoute_congr_table {t1 t2 : RouteTable} (h : t1 = t2) (dst : ByteSeq) :
    lookupRoute t1 dst = lookupRoute t2 dst := by
  subst h
  rfl

/-- An immutable captured view of a routing table plus metadata.  Resolution
  must depend only on `routes`, not on the metadata. -/
structure RouteSnapshot where
  routes : RouteTable
  capturedAt : Nat
  deriving Repr, DecidableEq

namespace RouteSnapshot

/-- Resolve a destination against a snapshot. -/
def resolve (s : RouteSnapshot) (dst : ByteSeq) : RouteAction :=
  lookupRoute s.routes dst

/-- Snapshots with the same route table resolve identically, regardless of
  capture metadata. -/
theorem resolve_congr_routes {s1 s2 : RouteSnapshot} (h : s1.routes = s2.routes)
    (dst : ByteSeq) :
    resolve s1 dst = resolve s2 dst := by
  simp [resolve, h]

/-- Equal snapshots resolve identically. -/
theorem resolve_congr {s1 s2 : RouteSnapshot} (h : s1 = s2) (dst : ByteSeq) :
    resolve s1 dst = resolve s2 dst := by
  subst h
  rfl

end RouteSnapshot

/-- Updating a route for an unrelated destination preserves the decision. -/
theorem lookupRoute_updateRoute_other (table : RouteTable) (entry : RouteEntry)
    (dst : ByteSeq) (hne : dst ≠ entry.DestID) :
    lookupRoute (updateRoute table entry) dst = lookupRoute table dst := by
  simp [lookupRoute, lookup_updateRoute_other table entry dst hne]

/-- Updating the matched destination makes the new next hop visible. -/
theorem lookupRoute_updateRoute_hit (table : RouteTable) (entry : RouteEntry) :
    lookupRoute (updateRoute table entry) entry.DestID = .egress entry.NextHopID := by
  simp [lookupRoute, lookup_updateRoute_hit]

/-- The policy-boundary decision function, named to mirror the Go resolver
  and definitionally equal to `lookupRoute`. -/
def resolveRoute (table : RouteTable) (dst : ByteSeq) : RouteAction :=
  lookupRoute table dst

theorem resolveRoute_eq_lookupRoute (table : RouteTable) (dst : ByteSeq) :
    resolveRoute table dst = lookupRoute table dst := rfl

/-- `RouterModel.updateRoute_other`, restated at the `RouteAction` level: an
  update for one destination does not change resolution of another. -/
theorem resolveRoute_updateRoute_other (table : RouteTable) (entry : RouteEntry)
    (dst : ByteSeq) (hne : dst ≠ entry.DestID) :
    resolveRoute (updateRoute table entry) dst = resolveRoute table dst := by
  simp [resolveRoute, lookupRoute, lookup_updateRoute_other table entry dst hne]

/-- The updated entry is resolved immediately at the policy boundary. -/
theorem resolveRoute_updateRoute_hit (table : RouteTable) (entry : RouteEntry) :
    resolveRoute (updateRoute table entry) entry.DestID = .egress entry.NextHopID := by
  simp [resolveRoute, lookupRoute, lookup_updateRoute_hit]

/-! ## Flow state -/

/-- Per-flow forwarding state: a monotonically increasing sequence number and
  the current path (a sequence of next-hop IDs). -/
structure FlowState where
  seqNum : Nat
  path : List ByteSeq
  deriving Repr, DecidableEq

/-- Replace the path; the sequence number is untouched. -/
def switchPath (flow : FlowState) (newPath : List ByteSeq) : FlowState :=
  { flow with path := newPath }

/-- Increment the sequence number; the path is untouched. -/
def advanceSeq (flow : FlowState) : FlowState :=
  { flow with seqNum := flow.seqNum + 1 }

/-- `switchPath` changes only the path: the sequence number is preserved and
  the path is replaced exactly. -/
theorem switchPath_only_path (flow : FlowState) (newPath : List ByteSeq) :
    (switchPath flow newPath).seqNum = flow.seqNum ∧
    (switchPath flow newPath).path = newPath :=
  ⟨rfl, rfl⟩

/-- `advanceSeq` changes only the sequence number: it increments `seqNum` and
  leaves the path untouched. -/
theorem advanceSeq_only_seq (flow : FlowState) :
    (advanceSeq flow).seqNum = flow.seqNum + 1 ∧
    (advanceSeq flow).path = flow.path :=
  ⟨rfl, rfl⟩

/-- Switching preserves the sequence number. -/
theorem switchPath_preserves_seq (flow : FlowState) (newPath : List ByteSeq) :
    (switchPath flow newPath).seqNum = flow.seqNum := rfl

/-- Advancing preserves the path. -/
theorem advanceSeq_preserves_path (flow : FlowState) :
    (advanceSeq flow).path = flow.path := rfl

/-- `advanceSeq` after `switchPath` equals `switchPath` after `advanceSeq`:
  switching does not reset, and the two operations commute. -/
theorem advanceSeq_switchPath_commute (flow : FlowState) (newPath : List ByteSeq) :
    advanceSeq (switchPath flow newPath) = switchPath (advanceSeq flow) newPath := by
  cases flow with
  | mk seqNum path => simp [advanceSeq, switchPath]

/-- The mirror-image commutation, stated explicitly so "switching does not
  reset the sequence" does not depend on argument order. -/
theorem switchPath_advanceSeq_commute (flow : FlowState) (newPath : List ByteSeq) :
    switchPath (advanceSeq flow) newPath = advanceSeq (switchPath flow newPath) := by
  cases flow with
  | mk seqNum path => simp [advanceSeq, switchPath]

/-- After switching, the sequence number is exactly what it was before the
  switch (it does not reset to zero or to some other value). -/
theorem switchPath_preserves_seq_then_advance (flow : FlowState) (newPath : List ByteSeq) :
    (advanceSeq (switchPath flow newPath)).seqNum = flow.seqNum + 1 := rfl

/-- After advancing, switching keeps the incremented sequence number. -/
theorem switchPath_after_advance_seq (flow : FlowState) (newPath : List ByteSeq) :
    (switchPath (advanceSeq flow) newPath).seqNum = flow.seqNum + 1 := rfl

/-! ## Sequences of flow transitions -/

/-- A single transition of a flow: advance the sequence or switch the path. -/
inductive FlowStep where
  | advance : FlowStep
  | switch : List ByteSeq → FlowStep
  deriving Repr, DecidableEq

/-- Apply one transition. -/
def applyStep (flow : FlowState) : FlowStep → FlowState
  | .advance => advanceSeq flow
  | .switch newPath => switchPath flow newPath

/-- An advance increments the sequence number. -/
theorem applyStep_advance_seq (flow : FlowState) :
    (applyStep flow .advance).seqNum = flow.seqNum + 1 := rfl

/-- A switch leaves the sequence number unchanged. -/
theorem applyStep_switch_seq (flow : FlowState) (newPath : List ByteSeq) :
    (applyStep flow (.switch newPath)).seqNum = flow.seqNum := rfl

/-- Every single transition is monotone in `seqNum`. -/
theorem applyStep_seq_mono (flow : FlowState) (step : FlowStep) :
    flow.seqNum ≤ (applyStep flow step).seqNum := by
  cases step <;> simp only [applyStep, advanceSeq, switchPath] <;> omega

/-- Successive states related by one transition are nondecreasing in
  `seqNum`. -/
theorem seqMono_step (f g : FlowState)
    (h : g = advanceSeq f ∨ ∃ p : List ByteSeq, g = switchPath f p) :
    f.seqNum ≤ g.seqNum := by
  rcases h with (h | ⟨p, h⟩)
  · rw [h]
    exact applyStep_seq_mono f .advance
  · rw [h]
    exact applyStep_seq_mono f (.switch p)

/-- The number of `advance` steps in a sequence. -/
def advanceCount : List FlowStep → Nat
  | [] => 0
  | .advance :: rest => 1 + advanceCount rest
  | .switch _ :: rest => advanceCount rest

/-- Nondecreasing `seqNum` across a whole finite sequence of transitions. -/
theorem flowSequence_nondecreasing (flow : FlowState) (steps : List FlowStep) :
    flow.seqNum ≤ (steps.foldl (fun f s => applyStep f s) flow).seqNum := by
  induction steps generalizing flow with
  | nil => simp
  | cons step rest ih =>
      simp only [List.foldl_cons]
      exact Nat.le_trans (applyStep_seq_mono flow step) (ih (applyStep flow step))

/-- The final sequence number is the initial one plus the number of advances,
  so switches contribute nothing. -/
theorem flowSequence_seq_eq (flow : FlowState) (steps : List FlowStep) :
    (steps.foldl (fun f s => applyStep f s) flow).seqNum =
      flow.seqNum + advanceCount steps := by
  induction steps generalizing flow with
  | nil => simp [advanceCount]
  | cons step rest ih =>
      simp only [List.foldl_cons]
      rw [ih (applyStep flow step)]
      cases step <;> simp [advanceCount, applyStep, advanceSeq, switchPath] <;> omega

/-- A sequence of pure path switches never changes the sequence number. -/
theorem switchPath_sequence_seq_const (flow : FlowState) (paths : List (List ByteSeq)) :
    (paths.foldl (fun f p => switchPath f p) flow).seqNum = flow.seqNum := by
  induction paths generalizing flow with
  | nil => rfl
  | cons p rest ih =>
      simp only [List.foldl_cons]
      exact ih (switchPath flow p)

end Smip