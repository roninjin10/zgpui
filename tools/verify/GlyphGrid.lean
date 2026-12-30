import Std

/-!
Coordinates are signed sixteenths of a device pixel. A raster step is a
quarter pixel. Among equally near steps the one toward zero must win.
The placement proof applies to every integer coordinate in this model.
The executable comparison uses only inputs exactly representable in f32.
-/

namespace GlyphGrid

def nearest (x : Int) : Int :=
  if x < 0 then -((-x + 1) / 4) else (x + 1) / 4

def distance (x q : Int) : Int := max (x - 4 * q) (4 * q - x)

theorem closest (x q : Int) :
    distance x (nearest x) ≤ distance x q ∧
    (distance x (nearest x) = distance x q → (nearest x).natAbs ≤ q.natAbs) := by
  unfold distance nearest
  split <;> omega

/-- Splitting at the previous whole pixel makes the shift nonnegative,
    including for glyphs immediately to the left of the origin. -/
theorem placement (q : Int) :
    4 * (q / 4) + q % 4 = q ∧ 0 ≤ q % 4 ∧ q % 4 < 4 ∧
    (∀ p r : Int, 4 * p + r = q → 0 ≤ r → r < 4 → p = q / 4 ∧ r = q % 4) := by
  refine ⟨by omega, by omega, by omega, ?_⟩
  intro p r h lower upper
  omega

/-- Reducing the unsigned two's complement representation modulo four
    preserves the mathematical shift of the signed step. -/
theorem low_bits (q : Int) : (q % 4294967296) % 4 = q % 4 := by
  omega

end GlyphGrid

def main : IO Unit := do
  for i in [0:16385] do
    let x : Int := (i : Int) - 8192
    let q := GlyphGrid.nearest x
    IO.println s!"{x},{q / 4},{q % 4}"
