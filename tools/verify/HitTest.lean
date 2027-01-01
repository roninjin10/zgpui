import Std

/-!
Window hit testing after containment has been computed.

The input is front to back, i.e. reverse traversal of prepaint records.
Each `covered` bit represents the result of intersecting the box with its
content mask and testing the point. IDs need not be distinct.

`update` models the successful scan in src/window_pointer/frame.zig.
`alternate` models the first optional cutoff in src/native_view.zig,
src/frame_records/frame.zig and GPUI window.rs at 83aa0dee. The two
implementations are checked against independent rules for whether an
occurrence of an ID is reachable through the layers in front of it.

The proofs concern these Lean definitions. The executable CSV vectors let
the same inputs be checked against Zig. Coordinates, memory allocation,
pointer lifetimes and the traversal of the record tree are outside the model.
-/

namespace HitTest

inductive Behavior where
  | normal
  | block_mouse
  | block_mouse_except_scroll

structure Box where
  id : Nat
  covered : Bool
  behavior : Behavior

structure Hits where
  ids : List Nat
  hover : Nat

def Hits.hovered (hits : Hits) : List Nat :=
  hits.ids.take hits.hover

/-- Append the covering box before applying either blocking rule. -/
def update : List Box → Bool → List Nat → Nat → Hits
  | [], _, ids, count => ⟨ids, count⟩
  | x :: xs, cut, ids, count =>
    if x.covered then
      let more := ids ++ [x.id]
      let n := if cut then count else more.length
      match x.behavior with
      | .normal => update xs cut more n
      | .block_mouse => ⟨more, n⟩
      | .block_mouse_except_scroll => update xs true more n
    else update xs cut ids count

def scan (xs : List Box) : Hits := update xs false [] 0

/-- A missing pointer clears both fields. Reverse prepaint order exactly once. -/
def atPointer (present : Bool) (paintOrder : List Box) : Hits :=
  if present then scan paintOrder.reverse else ⟨[], 0⟩

/-- The alternative algorithm remembers the first scroll-only boundary.
It defaults to the final number of hits if no such boundary occurred. -/
def alternate : List Box → List Nat → Option Nat → Hits
  | [], ids, limit => ⟨ids, limit.getD ids.length⟩
  | x :: xs, ids, limit =>
    if x.covered then
      let more := ids ++ [x.id]
      match x.behavior with
      | .normal => alternate xs more limit
      | .block_mouse => ⟨more, limit.getD more.length⟩
      | .block_mouse_except_scroll =>
        alternate xs more (some (limit.getD more.length))
    else alternate xs ids limit

/-- The two representations agree even when resuming from an arbitrary
accumulated list and an already selected cutoff. -/
theorem update_eq_alternate (xs : List Box) (ids : List Nat) (limit : Option Nat) :
    update xs limit.isSome ids (limit.getD ids.length) = alternate xs ids limit := by
  induction xs generalizing ids limit with
  | nil => rfl
  | cons x xs ih =>
    rcases x with ⟨i, covered, behavior⟩
    cases covered with
    | false => exact ih ids limit
    | true =>
      cases behavior with
      | normal =>
        cases limit with
        | none => exact ih (ids ++ [i]) none
        | some n => exact ih (ids ++ [i]) (some n)
      | block_mouse => cases limit <;> rfl
      | block_mouse_except_scroll =>
        cases limit with
        | none => exact ih (ids ++ [i]) (some (ids ++ [i]).length)
        | some n => exact ih (ids ++ [i]) (some n)

theorem scans_agree (xs : List Box) : scan xs = alternate xs [] none :=
  update_eq_alternate xs [] none

inductive Channel where
  | hover
  | scroll

/-- Whether a box allows this channel to reach an occurrence behind it. -/
def passes (ch : Channel) (x : Box) : Bool :=
  if x.covered then
    match x.behavior with
    | .normal => true
    | .block_mouse => false
    | .block_mouse_except_scroll =>
      match ch with
      | .hover => false
      | .scroll => true
  else true

/-- An independent traversal for each channel, without a shared cutoff. -/
def visible (ch : Channel) : List Box → List Nat
  | [] => []
  | x :: xs =>
    let behind := if passes ch x then visible ch xs else []
    if x.covered then x.id :: behind else behind

theorem alternate_spec (xs : List Box) (ids : List Nat) (limit : Option Nat) :
    alternate xs ids limit =
      ⟨ids ++ visible .scroll xs, limit.getD (ids.length + (visible .hover xs).length)⟩ := by
  induction xs generalizing ids limit with
  | nil => simp [alternate, visible]
  | cons x xs ih =>
    rcases x with ⟨i, covered, behavior⟩
    cases covered with
    | false => exact ih ids limit
    | true =>
      cases behavior <;> cases limit <;>
        simp [alternate, visible, passes, ih, List.append_assoc, Nat.add_assoc, Nat.add_comm 1]

theorem scan_spec (xs : List Box) :
    scan xs = ⟨visible .scroll xs, (visible .hover xs).length⟩ := by
  rw [scans_agree]
  simpa using alternate_spec xs [] none

theorem hover_is_prefix (xs : List Box) :
    (visible .scroll xs).take (visible .hover xs).length = visible .hover xs := by
  induction xs with
  | nil => rfl
  | cons x xs ih =>
    rcases x with ⟨i, covered, behavior⟩
    cases covered <;> cases behavior <;> simp [visible, passes, ih]

theorem hovered_spec (xs : List Box) : (scan xs).hovered = visible .hover xs := by
  rw [scan_spec]
  exact hover_is_prefix xs

theorem count_bounds (xs : List Box) :
    (scan xs).hover ≤ (scan xs).ids.length ∧ (scan xs).ids.length ≤ xs.length := by
  rw [scan_spec]
  change (visible .hover xs).length ≤ (visible .scroll xs).length ∧
    (visible .scroll xs).length ≤ xs.length
  induction xs with
  | nil => exact ⟨Nat.le_refl 0, Nat.le_refl 0⟩
  | cons x xs ih =>
    rcases x with ⟨i, covered, behavior⟩
    cases covered with
    | false => exact ⟨ih.1, Nat.le_trans ih.2 (Nat.le_succ _)⟩
    | true =>
      cases behavior with
      | normal => exact ⟨Nat.succ_le_succ ih.1, Nat.succ_le_succ ih.2⟩
      | block_mouse => exact ⟨Nat.le_refl 1, Nat.succ_le_succ (Nat.zero_le _)⟩
      | block_mouse_except_scroll =>
        exact ⟨Nat.succ_le_succ (Nat.zero_le _), Nat.succ_le_succ ih.2⟩

/-- Replay may split the traversal anywhere. The suffix contributes exactly
when every box before the split allows the channel through. -/
theorem visible_append (ch : Channel) (front back : List Box) :
    visible ch (front ++ back) =
      visible ch front ++ (if front.all (passes ch) then visible ch back else []) := by
  induction front with
  | nil => simp [visible]
  | cons x xs ih =>
    cases hc : x.covered <;> cases hp : passes ch x <;>
      simp [visible, hc, hp, ih]

/-- A decomposition into a clear foreground, a covered occurrence, and an
unconstrained background. This definition does not use either scanner. -/
def reachable (ch : Channel) (i : Nat) (xs : List Box) : Prop :=
  ∃ (front : List Box) (x : Box) (back : List Box),
    xs = front ++ (x :: back) ∧ i = x.id ∧ x.covered = true ∧ front.all (passes ch) = true

theorem visible_cons (ch : Channel) (i : Nat) (x : Box) (xs : List Box) :
    i ∈ visible ch (x :: xs) ↔
      (i = x.id ∧ x.covered = true) ∨ (passes ch x = true ∧ i ∈ visible ch xs) := by
  cases hc : x.covered <;> cases hp : passes ch x <;> simp [visible, hc, hp]

theorem mem_visible_iff (ch : Channel) (i : Nat) (xs : List Box) :
    i ∈ visible ch xs ↔ reachable ch i xs := by
  unfold reachable
  induction xs with
  | nil =>
    constructor
    · intro impossible
      cases impossible
    · rintro ⟨front, target, back, eq, _, _, _⟩
      cases front <;> cases eq
  | cons x xs ih =>
    rw [visible_cons, ih]
    constructor
    · rintro (⟨same, covered⟩ | ⟨pass, front, target, back, eq, same, covered, clear⟩)
      · exact ⟨[], x, xs, rfl, same, covered, rfl⟩
      · exact ⟨x :: front, target, back, congrArg (List.cons x) eq, same, covered,
          by simp [pass, clear]⟩
    · rintro ⟨front, target, back, eq, same, covered, clear⟩
      cases front with
      | nil =>
        have aligned : x = target ∧ xs = back := List.cons.inj eq
        exact Or.inl ⟨same.trans (congrArg Box.id aligned.1.symm), by rw [aligned.1]; exact covered⟩
      | cons y ys =>
        have aligned : x = y ∧ xs = ys ++ (target :: back) := List.cons.inj eq
        have both : passes ch y = true ∧ ys.all (passes ch) = true := by
          simpa using clear
        exact Or.inr ⟨aligned.1.symm ▸ both.1, ys, target, back, aligned.2, same, covered, both.2⟩

theorem can_scroll (xs : List Box) (i : Nat) :
    i ∈ (scan xs).ids ↔ reachable .scroll i xs := by
  rw [scan_spec]
  exact mem_visible_iff .scroll i xs

theorem can_hover (xs : List Box) (i : Nat) :
    i ∈ (scan xs).hovered ↔ reachable .hover i xs := by
  rw [hovered_spec]
  exact mem_visible_iff .hover i xs

/-- Direct query in PointerRecord.isHoveredAt. A blocker can hit itself. -/
def hoveredAt (i : Nat) : List Box → Bool
  | [] => false
  | x :: xs =>
    if x.covered then
      if i = x.id then true else
        match x.behavior with
        | .normal => hoveredAt i xs
        | _ => false
    else hoveredAt i xs

theorem direct_hover_agrees (xs : List Box) (i : Nat) :
    hoveredAt i xs = true ↔ i ∈ (scan xs).hovered := by
  rw [hovered_spec]
  induction xs with
  | nil => simp [hoveredAt, visible]
  | cons x xs ih =>
    rcases x with ⟨j, covered, behavior⟩
    cases covered with
    | false => exact ih
    | true =>
      cases behavior <;> by_cases he : i = j <;> simp [hoveredAt, visible, passes, he, ih]

def isHovered (hits : Hits) (i : Nat) (captured : Option Nat) (keyboard : Bool) : Bool :=
  if captured = some i then true else
    if keyboard then false else decide (i ∈ hits.hovered)

theorem capture_and_modality (xs : List Box) (i : Nat) (captured : Option Nat)
    (keyboard : Bool) :
    isHovered (scan xs) i captured keyboard = true ↔
      captured = some i ∨ (keyboard = false ∧ reachable .hover i xs) := by
  cases keyboard <;> by_cases he : captured = some i <;> simp [isHovered, he, can_hover]

theorem no_pointer (xs : List Box) : atPointer false xs = ⟨[], 0⟩ := rfl

theorem missed_box (xs : List Box) (i : Nat) (b : Behavior) :
    scan (⟨i, false, b⟩ :: xs) = scan xs := rfl

theorem full_block (xs : List Box) (i : Nat) :
    scan (⟨i, true, .block_mouse⟩ :: xs) = ⟨[i], 1⟩ := rfl

theorem scroll_only (xs : List Box) (i : Nat) :
    scan (⟨i, true, .block_mouse_except_scroll⟩ :: xs) =
      ⟨i :: (scan xs).ids, 1⟩ := by
  simp [scan_spec, visible, passes]

/-- A second partial blocker must not move the first boundary. -/
theorem repeated_boundary (xs : List Box) (a b c : Nat) :
    scan (⟨a, true, .block_mouse_except_scroll⟩ ::
          ⟨b, true, .block_mouse_except_scroll⟩ ::
          ⟨c, true, .block_mouse⟩ :: xs) = ⟨[a, b, c], 1⟩ := rfl

/-! Executable vectors. Digit 0 is the frontmost box, assigned ID 1.
Digits 0 through 2 miss and digits 3 through 5 hit. Within each group the
order is normal, full blocker, scroll-only blocker. IDs use single decimal
digits for lengths through five. Zero means no IDs. -/

def decode (n pattern : Nat) : List Box :=
  (List.range n).map fun i =>
    let digit := (pattern / (6 ^ i)) % 6
    let behavior := match digit % 3 with
      | 0 => Behavior.normal
      | 1 => Behavior.block_mouse
      | _ => Behavior.block_mouse_except_scroll
    ⟨i + 1, decide (digit ≥ 3), behavior⟩

def row (n pattern : Nat) : String :=
  let hits := scan (decode n pattern)
  let ids := hits.ids.foldl (fun acc i => 10 * acc + i) 0
  s!"{n},{pattern},{ids},{hits.hover}"

end HitTest

def main : IO Unit := do
  IO.println "length,pattern,ids,hover"
  for n in List.range 6 do
    for pattern in List.range (6 ^ n) do
      IO.println (HitTest.row n pattern)
