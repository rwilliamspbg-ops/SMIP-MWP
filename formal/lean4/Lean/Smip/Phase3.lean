import Smip.RoutingSpec
import Smip.RouterModel
import Smip.CryptoSpec
import Smip.AFXDPSpec
import Smip.WireSpec

namespace Smip

/-!
Phase 3 formalization.

Model scope: nodes are natural-number IDs, and a routing table is a total
function `Node → Node → Option Node`. The model abstracts physical topology,
links, and edge weights; it is sufficient for the proven TTL/loop-freedom
properties below. A richer topology/edge-weighted model is future work.
-/

/- Richer network model for initial formalization. -/

/- Node is represented as a natural number id. -/
abbrev Node := Nat

/- Packet carries current location `loc`, destination `dst`, and a TTL counter. -/
structure Packet where
  loc : Node
  dst : Node
  ttl : Nat
  deriving Repr

/- A routing table maps (node, destination) -> optional next-hop node. -/
abbrev RoutingTable := Node → Node → Option Node

/- A network step forwards a packet according to the routing table if TTL > 0
   and a next-hop exists. Otherwise the packet is unchanged. -/
def forward_step (rt : RoutingTable) (p : Packet) : Packet :=
  match p.ttl with
  | 0 => p
  | Nat.succ k =>
    match rt p.loc p.dst with
    | none => { p with ttl := k }
    | some next => { loc := next, dst := p.dst, ttl := k }

/- Repeated forwarding: apply `n` steps. -/
def forward_n (rt : RoutingTable) : Nat → Packet → Packet
  | 0, p => p
  | Nat.succ n, p => forward_n rt n (forward_step rt p)

/- Lemma: Each forward_step decreases TTL by exactly 1 when TTL > 0. -/
theorem ttl_decreases_when_forwarded (rt : RoutingTable) (p : Packet) :
  p.ttl > 0 → (forward_step rt p).ttl = p.ttl - 1 := by
  intro h
  cases p with
  | mk loc dst ttl =>
    cases ttl with
    | zero => simp [forward_step]
    | succ k =>
      simp [forward_step]
      cases rt loc dst <;> simp

/-- Corollary: after `p.ttl` steps, TTL is zero. -/
theorem ttl_reaches_zero (rt : RoutingTable) (p : Packet) :
  (forward_n rt p.ttl p).ttl = 0 := by
  generalize ht : p.ttl = n
  induction n generalizing p with
  | zero =>
      simp [forward_n, ht]
  | succ k ih =>
      simp [forward_n]
      have hstep : (forward_step rt p).ttl = k := by
        have hpos : p.ttl > 0 := by omega
        rw [ttl_decreases_when_forwarded rt p hpos]
        omega
      exact ih (forward_step rt p) hstep

/- Definition (loop-freedom relative to TTL): there is no infinite forwarding
   sequence because TTL is strictly decreasing and bounded below by 0. -/

theorem no_infinite_forwarding (rt : RoutingTable) (p : Packet) :
  ∃ n, (forward_n rt n p).ttl = 0 := by
  refine ⟨p.ttl, ?_⟩
  exact ttl_reaches_zero rt p

end Smip
