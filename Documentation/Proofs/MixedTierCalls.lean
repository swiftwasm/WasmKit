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

namespace Continuations

/-- Body segments are abstract. A call carries its selected target and a
    segment for the suspended caller. Both observe the same physical slot
    file, with the callee's locations interpreted by its own body. -/
inductive Segment (Value Effect Trap : Type) (arity : Nat) where
  | call (target resumeTarget cost : Nat) (arguments : Layout arity)
      (destinations : Layout arity)
      (body : (Fin arity → Value) → Segment Value Effect Trap arity)
      (resume : Segment Value Effect Trap arity)
  | emit (effect : Effect) (next : Segment Value Effect Trap arity)
  | result (values : File Value → Fin arity → Value)
  | trap (reason : Trap)

structure Frame (Value Effect Trap : Type) (arity : Nat) where
  resumeTarget : Nat
  callerFile : File Value
  destinations : Layout arity
  resume : Segment Value Effect Trap arity
  budget : Nat

inductive State (Value Effect Trap : Type) (arity : Nat) where
  | running (body : Segment Value Effect Trap arity) (file : File Value)
      (stack : List (Frame Value Effect Trap arity)) (budget : Nat)
  | finished (results : Fin arity → Value)
  | trapped (reason : Trap) (stack : List (Frame Value Effect Trap arity))

inductive Transfer where
  | enter (target : Nat)
  | resume (target : Nat)
  deriving DecidableEq

/-- Reference semantics for a body segment. The continuation owns the
    preserved caller file and the budget restored on return. A trap keeps
    the active frame chain for observation and has no successor. -/
noncomputable def step (exhausted : Trap) :
    State Value Effect Trap arity → Option (Option Effect × State Value Effect Trap arity)
  | .running (.call _ resumeTarget cost args dest body resume) file stack budget =>
      if cost ≤ budget then
        some (none, .running (body (read file args)) file
          (⟨resumeTarget, file, dest, resume, budget⟩ :: stack) (budget - cost))
      else some (none, .trapped exhausted stack)
  | .running (.emit effect next) file stack budget =>
      some (some effect, .running next file stack budget)
  | .running (.result values) file [] _ => some (none, .finished (values file))
  | .running (.result values) file (frame :: stack) _ =>
      some (none, .running frame.resume
        (write frame.callerFile frame.destinations (values file)) stack frame.budget)
  | .running (.trap reason) _ stack _ => some (none, .trapped reason stack)
  | _ => none

/-- The selected entry uses the already-populated slot file. Returning to
    a caller uses the one continuation on top of the frame chain. -/
noncomputable def linkedStep (exhausted : Trap) :
    State Value Effect Trap arity →
      Option ((Option Transfer × Option Effect) × State Value Effect Trap arity)
  | .running (.call target resumeTarget cost args dest body resume) file stack budget =>
      if cost ≤ budget then
        let continuation := Frame.mk resumeTarget file dest resume budget
        some ((some (.enter target), none), .running (body (read file args)) file
          (continuation :: stack) (budget - cost))
      else some ((none, none), .trapped exhausted stack)
  | .running (.emit effect next) file stack budget =>
      some ((none, some effect), .running next file stack budget)
  | .running (.result values) file (frame :: stack) _ =>
      let file' := write frame.callerFile frame.destinations (values file)
      some ((some (.resume frame.resumeTarget), none),
        .running frame.resume file' stack frame.budget)
  | .running (.result values) file [] _ =>
      some ((none, none), .finished (values file))
  | .running (.trap reason) _ stack _ => some ((none, none), .trapped reason stack)
  | _ => none

theorem linked_step_refines (exhausted : Trap) (state : State Value Effect Trap arity) :
    ((linkedStep exhausted state).map fun ((_, effect), next) => (effect, next)) =
      step exhausted state := by
  cases state with
  | finished => rfl
  | trapped => rfl
  | running body file stack budget =>
    cases body with
    | call target resumeTarget cost args dest body resume =>
      by_cases fits : cost ≤ budget <;> simp [linkedStep, step, fits]
    | emit => rfl
    | result => cases stack <;> rfl
    | trap => rfl

def run (next : Machine → Option (Event × Machine)) :
    Nat → Machine → List Event × Machine
  | 0, state => ([], state)
  | fuel + 1, state =>
      match next state with
      | none => ([], state)
      | some (event, state') =>
          let (events, final) := run next fuel state'
          (event :: events, final)

/-- Erasing target transfers of any finite linked execution gives the
    reference effect steps and the same final state, including a trap's
    frame chain. This applies with an arbitrary stack and nested bodies. -/
theorem linked_run_refines (exhausted : Trap) (fuel : Nat)
    (state : State Value Effect Trap arity) :
    let linked := run (linkedStep exhausted) fuel state
    (linked.1.map Prod.snd, linked.2) = run (step exhausted) fuel state := by
  induction fuel generalizing state with
  | zero => rfl
  | succ fuel ih =>
    have stepEq := linked_step_refines exhausted state
    cases h : linkedStep exhausted state with
    | none =>
      simp only [h, Option.map_none] at stepEq
      simp [run, h, ← stepEq]
    | some event =>
      obtain ⟨⟨target, effect⟩, next⟩ := event
      simp only [h, Option.map_some] at stepEq
      have trace := congrArg Prod.fst (ih next)
      have final := congrArg Prod.snd (ih next)
      simp only [run, h, ← stepEq, List.map_cons]
      exact Prod.ext (congrArg (effect :: ·) trace) final

theorem call_uses_existing_slots (target resumeTarget cost budget : Nat)
    (args dest : Layout arity) (file : File Value) (stack : List (Frame Value Effect Trap arity))
    (body : (Fin arity → Value) → Segment Value Effect Trap arity)
    (resume : Segment Value Effect Trap arity) (exhausted : Trap) (fits : cost ≤ budget) :
    linkedStep exhausted (.running (.call target resumeTarget cost args dest body resume)
      file stack budget) =
      some ((some (.enter target), none), .running (body (read file args)) file
        (⟨resumeTarget, file, dest, resume, budget⟩ :: stack) (budget - cost)) := by
  simp [linkedStep, fits]

theorem exhausted_call (target resumeTarget cost budget : Nat)
    (args dest : Layout arity) (file : File Value) (stack : List (Frame Value Effect Trap arity))
    (body : (Fin arity → Value) → Segment Value Effect Trap arity)
    (resume : Segment Value Effect Trap arity) (exhausted : Trap) (full : ¬ cost ≤ budget) :
    linkedStep exhausted (.running (.call target resumeTarget cost args dest body resume)
      file stack budget) = some ((none, none), .trapped exhausted stack) := by
  simp [linkedStep, full]

theorem return_uses_one_continuation (exhausted : Trap)
    (values : File Value → Fin arity → Value) (file : File Value)
    (frame : Frame Value Effect Trap arity) (stack : List (Frame Value Effect Trap arity))
    (budget : Nat) :
    linkedStep exhausted (.running (.result values) file (frame :: stack) budget) =
      some ((some (.resume frame.resumeTarget), none), .running frame.resume
        (write frame.callerFile frame.destinations (values file)) stack frame.budget) := rfl

theorem trap_does_not_resume (exhausted reason : Trap)
    (stack : List (Frame Value Effect Trap arity)) :
    run (linkedStep exhausted) fuel (.trapped reason stack) = ([], .trapped reason stack) := by
  cases fuel <;> rfl

#print axioms linked_run_refines
#print axioms call_uses_existing_slots
#print axioms return_uses_one_continuation

end Continuations

namespace BoundLiterals

inductive Literal where
  | i32 (bits : BitVec 32)
  | i64 (bits : BitVec 64)

inductive Instruction (Operation : Type) where
  | operation (op : Operation)
  | literal (value : Literal)

inductive Shape (Operation : Type) where
  | operation (op : Operation)
  | i32
  | i64

def shape : Instruction Operation → Shape Operation
  | .operation op => .operation op
  | .literal (.i32 _) => .i32
  | .literal (.i64 _) => .i64

def literal : Instruction Operation → Option Literal
  | .operation _ => none
  | .literal value => some value

def link : List (Shape Operation) → List Literal → Option (List (Instruction Operation))
  | [], [] => some []
  | .operation op :: rest, values => (link rest values).map (.operation op :: ·)
  | .i32 :: rest, .i32 bits :: values => (link rest values).map (.literal (.i32 bits) :: ·)
  | .i64 :: rest, .i64 bits :: values => (link rest values).map (.literal (.i64 bits) :: ·)
  | _, _ => none

theorem reconstruct (body : List (Instruction Operation)) :
    link (body.map shape) (body.filterMap literal) = some body := by
  induction body with
  | nil => rfl
  | cons instruction rest ih =>
    cases instruction with
    | operation op => simp [shape, literal, link, ih]
    | literal value => cases value <;> simp [shape, literal, link, ih]

theorem linked_donor_uses_guest_instructions (donor guest : List (Instruction Operation))
    (sameShape : donor.map shape = guest.map shape) :
    link (donor.map shape) (guest.filterMap literal) = some guest := by
  rw [sameShape]
  exact reconstruct guest

theorem rebase_parameter_slot (base frameOffset slot : Nat) :
    (base + frameOffset - frameOffset) + slot = base + slot := by
  simp

end BoundLiterals

namespace LinkedFrameImage

def copyWidth (bytes : Nat) : Nat :=
  if 64 ≤ bytes then 64 else if 32 ≤ bytes then 32 else if 16 ≤ bytes then 16 else 8

/-- The C fast path copies a fixed-size prefix and suffix. An eight-byte
    image uses a single copy because those ranges coincide. -/
def touched (bytes offset : Nat) : Prop :=
  bytes ≠ 0 ∧
    (offset < copyWidth bytes ∨
      bytes - copyWidth bytes ≤ offset ∧ offset < bytes)

theorem touched_exactly_image (bytes offset : Nat)
    (small : bytes ≤ 128) (slots : bytes % 8 = 0) :
    touched bytes offset ↔ offset < bytes := by
  unfold touched copyWidth
  split
  · omega
  · split
    · omega
    · split <;> omega

open Classical in
/-- Both copies use the same source offset as the destination offset in
    the image. The VM frame and source image are separate buffers. -/
theorem copies_equal_frame_initialization
    (image previous : Nat → Value) (bytes offset : Nat)
    (small : bytes ≤ 128) (slots : bytes % 8 = 0) :
    (if touched bytes offset then image offset else previous offset) =
      (if offset < bytes then image offset else previous offset) := by
  simp only [touched_exactly_image bytes offset small slots]

open Classical in
/-- An exact-size zero fill refines the ordinary image copy when the linker
    has checked every source byte of that image. -/
theorem zero_fill_equal_frame_initialization
    (image previous : Nat → UInt8) (bytes offset : Nat)
    (small : bytes ≤ 128) (slots : bytes % 8 = 0)
    (allZero : ∀ i < bytes, image i = 0) :
    (if touched bytes offset then image offset else previous offset) =
      (if offset < bytes then 0 else previous offset) := by
  rw [copies_equal_frame_initialization image previous bytes offset small slots]
  by_cases inside : offset < bytes
  · simp [inside, allZero offset inside]
  · simp [inside]

end LinkedFrameImage

namespace TypedExit

/-- An open typed call leaves the callee's parameter area at `boundary`.
    A suspended caller may restore its locals and live value-stack prefix
    below that address. Callee parameters occupy the outgoing argument area
    and must not be overwritten when the caller unwinds. -/
structure CallerSpill (Value : Type) (boundary : Nat) where
  count : Nat
  slots : Layout count
  values : Fin count → Value
  unique : ∀ i j, slots i = slots j → i = j
  below : ∀ i, ∃ offset < boundary, slots i = .slot offset

noncomputable def CallerSpill.restore (spill : CallerSpill Value boundary)
    (file : File Value) : File Value :=
  write file spill.slots spill.values

theorem restore_caller (spill : CallerSpill Value boundary) (file : File Value) :
    read (spill.restore file) spill.slots = spill.values :=
  read_write file spill.slots spill.values spill.unique

theorem restore_preserves_callee (spill : CallerSpill Value boundary)
    (file : File Value) (offset : Nat) (callee : boundary ≤ offset) :
    spill.restore file (.slot offset) = file (.slot offset) := by
  apply write_preserves
  intro i eq
  obtain ⟨written, before, slot⟩ := spill.below i
  have same : written = offset := Location.slot.inj (slot.symm.trans eq)
  omega

/-- Unwind the native call chain without unwinding the guest frames. Every
    caller whose spills are below the pending VM frame can materialize them
    before dispatching to that frame with its frame image intact. -/
theorem unwind_preserves_callee (spills : List (CallerSpill Value boundary))
    (file : File Value) (offset : Nat) (callee : boundary ≤ offset) :
    (spills.foldl (fun state spill => spill.restore state) file) (.slot offset) =
      file (.slot offset) := by
  induction spills generalizing file with
  | nil => rfl
  | cons spill rest ih =>
    change (rest.foldl (fun state spill => spill.restore state) (spill.restore file)) (.slot offset) =
      file (.slot offset)
    rw [ih (spill.restore file), restore_preserves_callee spill file offset callee]

/-- Applying the same writes to two files preserves agreement at a slot
    where the files already agree. -/
private theorem updates_preserve_agreement
    (changes : List (Location × Value)) (before other : File Value)
    (location : Location) (agree : before location = other location) :
    (changes.foldl update before) location = (changes.foldl update other) location := by
  induction changes generalizing before other with
  | nil => exact agree
  | cons change rest ih =>
    apply ih (update before change) (update other change)
    simp [update, agree]

/-- Header stores can be deferred until an exit when the typed body writes
    no header slots. Reads of those slots must also be excluded by the
    emitter before discarding the eager stores on the successful path. -/
theorem restore_deferred_header (file : File Value) (header : Layout n)
    (values : Fin n → Value) (changes : List (Location × Value))
    (disjoint : ∀ change ∈ changes, ∀ i, header i ≠ change.1) :
    write (changes.foldl update file) header values =
      changes.foldl update (write file header values) := by
  funext location
  by_cases included : ∃ i, header i = location
  · obtain ⟨i, hi⟩ := included
    have untouched : ∀ change ∈ changes, location ≠ change.1 := by
      intro change member
      rw [← hi]
      exact disjoint change member i
    rw [stable_across_writes (write file header values) changes location untouched]
    simp [write, dif_pos (show ∃ i, header i = location from ⟨i, hi⟩)]
  · have agree : file location = write file header values location := by
      simp [write, dif_neg included]
    simp only [write, dif_neg included]
    exact updates_preserve_agreement changes file (write file header values) location agree

end TypedExit

namespace MemoryRanges

/-- Narrowing a copy again preserves the Wasm address bits. -/
theorem narrowCopy (value : Nat) :
    (value % (2 ^ 32)) % (2 ^ 32) = value % (2 ^ 32) :=
  Nat.mod_mod _ _

/-- The C emitter computes a scalar wasm32 endpoint in a uint64_t. -/
theorem endpointFits (base offset width : Nat)
    (baseFits : base < 2 ^ 32) (offsetFits : offset < 2 ^ 32) (widthFits : width ≤ 8) :
    base + offset + width < 2 ^ 64 := by
  omega

/-- A successful check for the same address bits and memory bound covers a
    later access whose offset plus width is no greater. The caller supplies
    the facts that the earlier check ran and the address and bound agree. -/
theorem reuseBound {base laterBase checkedEnd laterEnd bytes laterBytes : Nat}
    (sameBase : laterBase = base) (sameBound : laterBytes = bytes)
    (covered : laterEnd ≤ checkedEnd) (checked : base + checkedEnd ≤ bytes) :
    laterBase + laterEnd ≤ laterBytes := by
  subst laterBase
  subst laterBytes
  exact Nat.le_trans (Nat.add_le_add_left covered base) checked

/-- A wasm32 load whose offset and width fit in the trailing guard has its
    full byte range inside the reservation, even at the largest index. -/
theorem loadFitsGuardedReservation
    (index offset width guardBytes reservedBytes : Nat)
    (indexFits : index < 2 ^ 32)
    (offsetAndWidthFit : offset + width ≤ guardBytes)
    (reservationFits : 2 ^ 32 + guardBytes ≤ reservedBytes) :
    index + offset + width ≤ reservedBytes := by
  omega

/-- Inside the reservation, a nonempty load touches a guard byte exactly
    when the explicit endpoint check would reject it. This models accessible
    committed bytes followed by inaccessible pages. -/
theorem guardedLoadFaultIff
    (address width committed reserved : Nat)
    (nonempty : 0 < width) (inReservation : address + width ≤ reserved) :
    (∃ byte, address ≤ byte ∧ byte < address + width ∧ committed ≤ byte ∧ byte < reserved) ↔
      committed < address + width := by
  constructor
  · rintro ⟨byte, _, beforeEnd, inGuard, _⟩
    omega
  · intro pastEnd
    refine ⟨address + width - 1, ?_, ?_, ?_, ?_⟩ <;> omega

/-- Within an effect-free group of scalar loads sharing an address base,
    one check at the largest endpoint succeeds exactly when every original
    check succeeds. The largest offset plus width must occur in the group. -/
theorem batchBoundsIff
    (base committed maxEnd : Nat) (ends : List Nat)
    (containsMax : maxEnd ∈ ends)
    (isMax : ∀ endpoint ∈ ends, endpoint ≤ maxEnd) :
    base + maxEnd ≤ committed ↔
      ∀ endpoint ∈ ends, base + endpoint ≤ committed := by
  constructor
  · intro checked endpoint member
    exact Nat.le_trans (Nat.add_le_add_left (isMax endpoint member) base) checked
  · intro checked
    exact checked maxEnd containsMax

end MemoryRanges

namespace DispatchHead

inductive Target
  | cached (entry : Nat)
  | resolver

def resolve (current : Nat) : Target → Nat
  | .cached entry => entry
  | .resolver => current

/-- A cached dispatch agrees with a late read when the published entry head
    is stable. With no stable head, the resolver reads the current head. -/
theorem resolveAgrees (current : Nat) (target : Target)
    (stable : ∀ entry, target = .cached entry → entry = current) :
    resolve current target = current := by
  cases target with
  | resolver => rfl
  | cached entry => exact stable entry rfl

/-- Storing a relocation in the upper half preserves the low stack bound. -/
theorem stackBoundPreserved (upper bound : Nat) (fits : bound < 2 ^ 32) :
    (upper * 2 ^ 32 + bound) % (2 ^ 32) = bound := by
  omega

theorem relativeHead (resolver entry : Int) :
    resolver + (entry - resolver) = entry := by omega

end DispatchHead

namespace IndirectCache

def key (typeID selector : Nat) : Nat := typeID * 2 ^ 32 + selector

/-- The hash table may alias selectors, but equality of the full cached
    key implies equality of both the Wasm selector and type ID. -/
theorem keyMatches
    {typeID cachedType selector cachedSelector : Nat}
    (selectorFits : selector < 2 ^ 32) (cachedFits : cachedSelector < 2 ^ 32)
    (same : key typeID selector = key cachedType cachedSelector) :
    selector = cachedSelector ∧ typeID = cachedType := by
  unfold key at same
  omega

structure Frame where
  stack : Nat
  resume : Nat
  caller : Nat
  deriving DecidableEq

def cachedFrame (handlerOperands stack arguments frameOffset : Nat) : Frame :=
  ⟨stack + arguments + frameOffset, handlerOperands + 2, stack⟩

def inlinedFrame (siteOperands stack arguments frameOffset : Nat) : Frame :=
  ⟨stack + arguments + frameOffset, siteOperands + 3, stack⟩

/-- The inlined call includes the handler head in its operand pointer.
    It saves the same guest frame and return continuation as the handler. -/
theorem frameAgrees
    (siteOperands stack arguments frameOffset : Nat) :
    inlinedFrame siteOperands stack arguments frameOffset =
      cachedFrame (siteOperands + 1) stack arguments frameOffset := by
  rfl

end IndirectCache

namespace TypedLink

structure Entry (Code Slot : Type) where
  code : Code
  slots : Slot
  deriving DecidableEq

structure TableEntry (Code Slot TypeID : Type) where
  entry : Entry Code Slot
  typeID : TypeID

def select [DecidableEq TypeID]
    (table : Nat → Option (TableEntry Code Slot TypeID))
    (count index : Nat) (expected : TypeID) : Option (Entry Code Slot) :=
  if index < count then
    (table index).bind fun entry =>
      if entry.typeID = expected then some entry.entry else none
  else none

/-- Changing the numbering of validated type IDs preserves every table lookup,
    including the null, out-of-bounds, and wrong-signature cases. -/
theorem selectRenumbered [DecidableEq TypeID] [DecidableEq NewTypeID]
    (table : Nat → Option (TableEntry Code Slot TypeID))
    (renumber : TypeID → NewTypeID)
    (injective : ∀ a b, renumber a = renumber b → a = b)
    (count index : Nat) (expected : TypeID) :
    select (fun i => (table i).map fun entry => ⟨entry.entry, renumber entry.typeID⟩)
      count index (renumber expected) = select table count index expected := by
  unfold select
  split
  · cases entryAtIndex : table index with
    | none => simp [entryAtIndex]
    | some entry =>
      have same : renumber entry.typeID = renumber expected ↔ entry.typeID = expected :=
        ⟨injective _ _, congrArg renumber⟩
      simp [entryAtIndex, same]
  · rfl

/-- The compact and paired binding layouts supply the same native code and
    callee record if the separately stored code pointer agrees with the record. -/
theorem pairedEntry (records : Slot → Code) (slot : Slot) (code : Code)
    (agrees : code = records slot) :
    (Entry.mk code slot : Entry Code Slot) = Entry.mk (records slot) slot := by
  rw [agrees]

/-- A signed record initializer followed by a C unsigned 32-bit conversion
    preserves the original word's bits. -/
theorem literalWord (word : BitVec 32) :
    BitVec.ofInt 32 word.toInt = word :=
  BitVec.ofInt_toInt

/-- Read the low word first and the high word second. Reassemble them in
    the order of the C zero extensions, shift, and OR. -/
theorem literalDoubleWord (literal : BitVec 64) :
    ((BitVec.ofInt 32 (literal.extractLsb' 32 32).toInt).zeroExtend 64 <<< 32) |||
        (BitVec.ofInt 32 (literal.extractLsb' 0 32).toInt).zeroExtend 64 = literal := by
  simp only [literalWord]
  bv_decide

/-- Adding literal slots after the callee and global slots keeps those
    original links at their existing indices. -/
theorem appendedLiteralsPreserveLink (links literals : List Slot) (index : Nat)
    (inLinks : index < links.length) :
    (links ++ literals)[index]'(by simpa using Nat.lt_of_lt_of_le inLinks (Nat.le_add_right _ _)) =
      links[index] :=
  List.getElem_append_left inLinks

end TypedLink

namespace PreboundTypedOperands

/-- A typed body sees the PC after the entry head. Its negative
    operand displacement selects the corresponding prefix word. -/
theorem wordFromBodyPC (words ordinal : Nat) (valid : ordinal < words) :
    (words + 1) - (ordinal + 2) = words - (ordinal + 1) := by omega

/-- The prefix occupies distinct words from the continuation stream. -/
theorem wordBeforeStream (words ordinal index : Nat) (valid : ordinal < words) :
    words - (ordinal + 1) < words + index := by omega

/-- Original operands, including the resume head, retain their indices
    relative to the entry head. -/
theorem streamUnchanged (padding stream : List Slot) (index : Nat) (valid : index < stream.length) :
    (padding ++ stream)[padding.length + index]'(by simp [valid]) = stream[index] := by
  have shifted : padding.length + index - padding.length = index := by omega
  simp [shifted]

/-- Before the guest frame is ready, both implementations take the
    ordinary handler. Once it is ready, a slot published from the stable
    linked head supplies the same optional typed callee as the lookup. -/
theorem preboundTarget (resolve : Head → Signature → Option Body)
    (linkedHead installedHead : Head) (signature : Signature)
    (ready : Bool) (slot : Option Body)
    (published : ready = true → slot = resolve installedHead signature)
    (stable : ready = true → installedHead = linkedHead) :
    (if ready then slot else none) =
      (if ready then resolve linkedHead signature else none) := by
  cases ready with
  | false => rfl
  | true => simp [published rfl, stable rfl]

end PreboundTypedOperands

namespace SynchronousTypedOperands

/-- The capability is immediately before the entry head. Shifting the
    entry and its operand cursor by one leaves every existing typed link
    word at its original allocation index. -/
theorem typedWordUnchanged (count ordinal : Nat) (valid : ordinal < count) :
    (count + 2) - (ordinal + 3) = (count + 1) - (ordinal + 2) := by
  omega

theorem capabilityIsOutsideTypedWords (count ordinal : Nat) (valid : ordinal < count) :
    (count + 2) - (ordinal + 3) < (count + 2) - 2 := by
  omega

theorem capabilityBeforeEntry (count : Nat) :
    (count + 2) - 2 < count + 1 := by
  omega

end SynchronousTypedOperands

namespace StackSlotReturns

variable {Code Cursor World : Type}

inductive Outcome (Code Cursor World : Type) where
  | returned (world : World)
  | exited (world : World) (head : Code) (stack pc : Cursor)

/-- A stack-slot entry carries the state after the prefix has executed.
    Only a successful return takes the caller's linked continuation. -/
def dispatch (callerHead : Code) (callerStack callerPC : Cursor) :
    Outcome Code Cursor World → World × Code × Cursor × Cursor
  | .returned world => (world, callerHead, callerStack, callerPC)
  | .exited world head stack pc => (world, head, stack, pc)

def encode : Outcome Code Cursor World → World × Option (Code × Cursor × Cursor)
  | .returned world => (world, none)
  | .exited world head stack pc => (world, some (head, stack, pc))

def resume (callerHead : Code) (callerStack callerPC : Cursor)
    (packet : World × Option (Code × Cursor × Cursor)) : World × Code × Cursor × Cursor :=
  match packet with
  | (world, none) => (world, callerHead, callerStack, callerPC)
  | (world, some (head, stack, pc)) => (world, head, stack, pc)

/-- Encoding an exit for the machine return leaves the post-execution
    world and next VM state identical to dispatching at the exit site. -/
theorem resumeAgrees
    (callerHead : Code) (callerStack callerPC : Cursor)
    (outcome : Outcome Code Cursor World) :
    resume callerHead callerStack callerPC (encode outcome) =
      dispatch callerHead callerStack callerPC outcome := by
  cases outcome <;> rfl

/-- A fixed return target may use the original resume entry even after a
    semantically equivalent replacement of that entry. The cursors and
    effects on a cold exit are independent of the return target. -/
theorem fixedReturnAgrees {Observation : Type}
    (observe : World × Code × Cursor × Cursor → Observation)
    (linkedHead originalHead : Code) (callerStack callerPC : Cursor)
    (equivalent : ∀ world,
      observe (world, linkedHead, callerStack, callerPC) =
        observe (world, originalHead, callerStack, callerPC))
    (outcome : Outcome Code Cursor World) :
    observe (dispatch linkedHead callerStack callerPC outcome) =
      observe (dispatch originalHead callerStack callerPC outcome) := by
  cases outcome with
  | returned world => exact equivalent world
  | exited _ _ _ _ => rfl

end StackSlotReturns

namespace CatalogKernels

def firstByteDifference : List UInt8 → List UInt8 → Int
  | a :: as, b :: bs =>
    if a = b then firstByteDifference as bs else Int.ofNat a.toNat - Int.ofNat b.toNat
  | _, _ => 0

/-- Skipping an equal block preserves the exact first byte difference,
    including its magnitude. -/
theorem skipEqualByteBlock (block left right : List UInt8) :
    firstByteDifference (block ++ left) (block ++ right) =
      firstByteDifference left right := by
  induction block with
  | nil => rfl
  | cons byte rest ih => simpa [firstByteDifference] using ih

def setGlobal (globals : Nat → UInt64) (index : Nat) (value : UInt64) : Nat → UInt64 :=
  fun i => if i = index then value else globals i

/-- If the two stores refer to the same global, the temporary write can
    be skipped on a path with no intervening observation. -/
theorem overwriteTemporary (globals : Nat → UInt64) (index : Nat)
    (temporary restored : UInt64) :
    setGlobal (setGlobal globals index temporary) index restored =
      setGlobal globals index restored := by
  funext i
  by_cases same : i = index <;> simp [setGlobal, same]

end CatalogKernels

namespace FusedCallResume

/-- A successful fused call may omit a callee's scratch frame when each
    location read by the caller's continuation retains its ordinary value.
    Result slots can overlap the area used by the callee. -/
theorem omit_scratch_frame {Value : Type}
    (ordinary fused : Nat → Value) (scratchStart : Nat)
    (results reads : List Nat)
    (caller : ∀ i < scratchStart, ordinary i = fused i)
    (returned : ∀ i ∈ results, ordinary i = fused i)
    (live : ∀ i ∈ reads, i < scratchStart ∨ i ∈ results) :
    reads.map ordinary = reads.map fused := by
  apply List.map_congr_left
  intro i inReads
  rcases live i inReads with below | result
  · exact caller i below
  · exact returned i result

variable {Caller : Type}

def selectCaller (generic : Caller) (recipe : Head → Option Caller)
    (linked : Option Head) : Caller :=
  (linked.bind recipe).getD generic

/-- Until the callee is linked, the caller keeps its generic entry. -/
theorem selectBeforeLink (generic : Caller) (recipe : Head → Option Caller) :
    selectCaller generic recipe none = generic := rfl

/-- Publishing a caller variant with the validated callee's identity
    preserves the guarded choice while the linked callee stays stable. -/
theorem selectAfterLink (generic : Caller) (recipe : Head → Option Caller)
    (installed observed : Head) (stable : observed = installed) :
    selectCaller generic recipe (some installed) =
      (recipe observed).getD generic := by
  subst observed
  rfl

end FusedCallResume

namespace AccumulatorRegion

inductive ProducerExit (World Trap : Type) where
  | success (world : World) (value : UInt64)
  | trapped (world : World) (reason : Trap)

variable {World Trap : Type}

/-- The ordinary dispatcher advances past the producer's immediate and reads
    the branch head before running a checked producer. -/
def dispatchPair (branchHead branchWidth : Nat) (branchOffset : Int)
    (condition : World → UInt64 → Bool)
    (produce : ProducerExit World Trap) : World × Int × Option Trap :=
  match produce with
  | .trapped w reason => (w, Int.ofNat (branchHead + 1), some reason)
  | .success w accumulator =>
    let fallthroughPC := Int.ofNat ((branchHead + 1) + branchWidth)
    let nextPC := if condition w accumulator then fallthroughPC + branchOffset else fallthroughPC
    (w, nextPC + 1, none)

/-- The region skips the branch head and interprets the branch operand at the
    unchanged offset. A trap exits before the branch observes the accumulator. -/
def fusedPair (branchHead branchWidth : Nat) (branchOffset : Int)
    (condition : World → UInt64 → Bool)
    (produce : ProducerExit World Trap) : World × Int × Option Trap :=
  match produce with
  | .trapped w reason => (w, Int.ofNat (branchHead + 1), some reason)
  | .success w accumulator =>
    let fallthroughPC := Int.ofNat branchHead + Int.ofNat branchWidth + 1
    (w, (if condition w accumulator then fallthroughPC + branchOffset else fallthroughPC) + 1, none)

theorem fusedPairRefines (branchHead branchWidth : Nat) (branchOffset : Int)
    (condition : World → UInt64 → Bool) (produce : ProducerExit World Trap) :
    fusedPair branchHead branchWidth branchOffset condition produce =
      dispatchPair branchHead branchWidth branchOffset condition produce := by
  cases produce with
  | trapped => rfl
  | success =>
    have h : Int.ofNat branchHead + Int.ofNat branchWidth + 1 =
        Int.ofNat ((branchHead + 1) + branchWidth) := by
      change (branchHead : Int) + (branchWidth : Int) + 1 =
        ((branchHead + 1 + branchWidth : Nat) : Int)
      omega
    simp only [fusedPair, dispatchPair, h]

end AccumulatorRegion

namespace RegisterIndependentRegion

structure BinaryOp (Value : Type) where
  dst : Nat
  lhs : Nat
  rhs : Nat
  apply : Value → Value → Value

def execute {Value : Type} (resolve : Nat → Nat) (frame : Nat → Value)
    (op : BinaryOp Value) : Nat → Value :=
  fun slot =>
    if slot = resolve op.dst then op.apply (frame (resolve op.lhs)) (frame (resolve op.rhs))
    else frame slot

def bind {Value : Type} (resolve : Nat → Nat) (op : BinaryOp Value) : BinaryOp Value :=
  ⟨resolve op.dst, resolve op.lhs, resolve op.rhs, op.apply⟩

/-- An opcode template can resolve each operand occurrence against the guest
    instruction stream. Executing each operation against the current frame
    preserves sequential writes even when several operands name one slot. -/
theorem executeBoundRegion {Value : Type} (resolve : Nat → Nat) (ops : List (BinaryOp Value))
    (frame : Nat → Value) :
    (ops.map (bind resolve)).foldl (execute id) frame = ops.foldl (execute resolve) frame := by
  induction ops generalizing frame with
  | nil => rfl
  | cons op ops ih =>
    simp only [List.map_cons, List.foldl_cons]
    rw [ih]
    rfl

end RegisterIndependentRegion

namespace PrivateLocalWriteback

variable {Value : Type}

/-- Machine-local updates leave the physical slot untouched until the
    continuation exits. A read observes the most recent guest write. -/
def materialize (slot : Value) (pending : Option Value) : Value :=
  pending.getD slot

def immediateWrites (slot : Value) (writes : List Value) : Value :=
  writes.foldl (fun _ v => v) slot

def deferredWrites (pending : Option Value) (writes : List Value) : Option Value :=
  writes.foldl (fun _ v => some v) pending

theorem materializeWrites (slot : Value) (pending : Option Value) (writes : List Value) :
    materialize slot (deferredWrites pending writes) =
      immediateWrites (materialize slot pending) writes := by
  induction writes generalizing pending with
  | nil => rfl
  | cons v rest ih =>
    change materialize slot (deferredWrites (some v) rest) = immediateWrites v rest
    exact ih (some v)

inductive Use (Value : Type) where
  | read
  | overwrite (value : Value)
  | lifetimeEnd

def observations (slot : Value) : List (Use Value) → List Value
  | [] => []
  | .read :: rest => slot :: observations slot rest
  | .overwrite value :: rest => observations value rest
  | .lifetimeEnd :: _ => []

/-- If a resume overwrites the slot before it reads it, or ends the slot's
    lifetime, the physical value at that resume cannot affect observations. -/
theorem omitDeadWriteback (slot : Value) (pending : Option Value) (path : List (Use Value))
    (kills : ∃ first rest, path = first :: rest ∧
      (first = .lifetimeEnd ∨ ∃ value, first = .overwrite value)) :
    observations (materialize slot pending) path = observations slot path := by
  obtain ⟨first, rest, rfl, h⟩ := kills
  rcases h with h | ⟨value, h⟩ <;> subst first <;> rfl

end PrivateLocalWriteback

namespace TypedStackReservation

/-- Remaining space is measured to the exclusive stack limit. A typed edge
    advances the stack by at most its checked frame requirement. -/
def Reserved (remaining fuel edgeCap : Nat) : Prop :=
  fuel * edgeCap < remaining

/-- The reservation discharges the ordinary per-edge bounds check and leaves
    a reservation for the remaining typed calls. At zero fuel the caller uses
    the VM path, which performs its normal bounds check. -/
theorem enter (remaining fuel edgeCap advance required : Nat)
    (reserve : Reserved remaining (fuel + 1) edgeCap)
    (fitsFrame : advance ≤ required) (fitsEdge : required ≤ edgeCap) :
    required < remaining ∧ Reserved (remaining - advance) fuel edgeCap := by
  unfold Reserved at *
  rw [Nat.add_mul, Nat.one_mul] at reserve
  omega

end TypedStackReservation

end MixedTierCalls
