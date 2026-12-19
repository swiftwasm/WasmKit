# Calling convention for interpreted and AOT WebAssembly

WasmKit should let translated VM code enter a compiled function without
building an interpreter callee frame or marshaling arguments through a native
entry stub. Compiled callers should use typed calls and pass values in machine
registers inside offline-linked native groups. A compiled caller that reaches
an interpreted function uses the VM's handler convention throughout that
call. It places arguments directly in the interpreter's incoming slots and
supplies a compiled continuation as the return target.

## Entry points and continuations

A function reference retains its existing identity, instance, and Wasm type.
The linked call target selects an entry point for the caller's tier. For the
initial implementation, specialize validated direct, same-instance calls and
keep unsupported functions in the interpreter. Install code and its metadata
together and keep both alive for the lifetime of linked entries. Link both the
callee and continuation before execution. Each mixed edge uses one transfer
into the callee and one resume transfer after a successful result. A typed
native return address and a threaded handler PC use different conventions.
A native body that needs a mixed call is lowered in continuation form at
that edge, with a separate handler-shaped resume entry.

| Caller → callee | Arguments | Return |
| --- | --- | --- |
| VM → VM | Overlap outgoing slots with incoming parameter slots as in the current stack layout. Place producers in those slots when liveness permits. | Leave results in the shared area and resume the saved VM PC. |
| VM → native | Enter a compiled body with the VM state and continuation. Lower each parameter to a read from its existing VM slot. A site-specific entry may use proven caller-local sources directly. | Write the typed results into the caller's result slots and resume dispatch. |
| Native → native | Use the backend's typed ABI, with a shared instance context and a direct call for linked targets. | Return register results and any ABI-defined stack results to the native caller. |
| Native → VM | The compiled caller produces arguments in the ordinary outgoing slots and transfers to the VM entry using its handler convention. | The VM returns to a linked compiled continuation, which consumes the result slots. |

Generate both compiled entry variants from the same function IR. The VM
variant lowers the body directly, so it can eliminate dead argument loads,
fold loads into uses, and retain intermediate values in machine registers.
The native variant has independent register allocation and supports direct
calls and inlining. Initially use canonical outgoing slots for VM entries.
Specialize a caller-local source only when its value equals the argument at
the call boundary and the source stays valid until captured. Compile both
variants selectively and track native text size.

Both mixed directions use the existing direct-threaded handler ABI. Reuse
the existing frame chain, slot layout, instance and store. The callee has
one logical frame, with the ordinary frame ownership and stack check.
A leaf that is proven to need no physical frame can elide it while
preserving the stack policy and trap semantics. The compiled caller gives
live values their canonical homes before a mixed edge. Its saved continuation includes the caller stack pointer and
next guest PC. It must resume with the caller's execution context, including
the current linear-memory view after any operation that can invalidate it.
Use the existing token-threaded path until there is a compatible entry.
Keep per-entry metadata for logical guest frames, trap locations, and source
and result layouts. A native machine frame and a guest frame have independent
lifetimes. A mixed-tier trap must recover the guest frame chain, including
inlined frames if inlining is enabled.

A trusted native catalog contains immutable Clang-built entries. At module
load the linker matches compatible descriptors against validated signatures,
bodies and typed dependencies, then binds per-instance call operands and
continuations. Direct native groups are eligible only as long as their
offline-linked targets and baked-in operands agree with this instance.
Leave a function interpreted if using a native form would require a bridge,
a second target lookup, duplicate frame or argument storage, or a spill
and reload solely to cross tiers. Keep the original linked paths for
unsupported edges and for engine configurations with a different ABI.

Wasmtime's Cranelift compiler uses typed Wasm signatures and separate
array-call trampolines. WAMR's AOT runtime uses an execution environment and an
argument/result buffer when crossing its general invocation boundary. These
are examples of separating the internal typed call from the general bridge.
WasmKit's VM entry instead uses its existing slot state as the body's input.
See [Wasmtime's Cranelift compiler](https://github.com/bytecodealliance/wasmtime/blob/main/crates/cranelift/src/compiler.rs)
and [WAMR's AOT invocation](https://github.com/bytecodealliance/wasm-micro-runtime/blob/main/core/iwasm/aot/aot_runtime.c).

### Returning to the interpreter from typed code

An experimental typed path uses ordinary machine calls within a region
and keeps a guest frame for each call. The caller installs the guest
frame header and checks stack capacity before entering a linked target.
Arguments and results use the C ABI while that call stays native.

At an unsupported edge, the innermost native body restores its values
and reports the existing handler, PC, and frame. Each suspended caller
then restores its locals and the values below its outgoing argument
area. Its callee owns the arguments and the rest of the active frame,
so the caller's restore excludes those slots. The outer native entry
dispatches to the reported handler after all machine calls have
unwound. A checked trap follows the same path and reaches WasmKit's
existing trap handler with its guest frames intact.

When a typed body reads no guest frame header slots, it can defer
their stores until a VM exit. The caller still checks capacity and
uses the original callee stack pointer. After a typed child reports an
exit, its caller restores the child's header before propagating the
exit. Each caller in the native chain repeats that step before the
outer entry dispatches.

## Lean verification

[MixedTierCalls.lean](Proofs/MixedTierCalls.lean) checks the single-call
transfer theorem for all four tier pairs. Run
`lean Documentation/Proofs/MixedTierCalls.lean` with Lean 4.19.0.
The file imports only `Std`. It proves that entry exposes the original
arguments, result placement preserves locations outside the result layout,
and traps preserve the modeled effects and trap payload without resuming
the caller. For VM → native, entry reuses the caller's location map and
file. The delayed-read lemmas show how to justify that reuse when
intervening writes exclude the source location.

The `TypedExit` lemmas show that restoring injectively mapped caller
slots recovers the saved values. They also show that a stack of
restorations below the callee's parameter area preserves every slot at
or above that boundary. Generated code must supply the actual frame
bounds and restore layouts to apply these lemmas.
The deferred-header lemma checks that moving the header stores after
the typed body's writes gives the same file when the write locations
are disjoint. The emitter must also exclude reads of the deferred slots.

The linked-frame image lemma checks that fixed-width prefix and suffix
copies write exactly the bytes of an image up to 128 bytes when its size
is a multiple of eight. It assumes separate source and destination
buffers.

The older single-call model includes the previously considered typed-to-VM
bridge as an abstract location transfer. The `Continuations` model covers
the shared-slot protocol used by the mixed design. A successful call reads
the existing slots and suspends exactly one caller with its saved budget.
A successful return uses the top continuation and performs a simultaneous
result assignment. The existing slot lemmas justify preserving unrelated
caller locations, including when result and argument slots overlap.
A budget failure enters no callee, and a terminal trap preserves the
frame chain without running a continuation.

`linked_run_refines` checks that erasing the selected entry and resume
transfers of a finite linked run yields the reference effects and final
state for an arbitrary nested call chain. The model abstracts body
semantics, slot allocation, target resolution, and physical stack capacity.
The number of transfers in the model is an obligation on lowering and
linking. Checking that obligation in real machine code requires inspecting
the executable ABI fixture.

`linked_donor_uses_guest_instructions` checks literal binding in the
instruction model. When a donor has the guest's operation shapes, binding
the guest's width-tagged integer literals reconstructs the guest instruction
list. `rebase_parameter_slot` checks how the target frame offset recovers
the original parameter or result slot. The model assumes decoding produces
those instruction lists and lowering implements each operation.

## Formal call-boundary model

Let a reference state be `(S, K, F, pc, L, V, b)`, where `S` is the guest
store, `K` the stack of suspended guest continuations, `F` the current
function and instance, `L` the typed locals, `V` the operand stack, and
`b` the remaining logical stack budget. A continuation records the caller,
its live state, the resume PC, the result types and the budget to restore.
Observations are ordered store and host effects, returned values, and traps
with their guest locations and logical frame chains. Physical locations and
administrative moves are hidden.

For a validated direct call from `f` to `g : A → R`, write the operand stack
as `P · a`, where `a : A`. The reference call checks the budget. On success
it pushes continuation `k = (f, pc+1, L, P, R, b)` and starts `g` at its
entry with locals `a · defaults(g)`, an empty operand stack, and budget
`b - cost(g)`. Here `pc+1` denotes the semantic successor. On normal return
with `r : R`, it restores `k` with stack `P · r` and the current store.
A trap records the current guest location and logical chain and has no normal
continuation. The budget policy must be shared across tiers if exact stack
exhaustion equivalence is required. Reserve sufficient physical stack for that
policy or decline a native entry before guest effects.

A representation relation `M ~ Q` holds when the concrete state `M`
decodes to the reference state `Q` at each call, return, and trap boundary.
Use a typed location map for every live value. Locations can be VM slots,
machine registers, native spill slots, or constants. Decode the same guest
store and instance identities, the logical continuation chain, and the same
budget. At a VM entry the parameter map points at existing caller locations.
For a lazy read from a slot, prove that every path to the read preserves the
slot's initial value, or capture it before the first possibly aliasing write,
call, or frame release. Subsequent writes to a parameter local change its
callee location map and preserve any live caller value.

### Theorem

For supported calls, the four entry/return protocols preserve `~` and the
observable trace, provided that:

1. The interpreter and both compiled bodies simulate the typed Wasm body
   under their respective entry maps, including defined trap and host effects.
2. Target and budget checks occur before guest effects, with the same failure
   and logical state as the reference. This includes physical stack capacity.
3. Each entry preserves live caller locations, and each result transfer
   implements a simultaneous assignment, including overlapping sources and
   destinations. Reference values retain their required lifetime.
4. Each normal exit restores its continuation exactly once. A trap
   reconstructs the reference logical chain and skips the normal exit. The
   memory view is valid when used, including after calls and memory growth.

### Proof

Let the concrete caller encode `P · a` and satisfy `M ~ Q`. Target
selection gives `g` by assumption 2. If the budget check fails, the concrete
call emits the reference trap with the unchanged logical caller state.
Otherwise the continuation saved by the concrete call decodes to `k`.

For VM → VM, the overlapped parameter slots decode to `a`. If placement
requires moves, their simultaneous assignment establishes that same map.
For VM → native, the initial location map directly decodes to `a`. Delayed
reads are equivalent to reading at entry by the preservation condition on
each source. For native → native, the typed call assigns `a` to ABI
locations. For native → VM, the caller already produced `a` in incoming
slots and linked a handler-shaped continuation.
In all cases the body supplies `defaults(g)` and starts with the reference
budget and an empty logical operand stack. Thus the concrete callee entry
represents the reference callee entry. None of these administrative steps
adds an observation.

By assumption 1, body execution emits the reference effects and reaches
the same outcome. On normal return, VM return paths supply `r` in the
caller's result slots, while native return paths supply `r` in its ABI
locations. By assumptions 3 and 4, result installation leaves `P` and the
live caller locals intact and restores `k`. The resulting concrete state
therefore decodes to the reference state with `P · r`. On a trap, assumption
4 exposes the reference trap and frame chain with the store after exactly
the effects already emitted by the body. These cases establish the
call-boundary simulation. Induction over nested call and return transitions
gives trace preservation for any finite execution prefix, including
recursion. Concatenation over finite prefixes gives trace preservation for
diverging execution, assuming each administrative transition terminates
and body execution preserves progress.

This is a conditional paper proof of the call protocol. The implementation
must establish the location-map, machine ABI, and body-simulation obligations.
Indirect calls, cross-instance calls, and tail calls are outside the first
specialization. A tail-call extension needs a separate argument that the
callee replaces the current logical frame while retaining its continuation
and correctly restoring or charging the budget.

## Verification

Build a two-function direct-call fixture with the same Wasm bodies in all
four tier combinations. Compare complete executions against VM → VM,
including overlapping arguments and results, unused arguments, dirty slot
reuse, recursion at the stack limit, and a trap after a visible store. Extend
coverage to multi-value, references, and memory growth before enabling their
compiled entries. For both mixed directions, inspect from argument production through caller
result use. Check that the transfer and the resume consume their linked
targets directly and that extra tier tests, argument-area copies, and
adapter frames are absent. For typed native → native, verify the direct
call and return. Run the WasmKit tests and CoreMark, then measure all four dynamic
transition counts and matched Testing and MMIO hot expansions against JSC.
