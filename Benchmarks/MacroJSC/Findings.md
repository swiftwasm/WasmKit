# Swift macro execution in JavaScriptCore

This experiment uses the JSCOnly release shell built with Clang 21 from WebKit commit `c80208f1bc27939cb86bd4f0846e7b31bba137a3` on Linux x86-64, on a Ryzen 9 5900HX. The guest binaries are from `swift-stringify-macro.wasm` commit `576ef7f`. The [driver and replay commands](README.md) cover the four existing macro scenarios.

## Where tiering pays off

All times are median milliseconds per sample. The three columns are the same JSC shell with both Wasm JIT tiers disabled, with only OMG disabled, and with both tiers enabled. JSC's JavaScript tier policy and the WASI adapter are identical across configurations. Each startup, cold, and expand cell has 15 samples. Each hot cell has 101 samples after 1,200 warmup expansions for each JIT configuration, or 40 for IPInt. Timing runs were pinned to two physical cores and taken without profiler logging.

| Case | Hot IPInt | Hot BBQ | Hot default | IPInt / default |
| --- | ---: | ---: | ---: | ---: |
| Stringify | 7.139 | 0.377 | 0.179 | 39.8× |
| Foundation | 9.097 | 0.467 | 0.220 | 41.4× |
| Testing | 19.864 | 0.936 | 0.414 | 48.0× |
| MMIO | 38.771 | 1.978 | 0.794 | 48.8× |

BBQ accounts for most of the hot speedup in absolute milliseconds, cutting IPInt times by 19–21×. OMG cuts another 2.1–2.5× from BBQ. These ratios isolate what the JIT buys **within JSC**.

| Case | Startup IPInt / BBQ / default | Cold IPInt / BBQ / default | Expand IPInt / BBQ / default |
| --- | ---: | ---: | ---: |
| Stringify | 103 / 105 / 111 | 60.13 / 24.95 / 35.84 | 8.27 / 0.62 / 1.45 |
| Foundation | 101 / 104 / 105 | 56.38 / 27.29 / 32.85 | 10.03 / 0.62 / 0.56 |
| Testing | 146 / 162 / 173 | 90.63 / 35.39 / 41.76 | 20.33 / 1.64 / 2.04 |
| MMIO | 313 / 200 / 272 | 138.03 / 34.86 / 50.51 | 39.91 / 2.26 / 3.42 |

BBQ improves the first expansion after handshake in all four cases. The default configuration includes asynchronous optimization and shows substantial variation in the early samples. In this run it costs more than BBQ-only on the first expansion, even though it eventually runs considerably faster. The whole startup mixes module preparation, Swift initialization, protocol work, and concurrent compilation. Its medians do not establish an OMG startup benefit.

In a separate instrumented startup run, median `WebAssembly.Module` time ranged from 22 ms for Stringify and Foundation to 48 ms for Testing and 98 ms for MMIO. Turning off JSC's lazy IPInt metadata generation moved more work into this phase, raising the corresponding medians to 54, 48, 99, and 193 ms. The first expansion on MMIO remained around 50 ms. These per-phase medians are from a separate run and are not additive.

## Same-machine WasmKit comparison

The release `MacroPlugin` binary at WasmKit `ee8af08b` with the protocol fixes in this change ran all eight startup and expand cases. JSC's matching expand replay used the same number of timed requests and two untimed requests on the same guest instance.

| Case | Samples | WasmKit | JSC IPInt | JSC BBQ | JSC default |
| --- | ---: | ---: | ---: | ---: | ---: |
| Stringify | 440 | 2.238 | 7.486 | 0.365 | 0.240 |
| Foundation | 366 | 2.681 | 9.341 | 0.458 | 0.297 |
| Testing | 169 | 5.906 | 19.457 | 0.926 | 0.672 |
| MMIO | 94 | 10.592 | 38.569 | 1.919 | 1.541 |

WasmKit was about 3.3–3.6× faster than JSC's interpreter configuration on these expansions. Default JSC was about 6.9–9.3× faster than WasmKit. Within JSC, BBQ alone was enough to reverse the result. This comparison includes Swift's pipe-backed WASI bridge and JSC's in-memory WASI adapter. The WasmKit startup medians were 214, 219, 253, and 422 ms respectively, based on three to five samples per guest. These startup measurements also differ in file-loading boundaries.

## Which code runs

IPInt interprets Wasm in place using metadata that this revision can generate lazily. BBQ emits native code directly, using machine registers for transient values and often spilling Wasm locals to frame slots. OMG lowers through B3 and Air, with whole-function register allocation and eligible callee inlining. The current default tier thresholds are 100 for BBQ and 25,000 for OMG. These are counters charged for execution activity, so repeated calls and loop backedges can trigger compilation inside a single macro request. [WebKit tier options](https://github.com/WebKit/WebKit/blob/c80208f1bc27939cb86bd4f0846e7b31bba137a3/Source/JavaScriptCore/runtime/OptionsList.h)

Separate default-tier diagnostic runs logged these JITDump code loads. The short run ends after startup and one expansion. The hot run has 1,200 warmup expansions and 6,000 timed expansions. Counts cover loaded code versions, including OSR entries where present, so they can exceed the number of distinct functions.

| Case | Short BBQ / OMG loads | Hot BBQ / OMG loads |
| --- | ---: | ---: |
| Stringify | 670 / 28 | 1,148 / 671 |
| Foundation | 686 / 23 | 1,082 / 625 |
| Testing | 1,138 / 36 | 1,756 / 918 |
| MMIO | 1,068 / 74 | 1,713 / 909 |

On Testing, the latter half of each profile attributed 97.1% of main-thread user cycles to OMG code in the default run, 96.7% to BBQ code in the BBQ-only run, and 93.0% to IPInt symbols in the interpreter run. The IPInt samples cluster around `local.get` (15.2%), `i32.const` (6.6%), `local.tee` (6.0%), call preparation (5.8%), and `local.set` (4.5%). These percentages describe cycles sampled in the handlers, including dispatch, and do not count the frequency of Wasm instructions.

| Testing function | Module function index | BBQ-only cycles | Default cycles |
| --- | ---: | ---: | ---: |
| `swift_nonatomic_release` | 84683 | 4.4% BBQ | 3.9% OMG |
| `dlmalloc` | 86483 | 2.3% BBQ | 3.0% OMG |
| `dlfree` | 86485 | 3.0% BBQ | 2.4% OMG |
| `_swift_getGenericMetadata` | 85293 | | 3.1% OMG |
| SwiftParser `Lexer.Cursor.nextToken` | 2956 | | 2.3% OMG |
| SwiftSyntax `BumpPtrAllocator.allocate` | 7939 | 1.2% BBQ | 2.1% OMG |

MMIO's leading OMG symbol is also `swift_nonatomic_release` (8.4%), followed by String initialization, key-path lookup, and SwiftSyntax traversal. These binaries retain Wasm function names. The vendored Stringify and Foundation binaries expose indices in their JIT symbols. The leading hot symbols were `32440` (6.8%) and `6127` (3.7%) respectively, both in OMG.

### One native code comparison

Testing's `swift_nonatomic_release` is a representative load–test–update pattern. At function-relative Wasm offsets `0x1f–0x39`, the guest loads a 32-bit word at object pointer + 4, stores the word in a local, masks it, compares it, and branches. BBQ folds the constant and branch into native instructions and emits the linear-memory load as `movl 0x4(%r14,%r10,1), %edx`. It then stores the word at `-0x44(%rbp)` and reloads it for uses in later branch blocks. OMG keeps the word in `%edi` across that path, reuses the object index in `%rcx` for the later store, and uses the same pinned linear-memory base in `%r14`. Its own slow path still handles the required checks and calls.

The hot profile recorded 1,488-byte code ranges for both tiers for this function. The slot traffic changed even though the recorded code footprint was the same. The same comparison shows why the idea applies to a translated interpreter. Keeping the loaded word across the mask, branch, and store can eliminate VM slot accesses and several dispatches regardless of how the Wasm local itself is represented.

## Which compilations change wall time

For Testing, I reran hot samples with synchronous compilation to keep eligibility decisions reproducible. Each row is the median of three runs, each with 1,500 untimed expansions and 101 timed expansions. BBQ eligibility stays enabled throughout. The allowlists vary which functions can get their own OMG entry. The ARC and allocator group contains the four release/retain functions plus `dlmalloc` and `dlfree`. The parser and syntax group contains nine sampled lexer, arena, and raw-syntax functions. The module-wide indices are `84683, 84686, 84692, 84697, 86483, 86485` and `2956, 2957, 2961, 2976, 3584, 7939, 15171, 15177, 15226`. Subtract Testing's 14 imported functions for `--omgAllowlist`.

| OMG eligibility | Testing hot median |
| --- | ---: |
| All eligible | 0.389 ms |
| All except `swift_nonatomic_release` | 0.405 ms |
| All except ARC and allocator group | 0.437 ms |
| All except parser and syntax group | 0.430 ms |
| Only `swift_nonatomic_release` | 0.993 ms |
| Only ARC and allocator group | 0.903 ms |
| Only parser and syntax group | 0.858 ms |
| OMG disabled | 0.902 ms |

Removing OMG eligibility for the highest-sampled function adds about 4%, and removing either group adds about 10–12%. Giving OMG only one group recovers little of the roughly 0.51 ms difference between BBQ-only and unrestricted OMG. These changes can affect compilation scheduling, callers, and inlining. In particular, excluding a standalone OMG body does not exclude that body from inlining elsewhere. The results support optimizing patterns shared across many guest functions.

In a separate flag sweep, disabling OMG inlining increased hot Testing from 0.395 to 0.479 ms and MMIO from 0.725 to 1.043 ms. Disabling fast Wasm memory increased them to 0.451 and 0.837 ms. Those switches changed complete runs, so their effects can overlap. The inlining result makes small cross-function regions worth investigating alongside longer sequences within a function.

### Which OMG functions matter in Testing

I ranked the standalone OMG bodies by sampled user cycles in the default hot profile. The 515 bodies that mapped unambiguously to named guest functions formed the ranked list. I removed contiguous groups of ranks from OMG eligibility, then ran the complementary experiment with only the top 8, 32, or 128 eligible. Each cell is the median of three fresh processes, with synchronous tiering, 1,200 warmup expansions, and 101 timed expansions per process. BBQ was available throughout. The order varied between rounds.

| OMG eligibility | Hot median (ms) |
| --- | ---: |
| All eligible | 0.365 |
| BBQ only | 0.823 |
| Only ranks 1–8 | 0.784 |
| Only ranks 1–32 | 0.690 |
| Only ranks 1–128 | 0.486 |
| All except ranks 1–8 | 0.413 |
| All except ranks 9–16 | 0.391 |
| All except ranks 17–32 | 0.397 |
| All except ranks 33–64 | 0.410 |
| All except ranks 65–128 | 0.424 |
| All except ranks 129–515 | 0.454 |

The top eight alone recovered about 9% of the 0.458 ms BBQ-to-OMG gap. The top 32 recovered 29% and the top 128 recovered 74%. Removing ranks 129–515 raised latency by 24%, even with the 128 highest-ranked bodies and all unranked functions still eligible. These effects depend on which other functions are eligible and cannot be added together.

| Standalone OMG body excluded | Module function index | With inlining (ms) | Without inlining (ms) |
| --- | ---: | ---: | ---: |
| None | | 0.365 | 0.459 |
| `swift_nonatomic_release` | 84683 | 0.376 | 0.478 |
| `BumpPtrAllocator.allocate` | 7939 | 0.375 | 0.465 |
| `dlmalloc` | 86483 | 0.374 | 0.469 |
| `dlfree` | 86485 | 0.373 | 0.472 |
| `_swift_getGenericMetadata` | 85293 | 0.373 | 0.465 |
| `RawSyntax.makeLayout` specialization | 15226 | 0.372 | 0.466 |
| `Lexer.Cursor.nextToken` | 2956 | 0.371 | 0.467 |
| `Lexer.Cursor.lexTrivia` | 2957 | 0.371 | 0.471 |

`swift_nonatomic_release` had the largest individual median effect among the eight tested, adding 3% with inlining and 4% without. The order of smaller effects is sensitive to sample variation. Disabling OMG inlining raised the full-eligibility median by 26%. With inlining disabled, removing all eight raised it another 11%, and enabling only ranks 1–32 yielded 0.776 ms versus 0.827 ms for BBQ.

A second sweep grouped matched bodies by symbol family and split the tail into three bands. Its full-eligibility baseline was 0.372 ms. Removing the 147 matched SwiftSyntax bodies cost 14%. Removing the six ARC and allocator functions cost 6%, the 15 SwiftParser lexer bodies 5%, and the other 36 matched SwiftParser bodies 3%. Removing ranks 129–192, 193–320, and 321–515 separately cost 8%, 11%, and 7%. This identifies SwiftSyntax as the largest measured family effect and establishes that the lower-ranked bodies contribute across multiple bands. The allowlist controls an OMG entry for each function; with inlining enabled, that function's code can still run inside another OMG body.

### Which BBQ functions matter in Testing

I repeated the ablation with OMG disabled, ranking 1,219 unambiguously named bodies from the BBQ hot profile. Each value is the median of three fresh processes with synchronous compilation, 240 warmup expansions, and 61 timed expansions. Excluded functions ran in IPInt. A separate JITDump check confirmed that the top-eight allowlist compiled exactly eight BBQ bodies and that the singleton exclusion removed only `swift_nonatomic_release` from the observed BBQ compilation set.

| BBQ eligibility | Hot median (ms) | Share of IPInt-to-BBQ latency reduction |
| --- | ---: | ---: |
| None | 17.284 | 0% |
| Only ranks 1–8 | 14.761 | 15% |
| Only ranks 1–32 | 10.975 | 38% |
| Only ranks 1–128 | 6.195 | 67% |
| All eligible | 0.837 | 100% |

| Excluded from BBQ | Hot median (ms) | Latency increase |
| --- | ---: | ---: |
| `swift_nonatomic_release` (84683) | 1.202 | 44% |
| `dlfree` (86485) | 1.078 | 29% |
| `dlmalloc` (86483) | 1.065 | 27% |
| `swift_release` (84686) | 1.000 | 19% |
| `BumpPtrAllocator.allocate` (7939) | 0.958 | 15% |
| `swift_retain` (84692) | 0.945 | 13% |
| Six ARC and allocator functions | 2.156 | 158% |
| Sampled SwiftParser lexer functions | 2.135 | 155% |
| Sampled SwiftSyntax functions | 3.681 | 340% |
| Ranks 129–1,219 | 6.173 | 638% |

The release singleton cost 0.365 ms when it fell back to IPInt, about 2.2% of the full 16.447 ms IPInt-to-BBQ gap. The latency percentages in the exclusion table use the much smaller full-BBQ baseline. The tail cost 5.336 ms when excluded, even with the top 128 and all unranked functions eligible. The penalties include the tier transition where compiled callers invoke interpreted callees. They measure the end-to-end impact of assigning those functions to IPInt in JSC.

## Implications for WasmKit

JSC's IPInt profile helps explain what baseline compilation removes. WasmKit already translates local and constant operands to internal slots, relinks producers into their destination locals, fuses several compare-and-branch patterns, and uses a direct-threaded call fast path for small frames. Measure the remaining dispatch and slot traffic in **WasmKit's** translated instruction stream before picking new fusions. The same Wasm instruction can have different costs in the two interpreters.

A separate WasmKit profile of the same expand cases confirms where to start. These are main-thread-dominated user cycle samples from the latter half of each run. Symbols were recovered by relinking the same object files and checking that the build ID and native text bytes matched the measured binary.

| WasmKit direct-threaded handler | Testing | MMIO |
| --- | ---: | ---: |
| `internalCopyCall` | 5.3% | 7.4% |
| `internalCopy2Call` | 3.8% | 4.9% |
| `copyStack2` | 3.2% | 4.3% |
| `i32LoadMemory32` | 5.4% | 6.5% |
| `i32Store` | 4.5% | 3.9% |
| `i32AddImm` | 4.5% | 3.7% |

1. **Reduce argument and frame traffic.** `internalCopyCall`, `internalCopy2Call`, and `copyStack2` account for 12–17% of sampled cycles across Testing and MMIO even with the existing fused call handlers. Count producer-to-argument chains and small leaf targets in those calls. Retargeting a producer directly into the call argument slot or inlining a bounded straight-line callee in the internal instruction stream can reduce both copies and frame setup. Keep code growth bounded and preserve the original guest call frames where observable.
2. **Fuse guarded updates to linear memory.** Look for load, mask or add, and conditional branch or store chains in reference counting, allocator metadata, and lexer tables. For cases like a non-atomic load and store of the same address and width, a fixed handler can compute the effective address once, retain the value in a native register, and preserve the guest's load-before-store order and trap behavior. Keep separate checks when memory indices, ranges, or access semantics differ. Compare the dynamic coverage of a handful of generated shapes against changes in dispatch count and instruction-cache pressure.
3. **Keep values live across longer sequences.** Extend the existing integer accumulator lowering to a second bounded temporary where profiles show a value repeatedly spilled and reloaded across independent operations. A more ambitious experiment is a compact register representation for hot basic blocks with explicit liveness at branches and calls. Fixed precompiled handlers can execute common memory, arithmetic, and control-flow sequences assembled by the translator.

WAMR's [fast-interpreter loader](/home/katei/ghq/github.com/bytecodealliance/wasm-micro-runtime/core/iwasm/interpreter/wasm_loader.c:13936) rewrites the previous instruction's output into a local when it can avoid a copy. WasmKit already has the same opportunity in its [local write lowering](../../Sources/WasmKit/Translator.swift#L4677). Wasmtime's [Pulley interpreter](/home/katei/ghq/github.com/bytecodealliance/wasmtime/pulley/src/interp.rs:1582) has fixed, typed compare-and-branch immediates and a [tail-call dispatch ABI](/home/katei/ghq/github.com/bytecodealliance/wasmtime/pulley/src/interp/tail_loop.rs:43). These are implementation examples for keeping translated operands compact and lifting work out of repeated dispatch. They suggest reusable VM instructions for these macro guests and other Swift Wasm programs.
