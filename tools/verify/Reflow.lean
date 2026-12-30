import Std

/-!
One overflow search in a monotone glyph run. The threshold comparison is
abstract, so equal coordinates and empty suffixes need no special cases.
A cluster start is any non-continuation, independent of the threshold.
The end sentinel n is never required to satisfy either predicate.
-/

namespace Reflow

abbrev Check := Nat → Bool

def MonotoneOn (past : Check) (start n : Nat) : Prop :=
  ∀ i j, start ≤ i → i ≤ j → j < n → past i = true → past j = true

private theorem true_of_not_false {b : Bool} (h : b ≠ false) : b = true := by
  cases b <;> simp_all

structure First (p : Check) (start n x : Nat) : Prop where
  lower : start ≤ x
  upper : x ≤ n
  accept : x < n → p x = true
  reject : ∀ i, start ≤ i → i < x → p i = false

/-- The reference checks one index at a time, without any order assumption. -/
def walk (p : Check) (n : Nat) : Nat → Nat → Nat
  | 0, lo => lo
  | fuel + 1, lo =>
    if lo < n ∧ p lo = false then walk p n fuel (lo + 1) else lo

theorem walk_first (p : Check) (n fuel lo : Nat) (bound : lo ≤ n)
    (enough : n - lo ≤ fuel) : First p lo n (walk p n fuel lo) := by
  induction fuel generalizing lo with
  | zero =>
    simp only [walk]
    exact ⟨Nat.le_refl _, bound, by omega, fun _ _ _ => by omega⟩
  | succ fuel ih =>
    simp only [walk]
    split
    · rename_i h
      have rest := ih (lo + 1) (by omega) (by omega)
      exact ⟨Nat.le_trans (by omega) rest.lower, rest.upper, rest.accept, by
        intro i hi hx
        by_cases same : i = lo
        · exact same ▸ h.2
        · exact rest.reject i (by omega) hx⟩
    · rename_i h
      exact ⟨Nat.le_refl _, bound, fun lt => true_of_not_false (fun no => h ⟨lt, no⟩),
        fun _ _ _ => by omega⟩

theorem First.unique {p : Check} {start n x y : Nat} (a : First p start n x)
    (b : First p start n y) : x = y := by
  rcases Nat.lt_trichotomy x y with lt | eq | gt
  · have bad := b.reject x a.lower lt
    simp [a.accept (Nat.lt_of_lt_of_le lt b.upper)] at bad
  · exact eq
  · have bad := a.reject y b.lower gt
    simp [b.accept (Nat.lt_of_lt_of_le gt a.upper)] at bad

/-- For a monotone predicate its first match determines every probe. -/
theorem First.probe {p : Check} {start n x : Nat} (a : First p start n x)
    (mono : MonotoneOn p start n) (i : Nat) (lo : start ≤ i) (hi : i < n) :
    p i = true ↔ x ≤ i := by
  constructor
  · intro yes
    by_cases lt : i < x
    · simp [a.reject i lo lt] at yes
    · omega
  · intro le
    exact mono x i a.lower le hi (a.accept (by omega))

def bisect (p : Check) : Nat → Nat → Nat → Nat
  | 0, lo, _ => lo
  | fuel + 1, lo, hi =>
    if lo < hi then
      let mid := lo + (hi - lo) / 2
      if p mid then bisect p fuel lo mid else bisect p fuel (mid + 1) hi
    else lo

theorem bisect_eq {p : Check} {start n x : Nat} (a : First p start n x)
    (mono : MonotoneOn p start n) (fuel lo hi : Nat) (left : start ≤ lo)
    (right : hi ≤ n) (lower : lo ≤ x) (upper : x ≤ hi) (enough : hi - lo ≤ fuel) :
    bisect p fuel lo hi = x := by
  induction fuel generalizing lo hi with
  | zero => simp only [bisect]; omega
  | succ fuel ih =>
    simp only [bisect]
    split
    · have probe := a.probe mono (lo + (hi - lo) / 2) (by omega) (by omega)
      simp only [probe]
      split <;> apply ih <;> omega
    · omega

/-- cap models maxInt(usize) in both saturating operations. -/
def expand (p : Check) (n cap : Nat) : Nat → Nat → Nat → Nat → Nat
  | 0, lo, hi, _ => bisect p n lo hi
  | fuel + 1, lo, hi, step =>
    if hi < n ∧ p hi = false then
      expand p n cap fuel (hi + 1) (min (min (hi + step) cap) n) (min (step * 2) cap)
    else bisect p n lo hi

theorem expand_eq {p : Check} {start n x : Nat} (a : First p start n x)
    (mono : MonotoneOn p start n) (cap : Nat) (fits : n ≤ cap)
    (fuel lo hi step : Nat) (left : start ≤ lo) (ordered : lo ≤ hi)
    (right : hi ≤ n) (lower : lo ≤ x) (positive : 0 < step) (enough : n - hi ≤ fuel) :
    expand p n cap fuel lo hi step = x := by
  have endBound := a.upper
  induction fuel generalizing lo hi step with
  | zero =>
    simp only [expand]
    apply bisect_eq a mono <;> omega
  | succ fuel ih =>
    simp only [expand]
    split
    · rename_i h
      have next : ¬ x ≤ hi := by
        intro le
        have yes := (a.probe mono hi (by omega) h.1).mpr le
        simp [h.2] at yes
      apply ih <;> omega
    · rename_i h
      have upper : x ≤ hi := by
        by_cases lt : hi < n
        · exact (a.probe mono hi (by omega) lt).mp
            (true_of_not_false (fun no => h ⟨lt, no⟩))
        · omega
      apply bisect_eq a mono <;> omega

def firstPast (p : Check) (n cap start hint : Nat) : Nat :=
  if start ≤ hint ∧ hint < n ∧ p hint = true ∧ (hint = start ∨ p (hint - 1) = false)
  then hint else expand p n cap n start start 1

theorem firstPast_eq_walk (p : Check) (n cap start hint : Nat)
    (mono : MonotoneOn p start n) (fits : n ≤ cap) (bound : start ≤ n) :
    firstPast p n cap start hint = walk p n n start := by
  have a := walk_first p n n start bound (by omega)
  have low := a.lower
  unfold firstPast
  split
  · rename_i h
    have upper := (a.probe mono hint h.1 h.2.1).mp h.2.2.1
    rcases h.2.2.2 with eq | prev
    · omega
    · by_cases lt : walk p n n start < hint
      · have yes := (a.probe mono (hint - 1) (by omega) (by omega)).mpr (by omega)
        simp [prev] at yes
      · omega
  · apply expand_eq a mono cap fits <;> omega

/-- Skipping arbitrary continuations after the search agrees with a single
    linear scan which tests both properties at each candidate. -/
theorem cluster_eq_walk (past begins : Check) (n cap start hint : Nat)
    (mono : MonotoneOn past start n) (fits : n ≤ cap) (bound : start ≤ n) :
    walk begins n n (firstPast past n cap start hint) =
      walk (fun i => past i && begins i) n n start := by
  rw [firstPast_eq_walk past n cap start hint mono fits bound]
  have a := walk_first past n n start bound (by omega)
  have b := walk_first begins n n _ a.upper (by omega)
  apply First.unique _ (walk_first _ n n start bound (by omega))
  refine ⟨Nat.le_trans a.lower b.lower, b.upper, ?_, ?_⟩
  · intro lt
    have yes := (a.probe mono _ (Nat.le_trans a.lower b.lower) lt).mpr b.lower
    simp [yes, b.accept lt]
  · intro i lo hi
    by_cases lt : i < walk past n n start
    · simp [a.reject i lo lt]
    · simp [b.reject i (by omega) hi]

/- A candidate may come from a byte offset, a visual row length or a
   floating-point interpolation. Neither a bound on the estimation error
   nor a uniform advance is needed. The end sentinel is a valid cut. -/
def caretCut (p : Check) (n start guess : Nat) : Nat :=
  if start ≤ guess ∧ guess ≤ n ∧ (guess = start ∨ p (guess - 1) = false) ∧
      (guess = n ∨ p guess = true)
  then guess else bisect p n start n

theorem caretCut_eq_walk (p : Check) (n start guess : Nat)
    (mono : MonotoneOn p start n) (bound : start ≤ n) :
    caretCut p n start guess = walk p n n start := by
  have a := walk_first p n n start bound (by omega)
  have lower := a.lower
  have upper := a.upper
  unfold caretCut
  split
  · rename_i h
    have left : guess ≤ walk p n n start := by
      rcases h.2.2.1 with eq | no
      · omega
      · by_cases lt : walk p n n start < guess
        · have yes := (a.probe mono (guess - 1) (by omega) (by omega)).mpr (by omega)
          simp [no] at yes
        · omega
    apply Nat.le_antisymm left
    by_cases last : guess = n
    · omega
    · exact (a.probe mono guess h.1 (by omega)).mp (h.2.2.2.resolve_left last)
  · apply bisect_eq a mono <;> omega

/-- Search back from the glyph before the cut, or from zero when
the pointer precedes all glyphs. The first glyph always starts a cluster. -/
def previousStart (begins : Check) (a : Nat) :=
  a - walk (fun j => begins (a - j)) a a 0

def Stop (begins : Check) (n i : Nat) : Prop :=
  i = 0 ∨ i = n ∨ begins i = true

/-- Even with arbitrary cluster sizes, the two walks leave no possible
stop between them. The row end is a stop without indexing a glyph. -/
theorem bracket (begins : Check) (n a : Nat) (valid : a < n) :
    let l := previousStart begins a
    let r := walk begins n n (a+1)
    l ≤ a ∧ a < r ∧ r ≤ n ∧ Stop begins n l ∧ Stop begins n r ∧
      ∀ i, Stop begins n i → i ≤ l ∨ r ≤ i := by
  let rev := fun j => begins (a - j)
  let d := walk rev a a 0
  let r := walk begins n n (a+1)
  have left : First rev 0 a d := walk_first rev a a 0 (by omega) (by omega)
  have right : First begins (a+1) n r := walk_first begins n n (a+1) (by omega) (by omega)
  have dl := left.upper
  have rl := right.lower
  have ru := right.upper
  change a - d ≤ a ∧ a < r ∧ r ≤ n ∧ Stop begins n (a - d) ∧ Stop begins n r ∧ _
  refine ⟨by omega, by omega, ru, ?_, ?_, ?_⟩
  · by_cases h : d < a
    · exact Or.inr (Or.inr (left.accept h))
    · exact Or.inl (by omega)
  · by_cases h : r < n
    · exact Or.inr (Or.inr (right.accept h))
    · exact Or.inr (Or.inl (by omega))
  · intro i stop
    change i ≤ a - d ∨ r ≤ i
    by_cases gap : a - d < i ∧ i < r
    · have start : begins i = true := by
        rcases stop with h | h | h
        · omega
        · omega
        · exact h
      by_cases h : i ≤ a
      · have no := left.reject (a - i) (by omega) (by omega)
        simp [rev, show a - (a - i) = i by omega, start] at no
      · have no := right.reject i (by omega) gap.2
        simp [start] at no
    · omega

def distance (x q : Int) := max (x - q) (q - x)

/-- In a nonempty ordered fragment with a terminal advance, comparing
the two neighbors gives a nearest legal stop. Equal distances take the
left neighbor. No assumption on the order of the byte labels is needed. -/
theorem nearest (x : Nat → Int) (q : Int) (begins : Check) (n hint : Nat)
    (valid : 0 < n) (mono : ∀ i j, i ≤ j → j ≤ n → x i ≤ x j) (edge : q ≤ x n) :
    let cut := caretCut (fun i => decide (q ≤ x i)) n 0 hint
    let a := cut - 1
    let l := previousStart begins a
    let r := walk begins n n (a+1)
    let pick := if x r - q < q - x l then r else l
    Stop begins n pick ∧ pick ≤ n ∧
      ∀ i, i ≤ n → Stop begins n i → distance (x pick) q ≤ distance (x i) q := by
  let past := fun i => decide (q ≤ x i)
  let cut := caretCut past n 0 hint
  have ordered : MonotoneOn past 0 n := by
    intro i j _ le lt yes
    exact decide_eq_true (Int.le_trans (of_decide_eq_true yes) (mono i j le (by omega)))
  have f : First past 0 n cut := by
    rw [show cut = walk past n n 0 from caretCut_eq_walk past n 0 hint ordered (by omega)]
    exact walk_first past n n 0 (by omega) (by omega)
  have last := f.upper
  let a := cut - 1
  let l := previousStart begins a
  let r := walk begins n n (a+1)
  obtain ⟨ll, ar, rn, ls, rs, sides⟩ := bracket begins n a (by omega)
  change l ≤ a at ll
  change a < r at ar
  change r ≤ n at rn
  have qr : q ≤ x r := by
    by_cases h : r < n
    · exact of_decide_eq_true ((f.probe ordered r (by omega) h).mpr (by unfold a at ar; omega))
    · rw [show r = n by omega]
      exact edge
  have lq : x l < q ∨ l = 0 := by
    by_cases h : l < cut
    · have no := f.reject l (by omega) h
      simp [past] at no
      exact Or.inl no
    · right
      unfold a at ll
      omega
  let pick := if x r - q < q - x l then r else l
  change Stop begins n pick ∧ pick ≤ n ∧ ∀ i, i ≤ n → Stop begins n i → distance (x pick) q ≤ distance (x i) q
  refine ⟨?_, ?_, ?_⟩
  · unfold pick; split
    · exact rs
    · exact ls
  · unfold pick; split <;> omega
  · intro i hi stop
    have lr := mono l r (by omega) rn
    have side : i ≤ l ∨ r ≤ i := sides i stop
    rcases side with h | h
    · have lower := mono i l h (by omega)
      by_cases equal : i = l
      · subst i; unfold pick distance; split <;> omega
      · unfold pick distance; split <;> omega
    · have upper := mono r i h hi
      unfold pick distance; split <;> omega

end Reflow

open Reflow

/- Both expected indices come from independent linear scans. The Zig
   verifier realizes the same threshold as a strict width comparison. -/
/-- Linear stop walk, independent of the two searches. Only consecutive
equal byte labels make one cluster. Work in integer eighth pixels and
occasionally query a midpoint to exercise ties. -/
private def linearStop (row n stride gate mask : Nat) : Nat := Id.run do
  if n = 0 then return 0
  let q := 2 * gate - row % 2
  let mut previous := 0
  for i in [1:n] do
    if (mask / 2 ^ (i % 8)) % 2 = 0 then continue
    let x := 2 * (i / stride)
    if q ≤ x then
      return if x - q < q - 2 * (previous / stride) then i else previous
    previous := i
  let edge := 2 * ((n - 1) / stride + 1)
  return if q ≥ edge || edge - q < q - 2 * (previous / stride) then n else previous

private def emit (row n start hint stride gate mask : Nat) : IO Unit := do
  let past := fun i : Nat => decide (gate ≤ i / stride)
  let begins := fun i : Nat => decide ((mask / 2 ^ (i % 8)) % 2 = 1)
  let first := walk past n n start
  let cluster := walk (fun i => past i && begins i) n n start
  -- A small cap exercises saturation even on short examples.
  let fast := firstPast past n (max 1 n) start hint
  if fast != first || walk begins n n fast != cluster || caretCut past n start hint != first then
    throw (IO.userError s!"Inconsistent reflow search at row {row}")
  IO.println s!"{row},{n},{start},{hint},{stride},{gate},{mask},{first},{cluster},{linearStop row n stride gate mask}"

def main : IO Unit := do
  let mut row := 0
  -- All monotone thresholds, starts, in-range hints plus two sentinels,
  -- and cluster masks for each length through five.
  for n in [0:6] do
    for start in [0:n + 1] do
      for hint in [0:n + 2] do
        for gate in [0:n + 1] do
          for mask in [0:2 ^ n] do
            emit row n start hint 1 gate mask
            row := row + 1
  -- Include empty suffixes, long gaps and tied coordinates around powers of two.
  for i in [0:4096] do
    let n := 6 + i % 252
    let stride := 1 + i / 252 % 4
    let start := if i % 5 = 0 then 0 else (i * 97 + 13) % (n + 1)
    let gate := if i % 7 = 0 then n / stride + 1 else (i * 73 + 29) % (n / stride + 1)
    let cut := min n (max start (gate * stride))
    let hint := match i / 37 % 6 with
      | 0 => cut
      | 1 => cut - 1
      | 2 => cut + 1
      | 3 => start
      | 4 => n + 1
      | _ => (i * 149 + 11) % (n + 1)
    emit row n start hint stride gate (i % 256)
    row := row + 1
