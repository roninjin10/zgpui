import Std

/-!
A bucket counts keys, including keys whose tile the backend retired.
After saturation it stays conservative until the entire map is cleared.
Only a zero count can rule out a lookup.
-/
namespace Atlas

def valid (keys hint : Nat) : Prop :=
  hint = 255 ∨ (hint = keys ∧ hint < 255)

def add (hint : Nat) := min 255 (hint + 1)
def drop (hint : Nat) := if hint = 255 then 255 else hint - 1

theorem clear : valid 0 0 := by unfold valid; omega

theorem insert {n h : Nat} (prior : valid n h) : valid (n + 1) (add h) := by
  unfold valid add at *
  omega

theorem remove {n h : Nat} (prior : valid (n + 1) h) :
    h ≠ 0 ∧ valid n (drop h) := by
  unfold valid drop at *
  split <;> omega

theorem no_false_negative {n : Nat} (prior : valid n 0) : n = 0 := by
  unfold valid at prior
  omega

inductive Reachable : Nat → Nat → Prop where
  | reset : Reachable 0 0
  | put {n h} : Reachable n h → Reachable (n + 1) (add h)
  | erase {n h} : Reachable (n + 1) h → Reachable n (drop h)

theorem invariant {n h} (trace : Reachable n h) : valid n h := by
  induction trace with
  | reset => exact clear
  | put _ ih => exact insert ih
  | erase _ ih => exact (remove ih).2

end Atlas

def main : IO Unit := do
  for n in [254, 255, 256, 511] do
    let mut hint := 0
    IO.println "0,0,0,0"
    for i in [0:n] do
      hint := Atlas.add hint
      IO.println s!"1,{i},{i+1},{hint}"
    -- Alternating ends cause swap removals to move entries in the cache.
    for i in [0:n] do
      let k := if i % 2 = 0 then i / 2 else n - 1 - i / 2
      hint := Atlas.drop hint
      IO.println s!"2,{k},{n-1-i},{hint}"
    hint := Atlas.add hint
    IO.println s!"1,0,1,{hint}"
    IO.println s!"2,0,0,{Atlas.drop hint}"
