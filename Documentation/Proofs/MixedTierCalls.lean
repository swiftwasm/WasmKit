import Std

namespace MixedTierCalls

inductive Tier where
  | vm
  | native
  deriving DecidableEq

inductive Location where
  | slot (index : Nat)
  | native (index : Nat)
  deriving DecidableEq

def home : Tier → Nat → Location
  | .vm => .slot
  | .native => .native

abbrev File (Value : Type) := Location → Value
abbrev Layout (n : Nat) := Fin n → Location

def read (file : File Value) (layout : Layout n) : Fin n → Value :=
  fun i => file (layout i)

/-- Simultaneous writes. Values are computed from the pre-write state.
    The layout must be injective for the assignment to define all results. -/
noncomputable def write (file : File Value) (layout : Layout n)
    (values : Fin n → Value) : File Value := by
  classical
  exact fun location =>
    if h : ∃ i, layout i = location then values (Classical.choose h)
    else file location

theorem read_write (file : File Value) (layout : Layout n)
    (values : Fin n → Value)
    (unique : ∀ i j, layout i = layout j → i = j) :
    read (write file layout values) layout = values := by
  funext i
  have existsIndex : ∃ j, layout j = layout i := ⟨i, rfl⟩
  have index : Classical.choose existsIndex = i :=
    unique _ _ (Classical.choose_spec existsIndex)
  simp [read, write, dif_pos existsIndex, index]

theorem write_preserves (file : File Value) (layout : Layout n)
    (values : Fin n → Value) (location : Location)
    (outside : ∀ i, layout i ≠ location) :
    write file layout values location = file location := by
  have absent : ¬ ∃ i, layout i = location := by
    intro ⟨i, hi⟩
    exact outside i hi
  simp [write, dif_neg absent]

structure Entry (Value : Type) (n : Nat) where
  file : File Value
  parameters : Layout n

/-- Reads outside the VM entry use the callee ABI. VM-to-VM may use
    the same incoming slots, and VM-to-native reuses caller sources. -/
noncomputable def enter (caller callee : Tier) (file : File Value)
    (sources : Layout n) (base : Nat) : Entry Value n :=
  let incoming : Layout n := fun i => home callee (base + i.val)
  match caller, callee with
  | .vm, .vm => ⟨file, sources⟩
  | .vm, .native => ⟨file, sources⟩
  | .native, _ => ⟨write file incoming (read file sources), incoming⟩

theorem home_layout_unique (tier : Tier) (base : Nat) (i j : Fin n)
    (eq : home tier (base + i.val) = home tier (base + j.val)) : i = j := by
  apply Fin.ext
  cases tier <;> simp [home] at eq <;> exact eq

theorem enter_parameters (caller callee : Tier) (file : File Value)
    (sources : Layout n) (base : Nat) :
    let entry := enter caller callee file sources base
    read entry.file entry.parameters = read file sources := by
  cases caller <;> cases callee <;> simp only [enter]
  · exact read_write _ _ _ (home_layout_unique .vm base)
  · exact read_write _ _ _ (home_layout_unique .native base)

def update (file : File Value) (change : Location × Value) : File Value :=
  fun location => if location = change.1 then change.2 else file location

/-- A source excluded from the intervening writes is safe to read later. -/
theorem stable_across_writes (file : File Value) (changes : List (Location × Value))
    (source : Location) (untouched : ∀ change ∈ changes, source ≠ change.1) :
    (changes.foldl update file) source = file source := by
  induction changes generalizing file with
  | nil => rfl
  | cons change rest ih =>
    change (rest.foldl update (update file change)) source = file source
    rw [ih (update file change) (fun c hc => untouched c (List.mem_cons_of_mem _ hc))]
    simp [update, untouched change (by simp)]

/-- A lazy read is valid if the source has the same value at its read
    point as it did at entry. Different parameters can read at different points. -/
theorem delayed_reads (original : File Value) (sources : Layout n)
    (atUse : Fin n → File Value)
    (stable : ∀ i, atUse i (sources i) = original (sources i)) :
    (fun i => atUse i (sources i)) = read original sources :=
  funext stable

inductive Outcome (Value Effect Trap : Type) (n : Nat) where
  | returned (effects : List Effect) (results : Fin n → Value)
  | trapped (effects : List Effect) (trap : Trap)

inductive Exit (Value Effect Trap : Type) where
  | resumed (effects : List Effect) (file : File Value)
  | trapped (effects : List Effect) (trap : Trap)

noncomputable def leave (caller : File Value) (destinations : Layout n) :
    Outcome Value Effect Trap n → Exit Value Effect Trap
  | .returned effects results => .resumed effects (write caller destinations results)
  | .trapped effects trap => .trapped effects trap

def observes (caller : File Value) (destinations : Layout n) :
    Outcome Value Effect Trap n → Exit Value Effect Trap → Prop
  | .returned effects results, .resumed actual file =>
      actual = effects ∧ read file destinations = results ∧
      (∀ loc, (∀ i, destinations i ≠ loc) → file loc = caller loc)
  | .trapped effects trap, .trapped actual reason =>
      actual = effects ∧ reason = trap
  | _, _ => False

/-- An entry/return simulation for all four tier pairs. The body
    hypothesis is the backend's obligation, not a theorem about generated code. -/
theorem call_refines (caller callee : Tier) (file : File Value)
    (sources : Layout args) (destinations : Layout results) (base : Nat)
    (budget cost : Nat) (exhaustion : Trap)
    (reference : (Fin args → Value) → Outcome Value Effect Trap results)
    (compiled : Entry Value args → Outcome Value Effect Trap results)
    (unique : ∀ i j, destinations i = destinations j → i = j)
    (body : ∀ entry, compiled entry = reference (read entry.file entry.parameters)) :
    observes file destinations
      (if cost ≤ budget then reference (read file sources) else .trapped [] exhaustion)
      (if cost ≤ budget then leave file destinations (compiled (enter caller callee file sources base))
       else .trapped [] exhaustion) := by
  by_cases fits : cost ≤ budget
  · have argsEq := enter_parameters caller callee file sources base
    simp only [if_pos fits, body, argsEq]
    cases reference (read file sources) with
    | returned effects values =>
      exact ⟨rfl, read_write file destinations values unique,
        fun loc outside => write_preserves file destinations values loc outside⟩
    | trapped effects trap => exact ⟨rfl, rfl⟩
  · simp [fits, observes]

#print axioms call_refines
#print axioms stable_across_writes
#print axioms delayed_reads

end MixedTierCalls
