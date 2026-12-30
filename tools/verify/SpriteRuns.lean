import Std

/-!
Each bit in the rectangle comparison is part of one of four 32-bit
coordinates. Concatenating the coordinates commutes with XOR and OR.
The traversal proof assumes that exact matches are live. A crop can
still be accepted by the scalar predicate after the grouped check fails.
-/

namespace SpriteRuns

theorem exact_four (a b c d w x y z : BitVec 128) :
    ((a ^^^ w) ||| (b ^^^ x) ||| (c ^^^ y) ||| (d ^^^ z)) = 0 ↔
      a = w ∧ b = x ∧ c = y ∧ d = z := by
  bv_decide

inductive Tile where
  | invalid | exact | crop
  deriving DecidableEq

def scalar : List Tile → Nat
  | [] => 0
  | .invalid :: _ => 0
  | _ :: rest => 1 + scalar rest

def grouped : List Tile → Nat
  | .exact :: .exact :: .exact :: .exact :: rest => 4 + grouped rest
  | xs => scalar xs

-- The iterator finds the first accepted sprite individually. For the
-- remaining suffix, skipping exact groups cannot skip a gap or end early.
theorem same_end (xs : List Tile) : grouped xs = scalar xs := by
  induction xs using grouped.induct with
  | case1 rest ih =>
    rw [grouped, ih]
    simp only [scalar]
    omega
  | case2 xs h =>
    rw [grouped]
    exact h

-- An independent scalar reference emits bit masks of maximal run starts
-- and exclusive ends, relative to the full buffer, including a sentinel.
def masks (length pattern : Nat) : Nat × Nat := Id.run do
  let mut inside := false
  let mut starts := 0
  let mut ends := 0
  for i in [:length+1] do
    let live := i < length && pattern / 3^i % 3 != 0
    if live && !inside then starts := starts + 2^(i+1)
    if !live && inside then ends := ends + 2^(i+1)
    inside := live
  return (starts, ends)

end SpriteRuns

def main : IO Unit := do
  for length in [:10] do
    for pattern in [:3^length] do
      let (starts, ends) := SpriteRuns.masks length pattern
      IO.println s!"{length},{pattern},{starts},{ends}"
