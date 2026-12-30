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

/- A tile ID comes from this backend. IDs grow without wrapping and may
   have gaps. A device reset retires all previous allocations. -/
inductive History : Nat → Nat → (Nat → Prop) → (Nat → Prop) → Prop where
  | empty : History 0 0 (fun _ => False) (fun _ => False)
  | issue {last high issued live id} :
      History last high issued live → last < id →
      History id high (fun i => i = id ∨ issued i) (fun i => i = id ∨ live i)
  | retire {last high issued live id} :
      History last high issued live → id ≤ last →
      History last (max high id) issued (fun i => i ≠ id ∧ live i)
  | reset {last high issued live} :
      History last high issued live → History last last issued (fun _ => False)

theorem issued_bound {last high issued live}
    (trace : History last high issued live) : ∀ i, issued i → i ≤ last := by
  induction trace with
  | empty => intro i h; contradiction
  | issue _ fresh ih =>
    intro i h
    rcases h with rfl | prev
    · exact Nat.le_refl _
    · exact Nat.le_trans (ih i prev) (Nat.le_of_lt fresh)
  | retire _ _ ih => exact ih
  | reset _ ih => exact ih

theorem above_retired_is_live {last high issued live}
    (trace : History last high issued live) : ∀ i, issued i → high < i → live i := by
  induction trace with
  | empty => intro i h; contradiction
  | issue _ _ ih =>
    intro i h newer
    exact Or.imp_right (fun prev => ih i prev newer) h
  | retire _ _ ih =>
    intro i h newer
    exact ⟨by omega, ih i h (by omega)⟩
  | reset prior _ =>
    intro i h newer
    exact (Nat.not_lt_of_ge (issued_bound prior i h)) newer

end Atlas

def main : IO Unit := do
  -- The headless store issues a texture and a tile for each new key.
  let mut last := 0
  for n in [254, 255, 256, 511] do
    let mut hint := 0
    let base := last
    let mut retired := last
    IO.println s!"0,0,0,0,{retired}"
    for i in [0:n] do
      hint := Atlas.add hint
      last := last + 2
      IO.println s!"1,{i},{i+1},{hint},{retired}"
    -- Alternating ends cause swap removals to move entries in the cache.
    for i in [0:n] do
      let k := if i % 2 = 0 then i / 2 else n - 1 - i / 2
      hint := Atlas.drop hint
      retired := max retired (base + 2 * (k + 1))
      IO.println s!"2,{k},{n-1-i},{hint},{retired}"
    hint := Atlas.add hint
    last := last + 2
    IO.println s!"1,0,1,{hint},{retired}"
    IO.println s!"2,0,0,{Atlas.drop hint},{last}"
