import Std

/-!
The free list is ordered from the next slot to be allocated to the last.
A callback sees the completed retirement. This models successful operations
on a fixed pool of already issued IDs, with no generation wraparound.
It abstracts the storage of listener closures and the traversal stack.
-/

namespace Dispatch

structure Pool where
  free : List Nat
  generation : Nat → Nat

def retire (s : Pool) (id : Nat) : Pool :=
  if id ∈ s.free then s else {s with free := id :: s.free}

def acquire (s : Pool) : Pool :=
  match s.free with
  | [] => s
  | i :: rest => ⟨rest, fun j => s.generation j + if j = i then 1 else 0⟩

inductive Event where
  | release (i : Nat)
  | allocate
  | recursive (i : Nat)
  | recycle (i : Nat)

def step (s : Pool) : Event → Pool
  | .release i => retire s i
  | .allocate => acquire s
  | .recursive i => retire (retire s i) i
  | .recycle i => if i ∈ s.free then s else acquire (retire s i)

theorem recursive_once (s : Pool) (i : Nat) :
    step s (.recursive i) = retire s i := by
  by_cases h : i ∈ s.free <;> simp [step, retire, h]

theorem recycle_live (s : Pool) (i : Nat) (live : i ∉ s.free) :
    (step s (.recycle i)).free = s.free ∧
    (∀ j, (step s (.recycle i)).generation j =
        s.generation j + if j = i then 1 else 0) := by
  simp [step, retire, acquire, live]

theorem retire_unique (s : Pool) (i : Nat) (ok : s.free.Nodup) :
    (retire s i).free.Nodup := by
  by_cases h : i ∈ s.free <;> simp [retire, h, ok]

theorem step_unique (s : Pool) (e : Event) (ok : s.free.Nodup) :
    (step s e).free.Nodup := by
  cases e with
  | release i => exact retire_unique s i ok
  | recursive i =>
    rw [recursive_once]
    exact retire_unique s i ok
  | recycle i =>
    by_cases h : i ∈ s.free
    · simpa [step, h] using ok
    · rw [(recycle_live s i h).1]
      exact ok
  | allocate =>
    cases h : s.free with
    | nil => simp [step, acquire, h]
    | cons i rest =>
      rw [h, List.nodup_cons] at ok
      simpa [step, acquire, h] using ok.2

theorem trace_unique (events : List Event) (s : Pool) (ok : s.free.Nodup) :
    (events.foldl step s).free.Nodup := by
  induction events generalizing s with
  | nil => exact ok
  | cons e es ih => exact ih (step s e) (step_unique s e ok)

def decode : Nat → Event
  | 0 => .release 0
  | 1 => .release 1
  | 2 => .allocate
  | 3 => .recursive 0
  | 4 => .recycle 1
  | _ => .recursive 1

def run (length pattern : Nat) : Pool := Id.run do
  let mut s : Pool := ⟨[], fun _ => 0⟩
  let mut digits := pattern
  for _ in [:length] do
    s := step s (decode (digits % 6))
    digits := digits / 6
  return s

end Dispatch

def main : IO Unit := do
  for length in [:6] do
    for pattern in [:6^length] do
      let s := Dispatch.run length pattern
      let code := s.free.foldr (fun i acc => i + 1 + 9 * acc) 0
      IO.println s!"{length},{pattern},{code},{s.generation 0},{s.generation 1}"
