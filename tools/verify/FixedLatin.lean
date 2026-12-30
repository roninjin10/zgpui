import Std

/-!
The AAT ligature independence check in src/apple_text/fixed_latin.zig.

A machine supplies the decoded word at a state and input, or none for a
failed lookup. The high half is the destination, the low half contains
setComponent (0x8000), dontAdvance (0x4000), performAction (0x2000).
Letters stand for nominal glyphs after class lookup. Terminals false and
true represent end of text and end of line. Both must reset the machine.

The proof covers any finite repertoire, any number of machines and any
length of text. It starts at decoded transitions. Parsing font bytes,
normalization and Core Text metrics are outside the proof. The executable
trace exercises the Zig parser and admission logic with synthetic tables.
-/

namespace FixedLatin

inductive Input where
  | letter (value : Nat)
  | terminal (line : Bool)

abbrev Machine := Nat → Input → Option Nat
abbrev Pair := Nat × Nat

def target (w : Nat) := w / 65536
def flags (w : Nat) := w % 65536
def action (w : Nat) := flags w / 0x2000 % 2 == 1
def again (w : Nat) := flags w / 0x4000 % 2 == 1

def resets (value : Option Nat) := value == some 0 || value == some 0x4000
def ends := [false, true]

def checkLetter (alphabet : List Nat) (m : Machine) (a : Nat) : Bool :=
  match m 0 (.letter a) with
  | none => false
  | some w =>
    m 1 (.letter a) == some w &&
    (w == 0 || (decide (2 ≤ target w) && flags w == 0x8000 &&
      ends.all (fun e => resets (m (target w) (.terminal e))) &&
      alphabet.all (fun b => (m (target w) (.letter b)).isSome)))

def check (alphabet : List Nat) (m : Machine) : Bool :=
  ends.all (fun e => m 0 (.terminal e) == some 0 && m 1 (.terminal e) == some 0) &&
    alphabet.all (checkLetter alphabet m)

def forbidden (alphabet : List Nat) (m : Machine) : List Pair :=
  alphabet.flatMap fun a =>
    match m 0 (.letter a) with
    | none => []
    | some w =>
      if w = 0 then [] else
        (alphabet.filter fun b => !resets (m (target w) (.letter b))).map (a, ·)

/-- The Zig code inserts distinct pairs as it visits each subtable.
Taking their union and checking its size at the end is equivalent because
adding a pair can never reduce the number of distinct pairs. -/
def inspect (alphabet : List Nat) (tables : List Machine) : Option (List Pair) :=
  let pairs := (tables.flatMap (forbidden alphabet)).eraseDups
  if tables.all (check alphabet) && decide (pairs.length ≤ 8) then some pairs else none

/-- Assign bit zero to the first distinct pair, bit one to the next, etc. -/
def mask (p : Pair → Bool) : List Pair → Nat
  | [] => 0
  | x :: xs => 2 * mask p xs + (p x).toNat

theorem mask_bound (p : Pair → Bool) (xs : List Pair) : mask p xs < 2 ^ xs.length := by
  induction xs with
  | nil => simp [mask]
  | cons x xs ih =>
    simp only [mask, List.length_cons, Nat.pow_succ]
    cases p x <;> simp <;> omega

theorem mask_bit (p : Pair → Bool) (x : Pair) (xs : List Pair) (i : Nat) :
    (mask p (x :: xs)).testBit (i + 1) = (mask p xs).testBit i := by
  rw [Nat.testBit_succ, mask]
  have h : (2 * mask p xs + (p x).toNat) / 2 = mask p xs := by
    cases p x <;> simp <;> omega
  rw [h]

theorem low_bit (p : Pair → Bool) (x : Pair) (xs : List Pair) :
    (mask p (x :: xs)).testBit 0 = p x := by
  rw [Nat.testBit_zero, mask]
  cases p x <;> simp <;> omega

theorem mask_and (p q : Pair → Bool) (xs : List Pair) :
    mask p xs &&& mask q xs = mask (fun a => p a && q a) xs := by
  induction xs with
  | nil => simp [mask]
  | cons x xs ih =>
    apply Nat.eq_of_testBit_eq
    intro i
    rw [Nat.testBit_and]
    cases i with
    | zero => simp only [low_bit]
    | succ n => simp only [mask_bit, ← Nat.testBit_and, ih]

def allowed (pairs : List Pair) (a b : Nat) :=
  (mask (fun x => x.1 == a) pairs &&& mask (fun x => x.2 == b) pairs) == 0

theorem allowed_iff (pairs : List Pair) (a b : Nat) :
    allowed pairs a b = true ↔ (a, b) ∉ pairs := by
  unfold allowed
  rw [mask_and, beq_iff_eq]
  induction pairs with
  | nil => simp [mask]
  | cons x xs ih =>
    rcases x with ⟨u, v⟩
    simp [mask, Nat.mul_eq_zero, ih]
    grind

def accepts (alphabet : List Nat) (pairs : List Pair) (prev : Option Nat) : List Nat → Bool
  | [] => true
  | a :: rest =>
    alphabet.contains a && (prev.elim true fun b => allowed pairs b a) &&
      accepts alphabet pairs (some a) rest

variable {alphabet : List Nat} {tables : List Machine} {m : Machine} {pairs : List Pair}

theorem inspect_spec (ok : inspect alphabet tables = some pairs) :
    (∀ t ∈ tables, check alphabet t = true) ∧ pairs.length ≤ 8 ∧
    pairs = (tables.flatMap (forbidden alphabet)).eraseDups := by
  unfold inspect at ok
  simp only at ok
  split at ok
  · rename_i h
    simp only [Bool.and_eq_true, List.all_eq_true, decide_eq_true_eq] at h
    cases Option.some.inj ok
    exact ⟨h.1, h.2, rfl⟩
  · contradiction

theorem byte_mask (ok : inspect alphabet tables = some pairs) (p : Pair → Bool) :
    mask p pairs < 256 := by
  have h := (inspect_spec ok).2.1
  exact Nat.lt_of_lt_of_le (mask_bound p pairs) (Nat.pow_le_pow_right (by decide) h)

theorem start_checked (ok : check alphabet m = true) {a : Nat} (mem : a ∈ alphabet) :
    ∃ w, m 0 (.letter a) = some w ∧ m 1 (.letter a) = some w ∧
      (w = 0 ∨ (2 ≤ target w ∧ flags w = 0x8000 ∧
          ∀ e, resets (m (target w) (.terminal e)) = true)) := by
  have h := List.all_eq_true.mp (Bool.and_eq_true _ _ |>.mp ok).2 a mem
  unfold checkLetter at h
  cases hw : m 0 (.letter a) with
  | none => simp [hw] at h
  | some w =>
    simp only [hw, Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq, decide_eq_true_eq,
      List.all_eq_true] at h
    refine ⟨w, rfl, h.1, ?_⟩
    rcases h.2 with z | ⟨⟨⟨lo, fl⟩, term⟩, _⟩
    · exact Or.inl z
    · exact Or.inr ⟨lo, fl, fun e => term e (by cases e <;> simp [ends])⟩

/-- The previous letter is the only possible source of a remembered
state. A reset without reprocessing can instead leave state zero. -/
def Ready (alphabet : List Nat) (m : Machine) (prev : Option Nat) (state : Nat) : Prop :=
  (state = 0 ∨ state = 1) ∨
  ∃ a w, prev = some a ∧ a ∈ alphabet ∧ m 0 (.letter a) = some w ∧
    w ≠ 0 ∧ state = target w

theorem blocked_reset (ok : inspect alphabet tables = some pairs) (mt : m ∈ tables)
    {a b w : Nat} (ha : a ∈ alphabet) (hb : b ∈ alphabet)
    (look : m 0 (.letter a) = some w) (saved : w ≠ 0) (pass : allowed pairs a b = true) :
    resets (m (target w) (.letter b)) = true := by
  by_cases h : resets (m (target w) (.letter b)) = true
  · exact h
  · exfalso
    apply (allowed_iff _ _ _).mp pass
    rw [(inspect_spec ok).2.2, List.mem_eraseDups]
    apply List.mem_flatMap.mpr
    refine ⟨m, mt, List.mem_flatMap.mpr ⟨a, ha, ?_⟩⟩
    simp [look, saved, hb, h]

theorem initial_terminal (ok : check alphabet m = true) (e : Bool) {s : Nat}
    (initial : s = 0 ∨ s = 1) : m s (.terminal e) = some 0 := by
  have h := List.all_eq_true.mp (Bool.and_eq_true _ _ |>.mp ok).1 e
    (by cases e <;> simp [ends])
  simp only [Bool.and_eq_true, beq_iff_eq] at h
  rcases initial with rfl | rfl
  · exact h.1
  · exact h.2

theorem terminal_reset (ok : check alphabet m = true) (e : Bool) {s prev}
    (ready : Ready alphabet m prev s) : resets (m s (.terminal e)) = true := by
  rcases ready with init | ⟨a, w, _, ha, look, saved, rfl⟩
  · rw [initial_terminal ok e init]
    decide
  · obtain ⟨v, hv, _, facts⟩ := start_checked ok ha
    have same : v = w := Option.some.inj (hv.symm.trans look)
    subst v
    exact (facts.resolve_left saved).2.2 e

def advances (alphabet : List Nat) (m : Machine) (s a : Nat) : Prop :=
  ∃ w, m s (.letter a) = some w ∧ action w = false ∧ again w = false ∧
    Ready alphabet m (some a) (target w)

theorem initial_letter (ok : check alphabet m = true) {s a : Nat} (ha : a ∈ alphabet)
    (initial : s = 0 ∨ s = 1) : advances alphabet m s a := by
  obtain ⟨w, zero, one, facts⟩ := start_checked ok ha
  refine ⟨w, by rcases initial with rfl | rfl; exact zero; exact one, ?_⟩
  by_cases hw : w = 0
  · subst w
    exact ⟨rfl, rfl, Or.inl (Or.inl rfl)⟩
  · have fl := (facts.resolve_left hw).2.1
    exact ⟨by simp [action, fl], by simp [again, fl], Or.inr ⟨a, w, rfl, ha, zero, hw, rfl⟩⟩

/-- A raw lookup either consumes this letter without an action or requests
a single retry in state zero. Only the latter must inspect the letter again. -/
theorem letter_step (ok : inspect alphabet tables = some pairs) (mt : m ∈ tables)
    {prev s a} (ready : Ready alphabet m prev s) (ha : a ∈ alphabet)
    (pass : (prev.elim true fun b => allowed pairs b a) = true) :
    advances alphabet m s a ∨ m s (.letter a) = some 0x4000 := by
  rcases ready with init | ⟨b, w, rfl, hb, look, saved, rfl⟩
  · exact Or.inl (initial_letter ((inspect_spec ok).1 m mt) ha init)
  · have h := blocked_reset ok mt hb ha look saved pass
    simp only [resets, Bool.or_eq_true, beq_iff_eq] at h
    rcases h with z | retry
    · exact Or.inl ⟨0, z, rfl, rfl, Or.inl (Or.inl rfl)⟩
    · exact Or.inr retry

/-- Raw interpreter independent of the recognizer. Missing transitions,
running out of fuel, reaching a substitution and a nonzero final state
all return false. A dontAdvance transition retains the current input. -/
def run (m : Machine) : Nat → Nat → List Input → Bool
  | _, s, [] => s == 0
  | 0, _, _ :: _ => false
  | fuel + 1, s, token :: rest =>
    match m s token with
    | none => false
    | some w => !action w &&
        run m fuel (target w) (if again w then token :: rest else rest)

def stream (xs : List Nat) (line : Bool) := xs.map Input.letter ++ [.terminal line]

theorem safe_from (ok : inspect alphabet tables = some pairs) (mt : m ∈ tables)
    (xs : List Nat) (line : Bool) {prev s fuel} (ready : Ready alphabet m prev s)
    (pass : accepts alphabet pairs prev xs = true) (enough : 2 * (xs.length + 1) ≤ fuel) :
    run m fuel s (stream xs line) = true := by
  have checked := (inspect_spec ok).1 m mt
  induction xs generalizing prev s fuel with
  | nil =>
    have term := terminal_reset checked line ready
    simp only [resets, Bool.or_eq_true, beq_iff_eq] at term
    cases fuel with
    | zero => simp at enough
    | succ k =>
      cases k with
      | zero => simp at enough
      | succ n =>
        rcases term with h | h
        · simp [stream, run, h, action, flags, again, target]
        · have e := initial_terminal checked line (s := 0) (Or.inl rfl)
          simp [stream, run, h, action, flags, again, target, e]
  | cons a xs ih =>
    simp only [accepts, Bool.and_eq_true, List.contains_iff_mem] at pass
    have ha := pass.1.1
    simp only [List.length_cons] at enough
    cases fuel with
    | zero => omega
    | succ k =>
      cases k with
      | zero => omega
      | succ n =>
        rcases letter_step ok mt ready ha pass.1.2 with ⟨w, hw, clear, consume, next⟩ | retry
        · simp only [stream, List.map_cons, List.cons_append, run, hw, clear, consume,
            Bool.not_false, Bool.true_and, Bool.false_eq_true, ↓reduceIte]
          exact ih next pass.2 (by omega)
        · obtain ⟨w, hw, clear, consume, next⟩ := initial_letter checked ha (s := 0) (Or.inl rfl)
          have retryClear : action 0x4000 = false := rfl
          have retryAgain : again 0x4000 = true := rfl
          have retryTarget : target 0x4000 = 0 := rfl
          simp only [stream, List.map_cons, List.cons_append, run, retry, retryClear,
            retryAgain, retryTarget, hw, clear, consume, Bool.not_false, Bool.true_and,
            Bool.false_eq_true, ↓reduceIte]
          exact ih next pass.2 (by omega)

/-- Every certified subtable finishes, without any substitution, within
two lookups per letter and two more for either terminal. -/
theorem no_substitution (ok : inspect alphabet tables = some pairs) (mt : m ∈ tables)
    (xs : List Nat) (pass : accepts alphabet pairs none xs = true)
    (line : Bool) {s : Nat} (initial : s = 0 ∨ s = 1) :
    run m (2 * (xs.length + 1)) s (stream xs line) = true :=
  safe_from ok mt xs line (Or.inl initial) pass (Nat.le_refl _)

/-! Executable correspondence trace. A row contains its index, the number
of blocked pairs (9 means rejection), the three admission bitsets, then two
5-by-7 row-major transition matrices. 0xffffffff encodes a missing entry.
A, B and C use classes 4 through 6. D exercises the default class 1. -/

abbrev Matrix := Nat → Nat → Nat

def decoded (table : Matrix) : Machine := fun s input =>
  let col := match input with
    | .letter a => if a < 3 then a + 4 else 1
    | .terminal line => if line then 3 else 0
  let w := table s col
  if s ≥ 5 || w == 0xffffffff then none else some w

def normal (s c : Nat) : Nat :=
  if s < 2 then
    if c < 4 then 0 else (c - 2) * 65536 + 0x8000
  else if c == 0 then 0 else 0x4000

/-- Exhaust the four choices for AA, AB, BA and BB. Each may reset,
retry, perform an action or retain longer context. The second table
overlaps one pair and adds an independent restriction. -/
def matrix (index side : Nat) : Matrix := fun s c =>
  let base := normal s c
  if index < 256 then
    if side == 1 then
      if (s == 2 || s == 4) && c == 5 then 0x2000 else base
    else if (s == 2 || s == 3) && (c == 4 || c == 5) then
      match index / (4 ^ (2 * (s - 2) + (c - 4))) % 4 with
      | 0 => 0
      | 1 => 0x4000
      | 2 => 0xa000
      | _ => 0x48000
    else base
  else
    -- Saturation, duplicate pairs, initial-state disagreement, malformed
    -- entries, terminal actions and a retry followed by another prefix.
    let mode := index - 256
    if mode ≤ 2 then
      if s < 2 || c < 4 then base else
        if s == 4 && c == 6 && (mode == 0 || (mode == 2 && side == 0)) then base
        else 0xa000
    else if side == 0 then base
    else match mode with
      | 3 => if s == 0 && c == 0 then 0x2000 else base
      | 4 => if s == 1 && c == 3 then 0x4000 else base
      | 5 => if s == 2 && c == 0 then 0xa000 else base
      | 6 => if s == 3 && c == 3 then 0x30000 else base
      | 7 => if s == 1 && c == 4 then 0 else base
      | 8 => if s < 2 && c == 5 then 0x18000 else base
      | 9 => if s < 2 && c == 4 then 0x4000 else base
      | 10 => if s < 2 && c == 6 then 0x2a000 else base
      | 11 => if s == 0 && c == 4 then 0xffffffff else base
      | 12 => if s == 2 && c == 1 then 0xffffffff else base
      | 13 => if s < 2 && c == 4 then 0x58000 else base
      | 14 => if s ≥ 2 then 0x4000 else base
      | _ => 0

def letters := [0, 1, 2, 3]

def bitset (blocked : List Pair) (length : Nat) : Nat :=
  (List.range (4 ^ length)).foldl (fun bits pattern =>
    let text := (List.range length).map fun i => pattern / (4 ^ i) % 4
    if accepts letters blocked none text then bits + 2 ^ pattern else bits) 0

def row (index : Nat) : String :=
  let raw := [matrix index 0, matrix index 1]
  let expected := match inspect letters (raw.map decoded) with
    | none => [9, 0, 0, 0]
    | some pairs => pairs.length :: [1, 2, 3].map (bitset pairs)
  let values := raw.flatMap fun t => (List.range 35).map fun i => t (i / 7) (i % 7)
  String.intercalate "," ((index :: (expected ++ values)).map toString)

end FixedLatin

def main : IO Unit := do
  for i in List.range 272 do
    IO.println (FixedLatin.row i)
