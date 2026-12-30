import Std

/-!
Draw-order search in src/bounds_tree.zig.

Rectangles use the signed, totally ordered corner keys of NodeBounds. A
tier's cell function must preserve weak order on those keys. This abstracts
the clamped floating-point decode, truncation and shift in CellRange.from.
We do model the signed bucket mask, both inclusive loops in LocalPages.search,
strict intersection, and the maximum over an arbitrary collection of pages.

The storage invariants below are hypotheses about the index after successful
insertion. The proofs do not verify the Zig compiler, allocation, link updates,
SIMD lane layout or the conversion of a floating-point corner to a cell.
-/

namespace BoundsTree

structure Rect where
  x0 : Int
  y0 : Int
  x1 : Int
  y1 : Int

def Rect.hits (a b : Rect) : Prop :=
  a.x0 < b.x1 ∧ b.x0 < a.x1 ∧ a.y0 < b.y1 ∧ b.y0 < a.y1

instance (a b : Rect) : Decidable (a.hits b) := by
  unfold Rect.hits
  infer_instance

def Rect.contains (a b : Rect) : Prop :=
  a.x0 ≤ b.x0 ∧ b.x1 ≤ a.x1 ∧ a.y0 ≤ b.y0 ∧ b.y1 ≤ a.y1

structure Grid where
  cell : Int → Int
  mono : ∀ {a b}, a ≤ b → cell a ≤ cell b

/-- The geometric guards in LocalPages.offer. A crowded chain can still
spill an eligible rectangle to the ordinary tree. -/
def Grid.eligible (g : Grid) (r : Rect) : Prop :=
  g.cell r.x1 - g.cell r.x0 ≤ 1 ∧ g.cell r.y1 - g.cell r.y0 ≤ 1 ∧
    r.x0 ≤ r.x1 ∧ r.y0 ≤ r.y1

/-- The low five bits implement Euclidean remainder even for negative cells. -/
theorem bucket_mask (x : Int32) :
    (x.toUInt32 &&& 31).toNat = (x.toInt % 32).toNat := by
  rw [UInt32.toNat_and]
  change x.toBitVec.toNat &&& (2 ^ 5 - 1) = _
  rw [Nat.and_two_pow_sub_one_eq_mod]
  conv =>
    lhs
    rw [← BitVec.ofInt_toInt (x := x.toBitVec), BitVec.toNat_ofInt, Int32.toInt_toBitVec]
  omega

/-- Signed inclusive scan. A reversed interval can visit no cells. -/
def axis (lo hi : Int) : List Int :=
  let first := lo - 1
  let last := min (first + 31) hi
  (List.range (last - first + 1).toNat).map fun (i : Nat) => (first + (i : Int)) % 32

/-- If the origin lies beyond the first period, visit its earlier alias.
There is no bound on the width of the query or on the signs of the cells. -/
theorem axis_covered {lo hi origin : Int} (left : lo - 1 ≤ origin) (right : origin ≤ hi) :
    origin % 32 ∈ axis lo hi := by
  apply List.mem_map.mpr
  refine ⟨((origin - (lo - 1)) % 32).toNat, List.mem_range.mpr ?_, ?_⟩ <;> omega

def Grid.columns (g : Grid) (q : Rect) := axis (g.cell q.x0) (g.cell q.x1)
def Grid.rows (g : Grid) (q : Rect) := axis (g.cell q.y0) (g.cell q.y1)

/-- No eligibility, sign, extent or orientation constraint is needed on the
query. Strict overlap becomes a pair of weak inequalities after quantization. -/
theorem origin_covered (g : Grid) {r q : Rect} (fits : g.eligible r) (hit : r.hits q) :
    g.cell r.y0 % 32 ∈ g.rows q ∧ g.cell r.x0 % 32 ∈ g.columns q := by
  obtain ⟨sx, sy, _, _⟩ := fits
  obtain ⟨x₀, x₁, y₀, y₁⟩ := hit
  have hx := g.mono (Int.le_of_lt x₁)
  have hy := g.mono (Int.le_of_lt y₁)
  exact ⟨axis_covered (by omega) (g.mono (Int.le_of_lt y₀)),
         axis_covered (by omega) (g.mono (Int.le_of_lt x₀))⟩

structure Entry where
  rect : Rect
  key : Nat

/-- A scalar oracle over flat paint history. Zero denotes no match. -/
def maxHit (q : Rect) : List Entry → Nat
  | [] => 0
  | e :: rest => max (if e.rect.hits q then e.key else 0) (maxHit q rest)

theorem maxHit_le {q : Rect} {es : List Entry} {k : Nat} :
    maxHit q es ≤ k ↔ ∀ e ∈ es, e.rect.hits q → e.key ≤ k := by
  induction es with
  | nil => simp [maxHit]
  | cons e es ih =>
    by_cases h : e.rect.hits q <;> simp [maxHit, Nat.max_le, ih, h]

theorem maxHit_append (q : Rect) (xs ys : List Entry) :
    maxHit q (xs ++ ys) = max (maxHit q xs) (maxHit q ys) := by
  induction xs with
  | nil => simp [maxHit]
  | cons e es ih => simp only [List.cons_append, maxHit, ih, Nat.max_assoc]

/-- Descending lane order models taking highestSlot of the intersection
mask on a page with ascending keys. Aliases and edge touches must be tested
against the original corners, never the quantized ones. -/
def highestHit (q : Rect) : List Entry → Nat
  | [] => 0
  | e :: rest => if e.rect.hits q then e.key else highestHit q rest

abbrev Sorted (es : List Entry) := es.Pairwise fun e f => f.key ≤ e.key

theorem highestHit_exact (q : Rect) (es : List Entry) (sorted : Sorted es) :
    highestHit q es = maxHit q es := by
  induction es with
  | nil => rfl
  | cons e es ih =>
    obtain ⟨largest, tail⟩ := List.pairwise_cons.mp sorted
    by_cases h : e.rect.hits q
    · have bound : maxHit q es ≤ e.key := maxHit_le.mpr fun x hx _ => largest x hx
      simp only [highestHit, maxHit, ite_eq_left h, Nat.max_eq_left bound]
    · simp [highestHit, maxHit, h, ih tail]

/-- A plan groups pages in traversal order. A ceiling can guard one page,
the rest of a chain, a whole row or a tier. Any conservative ceiling works,
including the global maximum used to terminate a search early. -/
inductive Plan where
  | page (lanes : List Entry)
  | seq (first second : Plan)
  | bound (upper : Nat) (work : Plan)

def Plan.entries : Plan → List Entry
  | .page es => es
  | .seq a b => a.entries ++ b.entries
  | .bound _ p => p.entries

def Plan.Valid : Plan → Prop
  | .page es => Sorted es
  | .seq a b => a.Valid ∧ b.Valid
  | .bound k p => p.Valid ∧ ∀ e ∈ p.entries, e.key ≤ k

def Plan.run (q : Rect) (best : Nat) : Plan → Nat
  | .page es => max best (highestHit q es)
  | .seq a b => b.run q (a.run q best)
  | .bound k p => if k ≤ best then best else p.run q best

theorem Plan.exact (p : Plan) (ok : p.Valid) (q : Rect) (best : Nat) :
    p.run q best = max best (maxHit q p.entries) := by
  induction p generalizing best with
  | page es => simp only [run, entries, highestHit_exact q es ok]
  | seq a b ia ib =>
    obtain ⟨va, vb⟩ := ok
    simp only [run, entries, ib vb, ia va, maxHit_append, Nat.max_assoc]
  | bound k p ih =>
    obtain ⟨vp, ceiling⟩ := ok
    by_cases skip : k ≤ best
    · have h : maxHit q p.entries ≤ best :=
        maxHit_le.mpr fun e mem _ => Nat.le_trans (ceiling e mem) skip
      simp only [run, entries, ite_eq_left skip, Nat.max_eq_left h]
    · simp only [run, entries, ite_eq_right skip, ih vp]

/-- Unroll one loop, retaining the original order of its iterations. -/
def loop (step : Int → Plan) : List Int → Plan
  | [] => .page []
  | i :: is => .seq (step i) (loop step is)

theorem loop_mem (step : Int → Plan) (is : List Int) (e : Entry) :
    e ∈ (loop step is).entries ↔ ∃ i ∈ is, e ∈ (step i).entries := by
  induction is with
  | nil => simp [loop, Plan.entries]
  | cons i is ih => simp [loop, Plan.entries, ih]

theorem loop_valid (step : Int → Plan) (is : List Int) (ok : ∀ i, (step i).Valid) :
    (loop step is).Valid := by
  induction is with
  | nil => exact List.Pairwise.nil
  | cons i is ih => exact ⟨ok i, ih⟩

structure Directory where
  chain : Int → Int → Plan
  rowMax : Int → Nat

/-- Cell aliases and duplicate entries are harmless. Every indexed entry
must occur in its home chain, and no chain may invent an entry. -/
structure Indexed (g : Grid) (d : Directory) (es : List Entry) : Prop where
  fits : ∀ e ∈ es, g.eligible e.rect
  home : ∀ e ∈ es, e ∈ (d.chain (g.cell e.rect.y0 % 32) (g.cell e.rect.x0 % 32)).entries
  stored : ∀ y x e, e ∈ (d.chain y x).entries → e ∈ es
  chains : ∀ y x, (d.chain y x).Valid
  rows : ∀ y x e, e ∈ (d.chain y x).entries → e.key ≤ d.rowMax y

def Directory.search (d : Directory) (g : Grid) (q : Rect) : Plan :=
  loop (fun y => .bound (d.rowMax y) (loop (d.chain y) (g.columns q))) (g.rows q)

variable {g : Grid} {d : Directory} {es : List Entry}

theorem Indexed.valid (h : Indexed g d es) (q : Rect) : (d.search g q).Valid := by
  apply loop_valid
  intro y
  refine ⟨loop_valid (d.chain y) _ (h.chains y), ?_⟩
  intro e mem
  obtain ⟨x, _, found⟩ := (loop_mem _ _ _).mp mem
  exact h.rows y x e found

/-- Equality after narrow-phase refinement. The two directions separate
soundness of lookup from completeness of the truncated, wrapping scan. -/
theorem Indexed.matches (h : Indexed g d es) (q : Rect) (e : Entry) (hit : e.rect.hits q) :
    e ∈ (d.search g q).entries ↔ e ∈ es := by
  unfold Directory.search
  simp only [loop_mem, Plan.entries]
  constructor
  · rintro ⟨y, _, x, _, mem⟩
    exact h.stored y x e mem
  · intro mem
    obtain ⟨row, col⟩ := origin_covered g (h.fits e mem) hit
    exact ⟨_, row, _, col, h.home e mem⟩

theorem Indexed.maximum (h : Indexed g d es) (q : Rect) :
    maxHit q (d.search g q).entries = maxHit q es := by
  apply Nat.le_antisymm
  · apply maxHit_le.mpr
    intro e mem hit
    exact maxHit_le.mp (Nat.le_refl _) e ((h.matches q e hit).mp mem) hit
  · apply maxHit_le.mpr
    intro e mem hit
    exact maxHit_le.mp (Nat.le_refl _) e ((h.matches q e hit).mpr mem) hit

/-- The seed may be a pruning floor or the best result from every other
tier. The fallback can include chain overflows and any ineligible geometry. -/
theorem search_exact (h : Indexed g d es) (spill : Plan) (valid : spill.Valid)
    (q : Rect) (seed : Nat) :
    spill.run q ((d.search g q).run q seed) =
      max seed (maxHit q (es ++ spill.entries)) := by
  rw [spill.exact valid, Plan.exact _ (h.valid q), h.maximum, maxHit_append, Nat.max_assoc]

/-- The order of the local and fallback searches does not affect the key,
even when several entries tie for the maximum. -/
theorem search_reversed (h : Indexed g d es) (spill : Plan) (valid : spill.Valid)
    (q : Rect) (seed : Nat) :
    (d.search g q).run q (spill.run q seed) =
      max seed (maxHit q (es ++ spill.entries)) := by
  rw [Plan.exact _ (h.valid q), spill.exact valid, h.maximum, maxHit_append, Nat.max_assoc,
      Nat.max_comm (maxHit q spill.entries)]

/-- Containment transfers every strict hit, including for inverted and
zero-size corners outside the local directory. -/
theorem Rect.contains_hit {outer inner q : Rect} (cover : outer.contains inner)
    (hit : inner.hits q) : outer.hits q := by
  unfold Rect.contains at cover
  unfold Rect.hits at *
  omega

def Entry.covers (outer inner : Entry) : Prop :=
  outer.rect.contains inner.rect ∧ inner.key ≤ outer.key

/-- A new entry may replace a covered slot. Conversely, an existing
winner can suppress a covered insert. Either operation leaves the maximum
for every future query unchanged, even if the chosen winner is tied. -/
theorem subsumption {outer inner : Entry} {kept : List Entry} (mem : outer ∈ kept)
    (cover : outer.covers inner) (q : Rect) :
    maxHit q (inner :: kept) = maxHit q kept := by
  have hk : inner.rect.hits q → inner.key ≤ maxHit q kept := fun hit =>
    Nat.le_trans cover.2 (maxHit_le.mp (Nat.le_refl _) outer mem (Rect.contains_hit cover.1 hit))
  rw [maxHit]
  apply Nat.max_eq_right
  split
  · exact hk ‹_›
  · exact Nat.zero_le _

/-- This invariant allows any number of skipped or replaced entries,
and any permutation into tiers or pages. -/
structure Represents (kept history : List Entry) : Prop where
  original : ∀ e ∈ kept, e ∈ history
  covered : ∀ e ∈ history, ∃ outer ∈ kept, outer.covers e

theorem Represents.exact {kept history : List Entry} (h : Represents kept history) (q : Rect) :
    maxHit q kept = maxHit q history := by
  apply Nat.le_antisymm
  · apply maxHit_le.mpr
    intro e mem hit
    exact maxHit_le.mp (Nat.le_refl _) e (h.original e mem) hit
  · apply maxHit_le.mpr
    intro e mem hit
    obtain ⟨outer, found, cover⟩ := h.covered e mem
    exact Nat.le_trans cover.2
      (maxHit_le.mp (Nat.le_refl _) outer found (Rect.contains_hit cover.1 hit))

/-- The high bits of a nonzero key carry an order of at least one. -/
theorem winner_range (q : Rect) (history : List Entry) (keys : ∀ e ∈ history, 256 ≤ e.key) :
    maxHit q history = 0 ∨ 256 ≤ maxHit q history := by
  induction history with
  | nil => exact Or.inl rfl
  | cons e es ih =>
    have head := keys e (by simp)
    have tail := ih (fun x hx => keys x (by simp [hx]))
    rw [maxHit]
    split <;> omega

/-- makeKey(1, kind) - 1 is safe even for kind zero. -/
def floorKey (kind limit : Nat) := min (256 + kind - 1) (256 + limit)

def finish (seed result : Nat) := if result = seed then 0 else result

/-- Packed keys use a low kind byte. Return none on draw order overflow. -/
def nextOrder (limit winner : Nat) : Option Nat :=
  let order := if winner = 0 then 1 else
    if limit < winner % 256 then winner / 256 + 1 else winner / 256
  if 4294967295 < order then none else some order

/-- A suppressed hit can neither advance order one nor cover the new
entry with an equal or higher kind at that order. -/
theorem below_floor {kind limit winner : Nat} (byte : limit < 256)
    (hit : 256 ≤ winner) (low : winner ≤ floorKey kind limit) :
    winner / 256 = 1 ∧ winner % 256 ≤ limit ∧ winner % 256 < kind := by
  unfold floorKey at low
  omega

theorem floor_safe {kind limit winner : Nat} (byte : limit < 256)
    (key : winner = 0 ∨ 256 ≤ winner) :
    nextOrder limit (finish (floorKey kind limit) (max (floorKey kind limit) winner)) =
      nextOrder limit winner := by
  by_cases low : winner ≤ floorKey kind limit
  · rw [Nat.max_eq_left low]
    rcases key with zero | hit
    · subst winner
      simp [finish]
    · obtain ⟨one, shared, _⟩ := below_floor byte hit low
      have pos : winner ≠ 0 := by omega
      simp [finish, nextOrder, pos, one, Nat.not_lt.mpr shared]
  · have ne : winner ≠ floorKey kind limit := by omega
    simp [finish, Nat.max_eq_right (Nat.le_of_not_ge low), ne]

/-- End-to-end order equality for an indexed tier searched before its
fallback. The fallback plan may include other tiers. History is the full
paint sequence before any containment optimization. -/
theorem draw_order_exact (h : Indexed g d es) (spill : Plan) (valid : spill.Valid)
    (history : List Entry) (repr : Represents (es ++ spill.entries) history)
    (keys : ∀ e ∈ history, 256 ≤ e.key) (q : Rect) (kind limit : Nat) (byte : limit < 256) :
    let seed := floorKey kind limit
    nextOrder limit (finish seed (spill.run q ((d.search g q).run q seed))) =
      nextOrder limit (maxHit q history) := by
  dsimp only
  rw [search_exact h spill valid, repr.exact]
  exact floor_safe byte (winner_range q history keys)

/-- When the sharing limit is exactly the kind, a second consecutive draw
with the identical rectangle gets the same order. Materializing the second
entry cannot change the result of any subsequent intersection query. A
successful first draw is required, so overflow is never bypassed. -/
theorem repeat_shareable (r : Rect) (history : List Entry) (kind order : Nat)
    (byte : kind < 256) (keys : ∀ e ∈ history, 256 ≤ e.key)
    (first : nextOrder kind (maxHit r history) = some order) :
    let e : Entry := ⟨r, order * 256 + kind⟩
    nextOrder kind (maxHit r (e :: history)) = some order ∧
      ∀ q, maxHit q (e :: e :: history) = maxHit q (e :: history) := by
  dsimp only
  constructor
  · rw [maxHit]
    split
    · have range := winner_range r history keys
      have bound : 1 ≤ order ∧ order ≤ 4294967295 ∧ maxHit r history ≤ order * 256 + kind := by
        by_cases zero : maxHit r history = 0
        · simp [nextOrder, zero] at first
          omega
        · by_cases high : kind < maxHit r history % 256
          · simp only [nextOrder, ite_eq_right zero, ite_eq_left high] at first
            split at first
            · contradiction
            · simp only [Option.some.injEq] at first
              omega
          · simp only [nextOrder, ite_eq_right zero, ite_eq_right high] at first
            split at first
            · contradiction
            · simp only [Option.some.injEq] at first
              omega
      dsimp only
      rw [Nat.max_eq_left bound.2.2]
      have nz : order * 256 + kind ≠ 0 := by omega
      have rem : (order * 256 + kind) % 256 = kind := by omega
      have div : (order * 256 + kind) / 256 = order := by omega
      simp only [nextOrder, ite_eq_right nz, rem, div, ite_eq_right (Nat.lt_irrefl kind),
        ite_eq_right (Nat.not_lt.mpr bound.2.1)]
    · simpa using first
  · intro q
    apply subsumption (outer := ⟨r, order * 256 + kind⟩) (by simp)
    simp [Entry.covers, Rect.contains]

structure Command where
  rect : Rect
  kind : Nat
  limit : Nat

/-- Evaluate a stream of ordering requests. The result contains all assigned
keys, newest first. Failure includes an overflowing draw order. -/
def assign (history : List Entry) : List Command → Option (List Entry)
  | [] => some history
  | c :: cs => do
    let order ← nextOrder c.limit (maxHit c.rect history)
    assign (⟨c.rect, order * 256 + c.kind⟩ :: history) cs

/-- A successfully recorded prefix can be reused across arbitrary edits
of the remaining commands. Equality includes all output keys and failures.
The caller must establish exact prefix equality and reconstruct a faithful
index of the accepted history before evaluating a changed suffix. -/
theorem reuse_prefix (prefixCmds suffix : List Command) (initial cached : List Entry)
    (recorded : assign initial prefixCmds = some cached) :
    assign initial (prefixCmds ++ suffix) = assign cached suffix := by
  induction prefixCmds generalizing initial with
  | nil =>
    simp [assign] at recorded
    simp [recorded]
  | cons c cs ih =>
    cases step : nextOrder c.limit (maxHit c.rect initial) with
    | none => simp [assign, step] at recorded
    | some order =>
      simp [assign, step] at recorded ⊢
      exact ih _ recorded

/-- A packed scene group can skip an entire block when its ceiling is
below the incumbent or its corner envelope misses. The block may contain
arbitrarily ordered lanes, unlike the sorted leaves of the spatial tree. -/
theorem block_prune (q box : Rect) (es : List Entry) (best ceiling : Nat)
    (cover : ∀ e ∈ es, box.contains e.rect ∧ e.key ≤ ceiling) :
    (if ceiling ≤ best ∨ ¬box.hits q then best else max best (maxHit q es)) =
    max best (maxHit q es) := by
  split
  · rename_i skip
    apply (Nat.max_eq_left _).symm
    apply maxHit_le.mpr
    intro e mem hit
    obtain ⟨geom, bound⟩ := cover e mem
    have yes := Rect.contains_hit geom hit
    exact Nat.le_trans bound (skip.resolve_right (fun no => no yes))
  · rfl

/-- Query the upper band first. A winning key at least 257 covers
the entire band of order-one shadows and quads. A synthetic order-one
key at the sharing limit cannot change the order, even on an empty query. -/
theorem bands_order (q : Rect) (upper lower : List Entry) (limit : Nat)
    (byte : limit < 256) (small : ∀ e ∈ lower, e.key ≤ 257)
    (keys : ∀ e ∈ upper ++ lower, 256 ≤ e.key) :
    let best := max (256 + limit) (maxHit q upper)
    nextOrder limit (if best < 257 then max best (maxHit q lower) else best) =
      nextOrder limit (maxHit q (upper ++ lower)) := by
  have low : maxHit q lower ≤ 257 := maxHit_le.mpr fun e mem _ => small e mem
  have bound := winner_range q (upper ++ lower) keys
  rw [maxHit_append] at bound ⊢
  have seed : ∀ k : Nat, k = 0 ∨ 256 ≤ k →
      nextOrder limit (max (256 + limit) k) = nextOrder limit k := by
    intro k range
    by_cases le : k ≤ 256 + limit
    · rw [Nat.max_eq_left le]
      have top : (256 + limit) / 256 = 1 := by omega
      have remainder : (256 + limit) % 256 = limit := by omega
      rcases range with zero | pos
      · subst k
        simp [nextOrder, top, remainder]
      · have one : k / 256 = 1 := by omega
        have below : ¬limit < k % 256 := by omega
        have nz : k ≠ 0 := by omega
        simp [nextOrder, top, remainder, one, below, nz]
    · rw [Nat.max_eq_right (by omega)]
  rw [← seed _ bound]
  dsimp only
  congr 1
  split <;> omega

/-- The tree may merge a leaf into a covering entry with a higher key
when copying final keys. Original entries and coverage suffice. -/
theorem copy_bands (q : Rect) (source target : List Entry)
    (rep : Represents target source) : maxHit q source = maxHit q target :=
  (rep.exact q).symm

/-- Reinsert the final keys directly, grouping the lower band of order-one
shadows and quads separately. No intersection search occurs in this step. -/
def restore (history : List Entry) : List Entry :=
  history.filter (fun e => decide (257 < e.key)) ++
  history.filter (fun e => decide (e.key ≤ 257))

theorem restore_exact (history : List Entry) (q : Rect) :
    maxHit q (restore history) = maxHit q history := by
  have mem : ∀ e : Entry, e ∈ restore history ↔ e ∈ history := by
    intro e
    simp only [restore, List.mem_append, List.mem_filter, decide_eq_true_eq]
    constructor
    · rintro (⟨h, _⟩ | ⟨h, _⟩) <;> exact h
    · intro h
      rcases Nat.lt_or_ge 257 e.key with high | low
      · exact Or.inl ⟨h, high⟩
      · exact Or.inr ⟨h, low⟩
  apply Nat.le_antisymm
  · apply maxHit_le.mpr
    exact fun e h => maxHit_le.mp (Nat.le_refl _) e ((mem e).mp h)
  · apply maxHit_le.mpr
    exact fun e h => maxHit_le.mp (Nat.le_refl _) e ((mem e).mpr h)

/-- Matching maxima suffice even when the histories are stored in
different orders. Every subsequent insertion sees the same winner,
including any step that overflows. -/
theorem assign_ext (a b : List Entry) (agree : ∀ q, maxHit q a = maxHit q b)
    (suffix : List Command) (q : Rect) :
    (assign a suffix).map (maxHit q) = (assign b suffix).map (maxHit q) := by
  induction suffix generalizing a b with
  | nil => simp [assign, agree]
  | cons c cs ih =>
    cases step : nextOrder c.limit (maxHit c.rect b) with
    | none => simp [assign, agree, step]
    | some order =>
      simp only [assign, agree, step]
      apply ih
      intro r
      simp only [maxHit, agree]

/-- Compare a search-free reconstruction followed by arbitrary edits with
a fresh evaluation of the entire command stream. -/
theorem restore_prefix (prefixCmds suffix : List Command) (initial cached : List Entry)
    (recorded : assign initial prefixCmds = some cached) (q : Rect) :
    (assign (restore cached) suffix).map (maxHit q) =
    (assign initial (prefixCmds ++ suffix)).map (maxHit q) := by
  rw [reuse_prefix prefixCmds suffix initial cached recorded]
  exact assign_ext _ _ (restore_exact cached) suffix q

end BoundsTree

open BoundsTree

/-- Emit exact quarter-pixel inputs alongside the order calculated by
the flat-history specification. Exercise signed seams, repeated cells,
both local tiers, hash aliases, wide queries and every kind/limit pair. -/
def main : IO Unit := do
  for frame in [0:16] do
    let mut history : List Entry := []
    for i in [0:256] do
      let stride := 1 + (frame % 4) * 7
      let band := ((i / 32) % 3) * 4096
      let x : Int := if i % 23 == 0 then -8192 else
        Int.ofNat (band + ((i * stride + frame) % 32) * 31) - 512
      let y : Int := Int.ofNat (((i / 7 + frame) % 16) * 47) - 384
      let w : Int := if i % 23 == 0 then 18432 else Int.ofNat ((i * 7 + frame) % 193)
      let h : Int := if i % 19 == 0 then 768 else Int.ofNat ((i * 17 + frame) % 151)
      let rect : Rect := ⟨x, y, x + w, y + h⟩
      let kind := (i + frame) % 9
      let limit := (i / 9 + frame) % 9
      let some order := nextOrder limit (maxHit rect history)
        | throw (IO.userError "unexpected draw-order overflow")
      IO.println s!"{frame},{i},{x},{y},{w},{h},{kind},{limit},{order}"
      history := ⟨rect, order * 256 + kind⟩ :: history
