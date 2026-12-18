# Native trace of a Swift macro hot path

On Linux x86-64, WasmKit executed **168 host instructions** for a reference-count decrement that took **64 in JSC BBQ** and **36 in JSC OMG**. With JSC fast memory disabled, OMG executed **42**. The comparison is a matched instruction trace, with no timing inferred from the instruction counts.

## What ran

I used the actual `swift_nonatomic_release` body in the vendored TestingMacros guest, function 84683. The probe added an export to a temporary copy of the module and left its function bodies and indices intact. Each engine decremented the word at guest address 4100 from `0x400` to `0x200`. This takes the non-null, non-deallocating branch through the original function. I stepped each host machine instruction in GDB. JSC warmed the function before tracing and used synchronous compilation with lower OMG thresholds to obtain the tier reproducibly. OMG inlining stayed enabled in the main trace. WasmKit used the release direct-threaded build with the prior memory fast paths.

The counts include the function's frame and return instructions. They exclude the host entry wrappers and WasmKit's root-frame cross-instance return and memory restoration. The final WasmKit dispatch into that return handler is included. The WasmKit count starts at the first function-body handler, so it also excludes interpreter frame setup before entry.

| Engine | Instructions executed | Indirect dispatch jumps | Conditional branches | Frame-pointer setup and teardown instructions |
| --- | ---: | ---: | ---: | ---: |
| WasmKit direct | 168 | 12 | 7 | 36 |
| JSC BBQ | 64 | 0 | 5 | 3 |
| JSC OMG | 36 | 0 | 4 | 3 |
| JSC OMG, software bounds | 42 | 0 | 6 | 3 |

The earlier full TestingMacros profile attributed 3.9% of hot main-thread cycles to this function's standalone OMG body. That profile sampled the load/mask/branch region shared with this probe. It also sampled a different branch that reads the indirect-call table during deallocation. For example, the table-entry load at native offset `0x11b` alone had 10.5% of the function's sampled cycles. The trace therefore explains one path through a hot function. It gives no estimate of how frequently that exact path runs in the full macro workload.

## Where WasmKit spends the extra instructions

| Guest operation | WasmKit handlers in the trace | Host instructions |
| --- | --- | ---: |
| Adjust guest stack pointer and branch on null | `i32GlobalSubSet`, `brIfNot` | 26 |
| Load count, compute two masks, compare and branch | `i32LoadMemory32`, two `i32AndImm`, `brIfI32NeImm` | 59 |
| Subtract 512, keep the result, branch if negative | `i32AddImm`, `brIfI32LtSImm` | 26 |
| Store, exit block, restore guest stack pointer and return | `i32StoreMemory32`, `br`, `i32AddImmGlobalSet`, `return` | 57 |

WasmKit writes the loaded word to a VM slot. The two mask handlers reload it separately and store their results. The branch reloads the second mask. The decrement reloads the original word, then the sign test and store each reload the result. Five of the handlers in this chain also carry their own frame-pointer setup and teardown. OMG keeps the loaded word, updated word, and widened object index in registers across its branches. Its fast-memory path shifts the bounds checks to a fault handler. Switching OMG to software bounds adds six executed instructions on this path, leaving most of the instruction-count gap intact.

One striking detail is that the preceding WasmKit load-plus-immediate optimization does not apply here. The `local.tee` must preserve the original word in a local for later reads. The existing add-and-branch form handles a branch on the arithmetic result itself, whereas this path tests whether the result is negative. The trace shows exactly where preserving the value blocks the existing fusions.

## What to change first

1. **Fuse an immediate add with a signed test and branch while retaining the result.** Match `add imm → tee → signed compare imm → br_if`. There is already an add/branch handler that writes the result slot and the integer accumulator. Extend that shape to a signed test, then measure whether the fallthrough store can consume the accumulator safely. This removes one executed dispatch and the sign test's result-slot reload on the measured path.
2. **Fuse load, masked compare and branch while retaining the original word.** First cover a single mask plus compare. The larger win requires postponing the other mask until a successor that actually reads it. In this function that would let the tested path drop the eager `& 255` local altogether. This requires local-use analysis across the split, with a slot populated before any successor that needs it. Keep Wasm labels, fuel boundaries, and trapping load semantics intact.
3. **Measure frame-pointer omission as a separate build experiment.** This build executed three native frame-pointer instructions in each of its twelve handlers. Compare the same release build with and without frame pointers and inspect the emitted handlers. The 36 instructions are a count of exposure, not a prediction of a throughput gain.
4. **Trace the deallocation and allocator paths before expanding the specialization.** The full macro profile makes table lookup, call setup and frame traffic worth measuring with the same method. A benchmark for a bounded precompiled block should account for side exits and report dispatches removed, live values retained across branches, and full-macro latency together.

## Precompiled region experiment

The optional direct-threaded region catalog matches the seven lowered instructions from the load through the store. It checks the operand dependencies and the address and width of the two memory accesses, and records the three continuations after branch resolution. Installation replaces only the load and its immediate. Other branches can still enter the original instruction stream at their original targets.

The native handler checks the address once, keeps the loaded and updated words in registers for its own uses, and writes the VM slots that the original instructions would have written before each exit. A failed bounds check takes the original load trap before any slot is written. The match uses the lowered opcodes and their operands, independent of the guest's name, function indices, and constant values. See [Precompiled regions in WasmKit](README.md#precompiled-regions-in-wasmkit) for the benchmark switch.

On the matched success path, the handler executes 38 host instructions in place of 102 across the seven original handlers. That brings the whole WasmKit trace to **104 host instructions and six dispatches**, down from 168 and twelve. An initial build loaded the entire descriptor up front and took 54 instructions in the handler. Loading fields at their point of use removed the spills and loads of the untaken exit offsets on this path.

The remaining handler still reads a descriptor, materializes four VM slots, and dispatches at the exit. The OMG body encodes the constants directly, keeps the intermediates in registers, and branches directly. Outside the region, WasmKit executes another 66 host instructions for the guest stack-pointer adjustment, null test, success jump, stack-pointer restoration, and return.

A guest loop that resets the count and calls the unchanged function two million times per sample took **15.93 ns/call with regions off and 14.05 ns/call with regions on**. JSC with OMG inlining disabled took **3.83 ns/call** on the same probe. The timings include the loop and reset store as well as the guest call.

The macro comparison used the existing four requests, one guest instance per run, 1,200 warmup expansions, and 101 timed expansions. WasmKit used its pipe-backed WASI bridge and JSC used the in-memory adapter. Both included the request exchange and checked the response after stopping the clock. The macro run used JSC's default tiering. WasmKit values are medians of per-run medians, with two runs per setting and four per setting for MMIO.

| Hot expansion | WasmKit off (ms) | WasmKit on (ms) | JSC (ms) |
| --- | ---: | ---: | ---: |
| Stringify | 2.377 | 2.371 | 0.188 |
| Foundation | 2.967 | 2.954 | 0.229 |
| Testing | 5.991 | 5.971 | 0.415 |
| MMIO | 11.069 | 10.615 | 0.825 |

Stringify, Foundation, and Testing moved by less than 0.5%, within run-to-run variation. MMIO's median reduction across adjacent on/off pairs was 1.5%. JSC was still about 13–14× faster across these workloads in the hot configuration.

The intermediate region build's native handler accounted for 0.66% of sampled user cycles in Testing and 0.98% in MMIO. Argument copying and internal call setup had far more coverage. The combined `internalCopyCall`, `internalCopy2Call`, and `copyStack2` handlers accounted for 13.6% and 16.3% of cycles in the same runs. For this region, the next available savings are successor liveness to skip unused VM slot writes and eliminating redundant guest stack-pointer updates on paths that never expose the adjusted pointer.

## Specialized entry-to-return path

The catalog also recognizes the masked update with the immediate values from the trace, surrounded by a matched global adjustment and restoration, a null check, and a void return. The matcher checks that the restoration uses the same global and the slot written by the adjustment. On success, the precompiled handler performs the memory check and store and returns without writing the four temporary VM slots or changing the global. The original instructions handle the null, mask, negative-update, and bounds exits. Replay is limited to unshared memory, so repeating a load on a side exit preserves its semantics.

| Matched decrement path | Instructions | Indirect dispatches |
| --- | ---: | ---: |
| WasmKit, regions disabled | 168 | 12 |
| WasmKit, original masked-update region | 104 | 6 |
| WasmKit, specialized entry through same-instance return | 41 | 1 |
| WasmKit, specialized entry through cross-instance return dispatch | 42 | 1 |
| JSC OMG, software bounds | 42 | 0 |

The specialized handler uses immediate operands for the mask, comparison, decrement, and field offset. Its remaining work includes decoding VM operand locations, branching on the guards, and restoring the interpreter's return state. The counts start at the guest function's first handler or native entry. They exclude caller-side interpreter frame setup and the shared cross-instance restoration handler. The one software bounds check also covers the store to the same address.

In the paired rerun of the guest loop probe, the original interpreter took **15.56 ns/call**, the original region took **13.60 ns/call**, and the specialized path took **8.07 ns/call**. JSC's OMG tier took **3.68 ns/call** with fast memory and **3.45 ns/call** with software bounds, with inlining disabled in both. The timings include preparing and calling the callee from inside the loop, so matching the traced callee body leaves additional interpreter cost.

| Hot expansion | WasmKit catalog off (ms) | WasmKit catalog on (ms) | JSC (ms) |
| --- | ---: | ---: | ---: |
| Stringify | 2.661 | 2.688 | 0.170 |
| Foundation | 3.138 | 3.364 | 0.205 |
| Testing | 5.787 | 5.735 | 0.371 |
| MMIO | 9.818 | 9.470 | 0.711 |

These use the same 1,200 warmup and 101 timed expansions per run. The enabled configuration includes both precompiled regions. MMIO improved in both adjacent pairs, with a median latency reduction of 3.5%. Testing changed direction between pairs. Stringify and Foundation were slower in the first sweep, then changed direction between pairs when rerun after the concurrent build and benchmark jobs finished. JSC's default tiers still lead the full macro workloads.

## Running the region at the call site

The matched callee takes one `i32` parameter and returns no values. When an internal copy-and-call instruction links to this callee, the interpreter patches that site to a precompiled handler that reads the argument in the caller's frame. The handler checks the original callee's stack limit, then attempts the same memory update. A success continues at the caller's next instruction. A failed guard copies the argument and enters the ordinary call path with its original stack and trap behavior.

| Warmed same-instance call, through return to the caller | Host instructions | Dispatches |
| --- | ---: | ---: |
| Original copy-and-call | 49 | 1 |
| Original specialized callee | 41 | 1 |
| New specialized call, including the update and continuation | 39 | 1 |

The original call sequence copied 128 bytes of frame initialization data and stored three interpreter return-frame slots before dispatching to the callee. On success the new handler keeps the caller's frame and writes only the guest memory word. The repeated guest-call probe went from **8.11 to 4.32 ns/call**, with both builds using the precompiled callee region.

With JSC interleaved in a second probe run, the new handler took **4.25 ns/call**, compared with **3.68 ns/call** in OMG with fast memory and **3.42 ns/call** with software bounds. OMG inlining was disabled in this microbenchmark to retain the guest call boundary.

| Hot expansion | Previous WasmKit (ms) | New WasmKit (ms) | JSC (ms) |
| --- | ---: | ---: | ---: |
| Stringify | 1.982 | 1.989 | 0.166 |
| Foundation | 2.482 | 2.503 | 0.199 |
| Testing | 5.101 | 5.107 | 0.365 |
| MMIO | 9.737 | 9.544 | 0.698 |

The quiet macro comparison alternated release binaries with regions enabled and used 1,200 warmup expansions and 101 timed expansions per process. WasmKit columns are medians of two runs. MMIO's median fell by 2%, with opposite results in the two adjacent pairs. Every other median moved by less than 1%. JSC remained 12–14× faster in these hot runs.

The new handler accounted for 0.65% of sampled user cycles in Testing and 1.54% in MMIO. The remaining `internalCopyCall`, `internalCopy2Call`, and `copyStack2` handlers together accounted for 11.6% and 14.6%, respectively. The specialized path demonstrates that the interpreter can approach OMG for a complete call and return. The coverage and the full-macro timings show how little this one callee changes the suite.

## Forwarding wrapper experiment

The forwarding handler recognized the actual `swift_release` wrapper and
reduced the warmed call sequence from 88 host instructions and three
dispatches to 33 instructions and one dispatch. The paired probe median
fell from 7.51 to 4.85 ns/call.

Across four warm process runs per WasmKit build, Testing went from 6.552 to
6.818 ms and MMIO from 12.563 to 12.690 ms. JSC medians in the same sweep
were 0.458 and 0.872 ms. Builds were active on other cores. This sweep
establishes a probe improvement, with no suite-level improvement observed.
The probe repeatedly takes the successful decrement branch. Full macro
runs also take slow exits, which still enter the original callee frames.
