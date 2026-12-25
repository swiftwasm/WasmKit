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

WAMR's [fast-interpreter loader](https://github.com/bytecodealliance/wasm-micro-runtime/blob/main/core/iwasm/interpreter/wasm_loader.c#L13936) rewrites the previous instruction's output into a local when it can avoid a copy. WasmKit already has the same opportunity in its [local write lowering](../../Sources/WasmKit/Translator.swift#L4677). Wasmtime's [Pulley interpreter](https://github.com/bytecodealliance/wasmtime/blob/main/pulley/src/interp.rs#L1582) has fixed, typed compare-and-branch immediates and a [tail-call dispatch ABI](https://github.com/bytecodealliance/wasmtime/blob/main/pulley/src/interp/tail_loop.rs#L43). These are implementation examples for keeping translated operands compact and lifting work out of repeated dispatch. They suggest reusable VM instructions for these macro guests and other Swift Wasm programs.

## Reusable C continuation catalogs

The catalog compiler currently covers straight-line scalar functions, basic
integer arithmetic, and direct calls that can use the interpreter's existing
frame. Testing and MMIO produced 71,273 eligible bodies before deduplication
and 3,097 distinct catalog entries. I profiled WasmKit VM function entries
over 15 expansions after five warmups for each workload. The checked-in
`continuation-order.json` ranks the 190 Testing and 167 MMIO eligible
functions reached by those profiles. Its indices exclude imports.

The nested sets retained the top 8, the top 32, or all observed eligible
functions per training guest, then deduplicated them by normalized body and
typed dependencies. The broad set retained all eligible functions in both
training modules. To reproduce a subset, take the desired prefix of each
array in `continuation-order.json`, sort each prefix by its defined-function
index to preserve build order, and pass that JSON to `--continuation-order`.
Select both Testing and MMIO as described in `README.md`.

| Catalog | Distinct entries | Native text bytes | Testing VM→AOT / AOT→VM | MMIO VM→AOT / AOT→VM |
| --- | ---: | ---: | ---: | ---: |
| Broad eligibility | 3,097 | 541,193 | 300,374 / 245,127 | 999,092 / 918,999 |
| All profiled | 115 | 20,825 | 300,374 / 245,127 | 999,092 / 918,999 |
| Top 32 per guest | 34 | 5,977 | 283,507 / 236,643 | 996,163 / 917,989 |
| Top 8 per guest | 9 | 1,705 | 145,945 / 145,945 | 656,702 / 656,702 |

Counts are over 101 requests in separately instrumented catalogs. The 115-entry
catalog keeps the broad catalog's observed crossings with 96% less native
text. These counts describe transfers and do not measure the instruction
coverage of the compiled code.


| Hot expansion | Testing (ms) | MMIO (ms) |
| --- | ---: | ---: |
| JSC | 0.373 | 0.707 |
| Whole-module C AOT | 0.523 | 1.046 |
| VM only | 5.155 | 9.811 |
| Broad catalog (3,097 entries) | 5.187 | 9.894 |
| All profiled (115 entries) | 5.696 | 9.840 |
| Top 32 per guest (34 entries) | 5.610 | 9.778 |
| Top 8 per guest (9 entries) | 5.159 | 9.755 |


Each cell is the median of three fresh process medians, with 1,200 warmups
and 101 timed requests per process. The training sweep pinned all engines
to CPU 2 on an AMD Ryzen 9 5900HX. The held-out sweep used CPU 4 for both
modes. WasmKit used the same pipe-backed exchange across modes. JSC used
its in-memory adapter. Timings use a relinked, optimized Swift engine and
Clang 21 native code. Catalog binding and other startup work are outside
the hot interval.

Whole-module C AOT came in at 1.40× JSC for Testing and 1.48× for MMIO. The
mixed catalogs remained around VM latency across configurations and missed
the 2× JSC target for both workloads. The 115-entry configuration took
5.696 ms for Testing and 9.840 ms for MMIO, versus 5.155 and 9.811 ms in
the VM. The smallest catalog also had mixed results across process pairs.

The 115-entry catalog was frozen before the Stringify replay. It installed
109 functions. Nine catalog entries executed, with 13,938 VM→AOT and 10,908
AOT→VM transfers over 101 requests. The hot median was 2.205 ms for VM-only
and 2.204 ms for the frozen catalog. The direction changed across process
pairs. Stringify used the existing interpreter for functions that missed
the catalog. A separate replay compared the complete parsed expansion reply
between the VM and the profiled catalog. The replies matched for Testing,
MMIO, and Stringify.

Lean 4.19.0 checked the nested continuation model. The engine fixture
compared four caller and callee combinations, verified renumbered dependency
matching, and exercised exhaustion and a trap after a visible nested store.
In Clang 21's x86-64 output, both mixed paths use tail jumps for entry and
resume with ordinary guest slots. The typed native path uses a direct machine
call. These inspections cover the fixture's supported call shapes. The
relinked WasmKit suite passed 146 tests in 28 suites, and both CoreMark
binaries validated their checksums.

The most-used native entry in each macro guest was a forwarding wrapper.
In the 101-request diagnostic runs, the hottest entries each made exactly
one interpreter call per native entry. The counts were 114,534 in Testing,
491,365 in MMIO, and 5,555 in Stringify. The linked MMIO wrapper's generated
code loads parameters from their homes, stores them directly in the outgoing
slots, checks stack capacity, initializes the ordinary frame, and tail-jumps
to the interpreter's entry. Its compiled continuation copies the callee's
result into its own caller's result slot and tail-jumps to that caller's
continuation. These high entry counts measure frequent boundary use. The
forwarded work itself still runs in the VM.

## Shrinking from whole-module AOT

A VM-only profile ranked functions by self thread CPU time over 31 expansions
after 20 warmups. Nested guest calls were charged to their own bodies. The
profile used the relinked debug VM, so the percentages are ranking signals
and include the effects of instrumentation. In both guests
`swift_nonatomic_release` ranked first, with 4.08% of observed self time in
Testing and 7.67% in MMIO. Covering 99% of the measured work took 982
functions in Testing and 641 in MMIO.

The full and linker-pruned builds used the same objects with one section
per function. The profiled build additionally applied Clang's size
optimization attribute outside the speed allowlist. All three builds still
execute reachable guest bodies as native code.

| Build | Testing native text | Testing hot median | MMIO native text | MMIO hot median |
| --- | ---: | ---: | ---: | ---: |
| Whole AOT | 29,420,500 B | 0.564 ms | 55,192,372 B | 1.112 ms |
| Linker-pruned | 23,604,275 B | 0.569 ms | 46,822,915 B | 1.118 ms |
| Linker-pruned and profiled | 18,875,149 B | 0.590 ms | 36,296,541 B | 1.146 ms |

The final cut reduced native text by 35.8% in Testing and 34.2% in MMIO.
Hot latency increased 4.6% and 3.1% from the same-build whole-AOT baselines.
Complete parsed expansion replies matched for both guests. These are
medians of three fresh processes per mode, with order alternated on CPU 2,
1,200 warmups, and 101 timed expansions. The replay used the relinked
optimized engine and Clang 21.

As a diagnostic I moved Testing function 84744, a scalar leaf representing
0.024% of the recorded VM self time, into a CPU-only WasmKit instance
through the generic callback. Its expansion reply matched. The probe
latency rose from 0.569 ms to 0.779 ms, with 165,302 bridge calls per process
including warmup and setup. This probe measures the generic bridge path.
The direct continuation path and demotion of stateful functions remain
separate work.

## Transferring profiles between Testing and MMIO

For each direction we froze the donor guest's 99%-coverage speed allowlist
and mapped it by exact function name, requiring a unique defined function in
each module. The target build used the resulting indices to select functions
for speed optimization. We used the target's self profile afterward to
measure coverage and build a same-count control. The five artifacts for each
guest keep reachable bodies native. The experiment measures whether codegen
priorities transfer between these guests before moving any selected bodies
back to the VM.

| Donor → target | Functions matched | Target VM self time covered | Same-count target profile coverage |
| --- | ---: | ---: | ---: |
| Testing → MMIO | 947 of 982 | 96.35% | 99.69% |
| MMIO → Testing | 617 of 641 | 85.28% | 96.07% |

Unique exact-name counterparts in the other module account for 98.78% of
MMIO's and 99.22% of Testing's observed VM self time. Requiring the
counterpart to have recorded self time in the donor reduces those shares
to 96.84% and 90.37%, respectively. The name match transfers a ranking to
the target's own compiled bodies. Cross-version transfer and native code
reuse require separate measurements.

| Speed selection | Testing native text | Testing hot median | MMIO native text | MMIO hot median |
| --- | ---: | ---: | ---: | ---: |
| Empty, all bodies size-optimized | 18,521,741 B | 1.249 ms | 35,939,869 B | 2.098 ms |
| Other guest's profile | 18,873,053 B | 0.709 ms | 36,277,101 B | 1.168 ms |
| Target profile, same count | 18,806,669 B | 0.627 ms | 36,350,941 B | 1.104 ms |
| Target profile, 99% coverage | 18,875,149 B | 0.589 ms | 36,296,541 B | 1.123 ms |
| All reachable functions optimized for speed | 23,604,275 B | 0.567 ms | 46,822,915 B | 1.093 ms |

Transferring MMIO's profile cut Testing's latency by 43.2% with 1.9% more
native text than the all-size build. Transferring Testing's profile cut
MMIO's latency by 44.4% with 0.9% more text. The transferred profiles
recovered 86.8% and 93.6% of the latency saved by each target's own
same-count profile, respectively. For both guests the transferred profile
beat the all-size build in all three rounds, and the same-count target
profile was faster in all three. The same-count controls match the number
of speed-optimized functions. Their native text sizes differ slightly from
those of the transferred builds.

The benchmark took medians of three fresh process medians per build, with
1,200 warmups and 101 timed expansions. Rounds alternated execution order on
CPU 2. The replay used the relinked optimized engine and Clang 21. All five
builds per guest produced matching complete parsed expansion replies.

## Held-out guest on a different Swift and SwiftSyntax build

The held-out guest is SwiftSyntax's upstream `AddBlocker` example from
SwiftSyntax 602.0.0 (`4799286537280063c85a32f09884cfbca301b1a1`). We built
the example and its shared diagnostic helper as a WASI command using a
`CompilerPlugin` entry point registered for `AddBlocker`, Swift 6.2.3's
WASI SDK, release `-Osize`, and an 8 MiB guest stack. The experiment used
the linker output with the function name section preserved, before
`wasm-opt`. The replay expands `#addBlocker(1 + 2 * 3)` and expects
`1 - 2 * 3` with a warning and fix-it.

We carried over the Testing and MMIO speed allowlists and mapped them
separately by unique exact function name. The held-out VM profile was
collected after both mappings were fixed. It measures coverage and selects
a separate AddBlocker-trained native control.

| Training profile | Selected functions in AddBlocker | AddBlocker VM self time covered |
| --- | ---: | ---: |
| Testing | 722 of 982 donor selections | 73.52% |
| MMIO | 480 of 641 donor selections | 69.86% |
| AddBlocker | 830 | 99.00% |

About 82% of the held-out guest's VM self time has a unique exact-name
counterpart anywhere in each donor module. Requiring the counterpart to
have recorded self time in the donor reduces coverage to 75.33% for Testing
and 73.83% for MMIO. These instrumented VM measurements serve as ranking
signals for the uninstrumented native benchmark.

| Execution mode | Hot median | Native text |
| --- | ---: | ---: |
| JSC | 0.200 ms | — |
| WasmKit VM only | 2.755 ms | — |
| Whole-module AOT | 0.294 ms | 27,665,947 B |
| Linker-pruned AOT, all for speed | 0.292 ms | 21,601,147 B |
| Linker-pruned AOT, all for size | 0.584 ms | 17,017,204 B |
| Linker-pruned AOT, Testing profile | 0.368 ms | 17,250,308 B |
| Linker-pruned AOT, MMIO profile | 0.388 ms | 17,229,956 B |
| Linker-pruned AOT, AddBlocker profile | 0.301 ms | 17,222,772 B |

The Testing and MMIO profiles reduced hot latency by 37.0% and 33.6%
relative to optimizing every function for size. The improvements held in
all three rounds and cost 1.37% and 1.25% more native text, respectively.
The transferred builds took 1.84× and 1.94× the JSC latency and used about
38% less native text than whole-module AOT. The AddBlocker-trained control
took 1.51× the JSC latency at nearly the same text size as the transferred
builds. Reachable guest functions executed natively in all AOT variants.

JSC, WasmKit VM, and the native variants ran on CPU 2 in the same sweep.
Each value is the median of three fresh process medians with 1,200 warmups
and 101 timed expansions. The order was reversed for the middle round.
WasmKit used the same optimized pipe-backed replay across its modes and
Clang 21 for the native builds. JSC used the in-memory WASI adapter. A
separate correctness replay compared the complete parsed replies across
all eight modes and confirmed the expected rewrite, warning, and fix-it.

### One precompiled accelerator on AddBlocker

The deployment target is a single frozen native catalog that can accelerate
unseen Wasm plugins without generating C or compiling a new shared library
for each plugin. The loader binds compatible entries at instantiation and
uses the interpreter for guest code without a compatible entry. The
per-plugin AOT builds above are a performance reference for that target.

We replayed AddBlocker with the existing 115-entry Testing/MMIO catalog
previously used for the Stringify benchmark. The shared library SHA-256 was
`ef522060efa52c370fc11b085cd7bae0d1d249149a574b4f25986afce3fca850`.
There was no AddBlocker compilation or profile input to the catalog. The
complete parsed expansion reply matched the VM reply.

| AddBlocker mode | Hot median | Installed guest entries |
| --- | ---: | ---: |
| VM only | 2.637 ms | 0 |
| VM with frozen Testing/MMIO catalog | 2.641 ms | 8,617 |

These are medians of three fresh process medians on CPU 2, with 1,200 warmups,
101 timed expansions, and reversed execution order in the middle round.
The catalog was faster in one round. A separate instrumented run exercised
20 catalog symbols, with 246,036 VM-to-native entries and 225,129
native-to-VM transfers over the 101 measured expansions. The number of
installed entries measures compatibility at load time. It does not measure
how much hot interpreted work was replaced. The deployment benchmark still
needs a repeatable latency win with the same frozen artifact.

### Checked memory and structured-control catalog

We froze a 294-entry Linux x86-64 catalog from the Testing and MMIO VM
self-time profiles. The catalog includes checked memory32 loads and stores
and structured bodies without split calls. Its native text measured 73,858
bytes. The shared library SHA-256 was
`5f29ee2ff95937b80130d83933d9b2f44cf9793a3c810355cb81b7fe4d41eba9`.
The benchmark checked that the library and manifest hashes were unchanged
after running the same artifact against all three held-out guests. The
complete parsed expansion replies matched the VM for each guest.

| Held-out guest | VM hot median | Catalog hot median | VM process median | Catalog process median | Catalog entries installed |
| --- | ---: | ---: | ---: | ---: | ---: |
| Stringify | 2.373 ms | 2.347 ms | 3.362 s | 3.417 s | 144 |
| Foundation | 3.038 ms | 3.099 ms | 4.245 s | 4.370 s | 144 |
| AddBlocker | 3.227 ms | 3.202 ms | 4.496 s | 4.811 s | 9,235 |

The five paired rounds alternated mode order on CPU 2, with 1,200 warmups
and 101 timed expansions per process. The process medians additionally
include Wasm loading, catalog binding, and startup, as well as replay
driver overhead. The catalog's mixed hot timings and increased process
medians leave the deployment speedup unproven. These measurements precede
support for bulk memory, nonempty VM frame images in called functions, and
direct links between compatible native entries.

We then reused the same unchanged 294-entry catalog with the newer binder
that initializes nonempty VM frames through the regular call handler and
links compatible native entries directly. Three alternating process pairs
preserved the full replies again. The binder installed 260 functions in
Stringify and Foundation, and 16,894 in AddBlocker. The catalog produced
lower hot latency in only one of three pairs for each guest. The medians including
startup were 2.955 s versus 2.877 s for Stringify, 3.643 s versus 3.537 s for
Foundation, and 3.968 s versus 3.773 s for AddBlocker.

### Broader catalogs and eager binding

Three frozen catalogs were compared with VM-only using the direct-link
binder, before on-demand binding and target frame offsets. The bulk-memory
catalog added checked `memory.copy` and `memory.fill`. A second variant
excluded short forwarding bodies from the training list. The structured-call
catalog additionally resumed native bodies across branches and loops. Only
Testing and MMIO guided selection. Catalog hashes were unchanged and the
full expansion replies matched across all five plugins.

| Catalog | Guest | Change in hot median | Change in process median |
| --- | --- | ---: | ---: |
| Bulk memory, 300 entries | Testing | −7.7% | −3.3% |
| | MMIO | −1.8% | +0.5% |
| | Stringify | +0.4% | +2.1% |
| | Foundation | +0.3% | +2.3% |
| | AddBlocker | −0.7% | +7.3% |
| Short forwarders excluded, 194 entries | Testing | −8.9% | −6.5% |
| | MMIO | −4.7% | −4.0% |
| | Stringify | −0.7% | +2.6% |
| | Foundation | +6.6% | −0.7% |
| | AddBlocker | −6.3% | +0.8% |
| Structured calls, 385 entries | Testing | −12.3% | −7.1% |
| | MMIO | −12.0% | −8.5% |
| | Stringify | +0.1% | +3.2% |
| | Foundation | +0.6% | +2.9% |
| | AddBlocker | −1.3% | +7.9% |

Each figure uses the median of three alternating process pairs on CPU 2.
Each hot median uses 101 requests after 1,200 warmups. Negative changes in
the table indicate shorter times. The training workloads benefit from the
broader native coverage. The held-out runs still provide no catalog with a
repeatable end-to-end speedup across the plugins.

### On-demand binding

The same 385-entry structured-call catalog was frozen for six balanced
rounds of VM-only, eager binding, and binding at first execution. The
catalog and manifest hashes were unchanged. The complete expansion replies
matched for each plugin and mode.

| Guest | VM / eager / on-demand hot median | VM / eager / on-demand process median | Eager / on-demand installed |
| --- | ---: | ---: | ---: |
| Stringify | 2.510 / 2.541 / 2.529 ms | 3.610 / 3.750 / 3.641 s | 1,065 / 100 |
| Foundation | 3.179 / 3.199 / 3.192 ms | 4.480 / 4.636 / 4.478 s | 1,077 / 79 |
| AddBlocker | 3.322 / 3.236 / 3.229 ms | 4.596 / 4.998 / 4.564 s | 23,048 / 342 |

On-demand binding reduced the hot AddBlocker median by 2.8% and the process
median by 0.7% relative to the VM. Every AddBlocker process pair favored
on-demand binding. The other two guests had no repeatable process gain.
These runs preceded direct linking at the first call to a lazy callee.

Binding typed scalar globals to the target instance expanded the donor
catalog to 989 entries. The original compiler cloned structured bodies for
each resume, producing 459.7 MB of C. Sharing a single body across its
resume entries reduced this to 10.7 MB for the same 989 entries. The
compiled libraries weighed 2.43 MB and 2.22 MB, respectively.

### Global dependencies and lazy call linking

We froze the 989-entry shared-body catalog built from the Testing and MMIO
profiles. Its library SHA-256 was
`bd2ba57d3cded8a75e99f0093b734e35a89b1e315153ef4bbc8b473705c5cb5a`.
The benchmark fixed the library and manifest hashes and compared the full
expansion replies before timing. The runtime also linked compatible native
callees directly when a lazy call first compiled them.

| Held-out guest | VM / on-demand hot median | VM / on-demand process median | On-demand installed |
| --- | ---: | ---: | ---: |
| Stringify | 2.031 / 2.055 ms | 2.933 / 3.014 s | 100 |
| Foundation | 2.612 / 2.663 ms | 3.620 / 3.800 s | 79 |
| AddBlocker | 2.666 / 2.524 ms | 3.728 / 3.652 s | 460 |

These are medians from three fresh processes per mode on CPU 2, with
1,200 warmups and 101 timed expansions. Each round rotated VM-only,
eager, and on-demand binding order. AddBlocker finished sooner with
on-demand binding in all three pairs. Stringify and Foundation had the
same number of installed entries as with the 385-entry catalog.

A separate metadata experiment re-encoded the same descriptors as hexadecimal
instruction strings. Compiled library bytes and decoded descriptors were
identical. A decoder microbenchmark took about 32 ms with hexadecimal
strings and 72 ms with JSON byte arrays. Deployment comparisons need fresh
processes with short replays to measure the effect on startup directly.

### One indexed catalog across five held-out plugins

We froze a single Linux x86-64 catalog with 1,583 entries. Only Testing,
MMIO, and the NodeInventory donor compiled with Swift 6.0.2 and 6.2.3
contributed profiles or native code. The indexed manifest was 2,010,445
bytes and the native library was 3,916,040 bytes, with 1,895,359 bytes of
native text.

| Held-out guest | VM hot median | Catalog hot median | Hot latency saved | Process time saved in the repeated replay | Extra process time for one expansion |
| --- | ---: | ---: | ---: | ---: | ---: |
| Stringify | 2.381 ms | 2.243 ms | 5.8% | 4.0% | 27.4 ms |
| Foundation | 2.890 ms | 2.726 ms | 5.7% | 4.5% | 26.6 ms |
| AddBlocker | 3.130 ms | 2.993 ms | 4.3% | 3.6% | 32.9 ms |
| CaseDetection | 36.831 ms | 30.284 ms | 17.8% | 16.3% | 25.7 ms |
| KeyNames | 4.747 ms | 3.660 ms | 22.9% | 12.8% | 24.9 ms |

Each repeated replay used six fresh process pairs in alternating order.
Stringify, Foundation, and AddBlocker used 1,200 warmups and 101 timed
expansions. CaseDetection and KeyNames used 80 warmups and 61 timed
expansions. KeyNames ran on CPU 12 and the other guests ran on CPU 2.
The catalog reduced hot latency and total process time in all 30 pairs.
The single-expansion column used ten pairs per guest with zero warmups.
The VM finished sooner in all 50 single-expansion pairs.

The full parsed expansion replies matched in all five cases. CaseDetection
used Swift 6.2.3 and the SwiftSyntax CaseDetection example. The independent
[KeyNames fixture](Fixtures/KeyNames) used Swift 6.2.0 and SwiftSyntax
`602.0.0`, which resolves to the revision also used by the Swift 6.2.3 donor.
We sealed the catalog before building KeyNames and replayed it using the
packaged files with no compiler on `PATH`.

SHA-256 checks before and after all sweeps confirmed that the same manifest
(`f080496f0b96b867075937a7a9c79a0118efbf6a331d8204fd3194f50ddcdef8`)
and library
(`d1ff22682292672a10946857ea941f6708934aab9032619da781e6133724765d`)
served all five guests.

In a separate 12-round Stringify single-expansion replay on CPU 15, the
same library took 414.8 ms per process with compact JSON metadata and
347.9 ms with indexed metadata. Both formats installed 189 entries.
VM-only took 319.9 ms. Indexing reduces the one-time cost of loading the
accelerator. The remaining binding cost still dominates a one-expansion
process.

### JSC target on the held-out plugins

The JSC comparison ran the shipped 1,583-entry catalog, VM-only WasmKit,
and default JSC on CPU 2. Each cell is the median of three fresh process
medians. Stringify and Foundation used 1,200 warmups. The other guests used
300 warmups. Each process timed 101 expansions. The full expansion replies
matched across all three engines.

| Held-out guest | VM-only | Shipped catalog | JSC | Catalog / JSC |
| --- | ---: | ---: | ---: | ---: |
| Stringify | 1.937 ms | 1.867 ms | 0.160 ms | 11.68× |
| Foundation | 2.533 ms | 2.361 ms | 0.198 ms | 11.92× |
| AddBlocker | 2.598 ms | 2.491 ms | 0.229 ms | 10.90× |
| CaseDetection | 31.811 ms | 27.152 ms | 2.141 ms | 12.68× |
| KeyNames | 4.464 ms | 3.490 ms | 0.378 ms | 9.24× |

Reaching twice JSC’s latency across these guests would require removing
82–87% of the VM-only expansion time. We scanned every function in the
four donor binaries for instruction shapes shared with the held-out VM
self-time profiles. After normalizing call and global indices, matching
shapes accounted for 26–57% of sampled self time. Normalizing integer
constants, memory immediates and local indices as well raised the estimates
to 30–100%, with Stringify at 46% and Foundation at 39%. This shape probe
ignores type and binding constraints and overcounts the usable matches.
Increasing the whole-function catalog from these donors has limited room
to close the gap.

#### Trap and indirect-call candidates

The same four training inputs produced a 2,394-entry catalog after adding
the existing VM trap handler at native `unreachable` sites. A second
candidate also routed `call_indirect` through the VM's table lookup and
signature check. It had 3,241 entries, a 9.7 MB manifest, and an 18.5 MB
library. Both candidates preserved the full replies and used the same
unchanged files across all five guests.

| Held-out guest | VM-only | Indirect-call catalog | JSC | Catalog / JSC |
| --- | ---: | ---: | ---: | ---: |
| Stringify | 2.283 ms | 1.993 ms | 0.239 ms | 8.32× |
| Foundation | 2.771 ms | 2.519 ms | 0.261 ms | 9.66× |
| AddBlocker | 2.831 ms | 2.697 ms | 0.241 ms | 11.18× |
| CaseDetection | 34.979 ms | 26.565 ms | 2.289 ms | 11.61× |
| KeyNames | 4.495 ms | 3.249 ms | 0.375 ms | 8.67× |

Each candidate sweep used three fresh processes per guest and engine on
CPU 2, with 300 warmups and 101 measured expansions. The trap-only
candidate also missed the 2× gate on all five guests. In a separate
six-round comparison with the same runtime and replay settings on CPU 15,
the shipped, trap-only, and indirect-call catalogs took 2.128, 1.997,
and 1.928 ms on Stringify and 2.700, 2.586, and 2.591 ms on Foundation.

The indirect-call catalog matched function keys and call signatures
covering 26–53% of the VM self-time samples across the five guests.
Additional linker checks can narrow the set further. In a separate
KeyNames replay of the indirect-call catalog, 80% of sampled user cycles
were still in the WasmKit executable and 16% in the catalog library.
The archive documented above remains the shipped accelerator.

An AddBlocker reference sweep used the existing whole-module native
library and 1,200 warmups, with three fresh processes and 101 timed
expansions per engine on CPU 2. Its median was 0.297 ms against JSC’s
0.198 ms and the reusable candidate’s 2.636 ms. All three replies matched.
The whole-module library is specific to AddBlocker. This reference
measures the remaining gap between reusable execution and fully native
execution on the same guest.

#### Bound-integer-literal candidate

The literal-binding variant included exact entries and entries that read
the target guest's integer literals from the linked operand stream. Four
donor binaries produced 5,395 entries in one frozen catalog. It contained
a 17.4 MB indexed manifest and a 34.6 MB library. The replay used three
fresh processes per cell, 300 warmups, and 101 timed expansions on CPU 2.
All five full replies matched across VM-only, JSC, and the mixed replay.

| Held-out guest | VM-only | Bound-literal catalog | JSC | Catalog / JSC |
| --- | ---: | ---: | ---: | ---: |
| Stringify | 2.358 ms | 1.917 ms | 0.238 ms | 8.07× |
| Foundation | 2.943 ms | 2.610 ms | 0.283 ms | 9.22× |
| AddBlocker | 3.121 ms | 2.841 ms | 0.268 ms | 10.58× |
| CaseDetection | 36.135 ms | 27.499 ms | 2.399 ms | 11.46× |
| KeyNames | 5.176 ms | 3.156 ms | 0.455 ms | 6.93× |

Matching function keys and call signatures accounted for 44%, 31%, 33%,
66%, and 87% of the five VM self-time profiles respectively. In a separate
KeyNames replay, 48% of sampled user cycles were in the catalog and 47%
were in the WasmKit executable. The slow internal-call handler alone
accounted for 10% of sampled cycles. All five guests still missed the
2× gate.

The same catalog was replayed with the existing VM regions enabled for
interpreted functions. Enabling regions preserved every expansion reply.
On CPU 12, three paired processes per guest gave hot medians of 2.861
versus 2.828 ms for Stringify, 3.554 versus 3.652 ms for Foundation, 2.679
versus 2.679 ms for AddBlocker, 31.092 versus 31.507 ms for CaseDetection,
and 3.025 versus 3.124 ms for KeyNames. The combined mode stays opt-in.

#### Native frame initialization and matching limits

Skipping interpreter-only constant initialization for native entries used
the same frozen 5,395-entry catalog. The CPU 2 replay used three fresh
processes per cell, 300 warmups, and 101 timed expansions. All full expansion
replies matched across VM-only, the mixed runtime, and JSC.

| Held-out guest | VM-only | Mixed runtime | JSC | Mixed / JSC |
| --- | ---: | ---: | ---: | ---: |
| Stringify | 2.578 ms | 2.064 ms | 0.274 ms | 7.53× |
| Foundation | 3.134 ms | 2.773 ms | 0.325 ms | 8.52× |
| AddBlocker | 3.302 ms | 3.098 ms | 0.295 ms | 10.51× |
| CaseDetection | 39.700 ms | 28.984 ms | 2.651 ms | 10.93× |
| KeyNames | 4.904 ms | 2.763 ms | 0.418 ms | 6.61× |

The table compares the three engines from the same sweep. A paired
frame-on/frame-off run would be needed to isolate the frame change.

The linked-frame candidate used the target's frame offset for bound calls.
The builder produced a 5,296-entry catalog from the same four donors.
All five full replies matched WasmKit VM-only and JSC with the same
300 warmups, 101 samples, three fresh processes, and CPU 2 affinity.

| Held-out guest | VM-only | Linked-frame catalog | JSC | Catalog / JSC |
| --- | ---: | ---: | ---: | ---: |
| Stringify | 2.469 ms | 2.003 ms | 0.249 ms | 8.03× |
| Foundation | 3.196 ms | 2.711 ms | 0.299 ms | 9.07× |
| AddBlocker | 3.251 ms | 2.950 ms | 0.270 ms | 10.94× |
| CaseDetection | 36.838 ms | 26.789 ms | 2.385 ms | 11.23× |
| KeyNames | 4.900 ms | 2.688 ms | 0.399 ms | 6.74× |

A separate single-expansion check used an empty command search path and
traced process execution. The only program executed was WasmKit. Each
guest installed 537–1,003 native entries, matched its full VM reply, and
left both catalog file checksums intact.

A separate 3,500-expansion profile attributed 88.7% of Foundation's user
cycles and 86.5% of AddBlocker's to the WasmKit executable. The native
catalog accounted for 7.6% and 10.7% respectively. These figures discard
the first 20% of each recording. Among the remaining samples, direct
copy-and-call handlers accounted for 8.6% and 9.1%, and the scalar
memory32 load and store handlers accounted for 8.8% and 9.3%.

The 5,477-entry candidate added 181 variants that inline small integer
callees to the linked-frame catalog. Callers with a matching inline variant
accounted for at most 0.61% of the five VM self-time profiles. Four paired
processes per guest on CPU 10 gave median changes of −1.17% for Stringify,
−0.33% for Foundation, +1.01% for AddBlocker, −1.02% for CaseDetection,
and +0.76% for KeyNames. All full replies matched. Each process used
300 warmups and 101 timed expansions. The inline catalog occupied 38.5 MB,
up from 34.6 MB for the linked-frame catalog. In a separate CPU 2 sweep
against JSC, the catalog took 7.78× JSC's median time for Stringify, 8.81×
for Foundation, 10.59× for AddBlocker, 11.17× for CaseDetection, and 6.34×
for KeyNames. All five full replies matched JSC, and the process-execution
check verified the same catalog was usable without invoking a compiler.

The straight-line direct-resume build changed 926 native entries while
preserving the same decoded catalog entries and their order. All 158
WasmKit tests passed. The separate CPU 2 sweep matched all full replies
and produced JSC ratios of 8.07×, 9.06×, 10.91×, 11.03×, and 6.42× in
the same guest order.

A separate scan allowed leaves with integer loads from private memory32,
no writes or calls, and up to
192 bytes of Wasm. It searched all four donors for exact leaf keys and
counted their callers with catalog body keys. This optimistic estimate
stayed below 1% on Stringify, Foundation, and AddBlocker and reached
3.73% on CaseDetection and 5.40% on KeyNames.

Scanning every function in all four donors, including functions absent
from their profiles, gave the following upper bounds for whole-function matching.
The comparison uses exact or literal-bound caller keys before checking
the call targets, globals, or eligibility for native lowering. The
percentages are shares of VM self time, rather than measured speedups.

| Held-out guest | Current catalog keys | All donor keys |
| --- | ---: | ---: |
| Stringify | 43.72% | 47.40% |
| Foundation | 31.12% | 36.88% |
| AddBlocker | 32.50% | 34.97% |
| CaseDetection | 66.01% | 74.90% |
| KeyNames | 86.54% | 99.81% |

The first three guests still spend most of their VM self time in bodies
with no matching whole-function key in these donors.

#### Reusable regions inside unmatched functions

An offline region prototype takes prefixes of lowered interpreter code.
It matches instruction handlers and the equality relationships among their
frame slots. The generated Clang code reads offsets, constants, and branch
targets from the validated guest's interpreter stream. It dispatches
directly to the original target on a taken edge or to the original next
instruction on fallthrough. A matched function can still use ordinary
interpreter code around the regions.

A 256-region pack trained on the interpreted portions of mixed Testing and
MMIO replays matched 420 of 11,201 sampled starts in Foundation and 464 of
11,233 in AddBlocker. Training a 900-region pack on VM-only replays of all
four donors gave 1,612 and 1,501 matches respectively. Neither held-out guest
contributed training data. The denominator includes samples where the
interpreter PC could not be decoded. These are prospective matches before
resolving overlaps during translation.

Addressing frame operands with their existing byte offsets removed signed
division from the generated handlers. A representative two-store handler
shrank from 184 to 126 bytes, and the 900-region library shrank from
780 kB to 612 kB. A differential harness checked branch targets, frame
contents, memory effects, accumulator values, and the location of a trap.
The byte-offset build passed all 21,600 cases, including 10,737 memory traps.

The first optimized paired replay used the same runtime and frozen
catalog for both modes. The variant enabled the 900 external regions
alongside built-in regions. Four alternating fresh-process pairs ran on
CPU 10 with 300 warmups and 61 timed expansions in each process. All full
replies matched before timing.

| Held-out guest | Built-in regions alone | With external regions | Median change |
| --- | ---: | ---: | ---: |
| Stringify | 2.122 ms | 2.010 ms | −5.3% |
| Foundation | 2.960 ms | 2.758 ms | −6.8% |
| AddBlocker | 3.112 ms | 2.994 ms | −3.8% |
| CaseDetection | 30.658 ms | 29.891 ms | −2.5% |
| KeyNames | 3.126 ms | 3.136 ms | +0.3% |

A separate process trace used the same frozen manifest and shared library
for all five guests in the diagnostic runtime. Each reply matched VM-only
execution, WasmKit was the only executed program, and both hashes stayed
unchanged.

Expanding the generator to cover copies, constants, comparisons,
accumulator branches, and scalar globals raised prospective matched
starts to 1,797 in Foundation and 1,601 in AddBlocker at the same
900-region budget. A 4,096-region pack raised them to 2,777 of 11,201
(24.8%) and 2,511 of 11,233 (22.4%), respectively. It used the same four
donors. The expanded 900-region library passed 21,600 differential cases,
including 9,797 memory traps. A separate scan found an internal backedge
in just 54 Foundation and 33 AddBlocker samples within the supported
12-instruction windows. These sample counts do not capture larger loops
or measure replay latency.

#### Donors from Swift build outputs

The shipped input set used the two NodeInventory donors after an
explicit `wasm-opt -Os` pass. We added the Swift build outputs from before
that explicit pass as training inputs. Matching exact or literal-bound
body keys against every function in those inputs raised CaseDetection's
prospective VM self-time coverage from 74.9% to 99.9%. AddBlocker remained
at 35.0%. This scan includes candidates that may fail dependency and
lowering checks.

We appended 595 new native entry identities selected from VM profiles of
the raw donors. In a four-pair CPU 4 replay with 100 warmups and 101
timed expansions, CaseDetection's median dropped from 29.620 to
22.861 ms (22.8%). Installed entries rose from 906 to 1,027 and the full
replies matched. One candidate process measured 36.861 ms during
concurrent builds. The other three ranged from 22.476 to 23.051 ms.
The catalog covers 84.7% of CaseDetection's VM self time by body key,
up from 66.0%. These results isolate the donor change with region
activation disabled in both arms.

We broadened the raw donor profiles with independent expressions
containing declarations, interpolation, and control flow. The additional
profiles contributed 714 more entry identities. We linked those entries,
the earlier raw entries, and the 4,096-region pack with the original
catalog in a single shared library. The 4,096-region library separately
passed all 98,304 differential cases, including 43,376 memory traps.
With the combined catalog frozen, all five held-out expansion replies
matched VM-only execution in the diagnostic runtime. The replay used an
empty compiler search path, recorded only a WasmKit process execution
for each expansion, and preserved both catalog hashes.

#### Release replays with 900 external regions

The release gate ran each engine in three fresh processes with 300 warmups
and 101 timed expansions per process. It checked full replies against
VM-only execution and JSC and verified the frozen catalog hashes before
and after the run. Each configuration used one catalog across all five
guests. The runs used different CPUs and runtime builds, so the columns
report each configuration's ratio to its own JSC baseline.

| Held-out guest | 900 regions, catalog / JSC | 900 regions plus 595 raw-donor entries, catalog / JSC |
| --- | ---: | ---: |
| Stringify | 7.26× | 7.80× |
| Foundation | 8.33× | 7.60× |
| AddBlocker | 9.66× | 9.41× |
| CaseDetection | 10.58× | 8.49× |
| KeyNames | 6.74× | 6.75× |

The 900-region configuration spent 16.5% of sampled user cycles in
external region handlers on AddBlocker and 20.2% on Foundation after
discarding the first fifth of each recording. Same-instance call handlers
accounted for about 16% and 14%, respectively. Indirect-call target
preparation accounted for another 3.3% and 2.8%. The 2× gate still
requires removing about 70–81% of total median expansion time in this
configuration.

#### Release replay of the combined catalog

The combined 6,605-entry catalog and 4,096-region pack ran on CPU 4
using the same three-process gate. The catalog hashes and full replies
matched. Median expansion time improved by 17–44% over VM-only. The
under-2× JSC target remained unmet on every guest.

| Held-out guest | VM-only | Combined catalog | JSC | Catalog / JSC |
| --- | ---: | ---: | ---: | ---: |
| Stringify | 2.560 ms | 1.779 ms | 0.265 ms | 6.71× |
| Foundation | 3.278 ms | 2.216 ms | 0.330 ms | 6.73× |
| AddBlocker | 3.361 ms | 2.787 ms | 0.302 ms | 9.23× |
| CaseDetection | 40.304 ms | 22.682 ms | 2.771 ms | 8.19× |
| KeyNames | 5.024 ms | 2.830 ms | 0.433 ms | 6.54× |

In a separate paired replay on CPU 10, we isolated the change from 900
to 4,096 regions by using the same runtime and whole-function catalog
entries in both arms. Four alternating process pairs used 300 warmups
and 61 measured expansions per process. The medians fell by 3.1% on
Stringify, 4.3% on Foundation, 4.2% on AddBlocker, 2.5% on
CaseDetection, and 1.3% on KeyNames. All full replies matched.

#### Isolating the Swift 6.2.3 linker output

The Swift 6.2.3 Clang driver already runs `wasm-opt -Os` when linking a
Wasm executable with `-Os`. That automatic pass explains a large
structural difference between the NodeInventory training binary and the
AddBlocker holdout, despite their shared Swift and SwiftSyntax versions.
NodeInventory's Swift build output had 33,903 functions and one global.
Replaying only the `wasm-ld` job printed by Clang's `-###` option on the
same NodeInventory object files produced 89,380 functions and 8,735
globals. The held-out AddBlocker binary had 89,403 functions and 8,740
globals. NodeInventory supplies the training code and profiles for the
linker-only experiment. AddBlocker supplies the held-out replay.

An opcode-and-operand scan weighted by AddBlocker's VM self-time profile
found a prospective match for 10.6% of self time in the optimized
NodeInventory output and 93.8% in the linker-only donor. The scan ignores
integer literal values and call and global operands. It estimates where
to look for compatible bodies. Runtime installation still requires a
validated body key and matching dependency and frame constraints. Four
NodeInventory requests selected 1,877 catalog entries, yielding 1,538
new entry identities after merging with the previous frozen catalog.

Five alternating fresh-process pairs on CPU 6 compared the two catalogs
in the same runtime using 300 warmups and 61 measured expansions per
process. AddBlocker installed 1,425 native functions, up from 903, and
its median fell from 2.644 to 1.848 ms (30.1%). The 8,143-entry catalog
also matched the VM replies on all five held-out guests with an empty
compiler search path. Only WasmKit executed and both catalog hashes
stayed fixed. The separate release gate on CPU 4 used three fresh
processes per engine with 300 warmups and 101 timed expansions each.

| Held-out guest | VM-only | Linker-only entries added | JSC | Catalog / JSC |
| --- | ---: | ---: | ---: | ---: |
| Stringify | 2.489 ms | 1.789 ms | 0.272 ms | 6.58× |
| Foundation | 3.181 ms | 2.361 ms | 0.303 ms | 7.80× |
| AddBlocker | 3.305 ms | 1.880 ms | 0.286 ms | 6.58× |
| CaseDetection | 39.145 ms | 20.667 ms | 2.600 ms | 7.95× |
| KeyNames | 5.132 ms | 2.932 ms | 0.452 ms | 6.49× |

A separate 3,500-expansion AddBlocker profile attributed 31.3% of sampled
user cycles to the new linker-only continuations, 14.5% to the other
catalog continuations, 11.1% to external regions, and 39.2% to the WasmKit
executable after discarding the first fifth of the recording. The sampled
native work alone exceeds the under-2× time budget if it retains its
current cost. More matching and faster native execution both matter for
this guest.

#### Small-frame indirect-call experiment

An experimental handler initialized small frames directly for already
translated Wasm callees in the caller's instance. It checked the live
table slot and signature on every call. The targeted table-mutation
regression passed. Five alternating process pairs on CPU 2 used the same
4,096-region catalog in both arms and checked full expansion replies.
Median changes were −2.1% on Stringify, −1.1% on Foundation, +0.4% on
AddBlocker, −0.1% on CaseDetection, and +0.5% on KeyNames. The x86-64
handler grew from 216 to 596 bytes. The experiment was shelved given the
small and mixed replay changes.

#### Donor-only Clang instrumentation profile

We rebuilt the 1,538 linker-only entries with Clang 21 IR instrumentation
and replayed four NodeInventory training requests. Only those donor
profiles were used to optimize the final library. The final library
contains ordinary native code. The manifest and the other catalog and
region objects matched the previous build.

In six alternating fresh-process pairs on CPU 6, AddBlocker's median
fell from 1.739 to 1.658 ms (4.7%). Every pair favored the profile-guided
library. Both arms installed 1,425 entries and matched the full reply.
The final frozen artifact matched all five held-out replies with an empty
compiler search path, only WasmKit in the process trace, and unchanged
hashes. A separate release replay on CPU 4 measured 6.36× JSC on
Stringify, 6.97× on Foundation, 6.28× on AddBlocker, 8.65× on
CaseDetection, and 6.14× on KeyNames.

For the older vendored guests, optimizing Testing and MMIO offline with
Binaryen 119 `-Os` produced donor modules with one Wasm global each. An
opcode-and-operand scan found prospective matches for 43.4% of
Foundation's VM self time and 40.8% of Stringify's. This scan ignores the
integer literals and call and global operands. Matching the optimizer
stage recovered much less code here than the linker-only NodeInventory
donor recovered for AddBlocker.

#### Specializing short native resumes

For 770 of the linker-only entries, we asked Clang to inline the shared C
body into each fixed resume entry. The experiment capped the number of
resumes at eight and the generated source for each entry at 48 KiB. The
manifest and other entries were identical in both arms. In one sampled
hot function, Clang folded the resume switch and emitted the resumed
operation and return without a host stack frame. That function's object
text grew from 1,434 to 1,515 bytes.

Six alternating process pairs on CPU 4 with 300 warmups and 61 measured
expansions lowered AddBlocker's median from 1.865 to 1.744 ms (6.5%).
Both arms installed 1,425 entries. The final library passed compiler-free
replay and full reply comparison on all five holdouts. A separate
experiment marking the generated frame, code, and memory pointers as
non-aliasing moved AddBlocker's median from 1.860 to 1.850 ms under the
same methodology.

Rebuilding the specialized resumes with profiles from the same four
NodeInventory requests further reduced the paired median relative to the
first PGO catalog. On CPU 4 over six alternating pairs, AddBlocker went
from 1.848 ms to 1.794 ms (2.9%). The combined artifact matched the VM
replies on all five holdouts without running a compiler.
Its release replay measured 5.98× JSC on Stringify, 5.84× on
Foundation, 6.02× on AddBlocker, 8.09× on CaseDetection, and 5.76× on
KeyNames. The paired AddBlocker measurement isolates the effect of
specializing resumes. The JSC sweep measures the complete artifact.

The Binaryen 119 Testing and MMIO variants added prospective matches
beyond the wider donor set. That set already included the original and
optimized NodeInventory variants and the linker-only 6.2.3 output. The
same operand-normalized scan rose from 41.1% to 49.0% of Foundation's VM
self time and from 48.5% to 51.4% of Stringify's.

Profiling those two optimized donors and merging the selected bodies
added 2,132 entries. In five alternating process pairs on CPU 2,
Foundation installed 661 native entries, up from 565, and its median
fell from 2.023 to 1.910 ms (5.6%). The wider artifact reproduced the
full replies on all five holdouts with an empty compiler search path.
Its separate release gate ranged from 6.10× to 8.74× JSC.

#### Linked small-frame initialization

The version 8 catalog can link the target callee's frame image and copy
small images directly in C after the stack check. Empty images require no
copy. Large images, first entry into an uncompiled callee, and stack
exhaustion use the existing VM handlers. The 15 mixed-AOT tests passed,
including nonempty small images, large images, repeated calls, and stack
traps. Lean 4.19 checked the copy-range arithmetic.

In six alternating process pairs on CPU 12, AddBlocker took 2.424 ms
with the previous catalog and 2.423 ms with 1,509 linker-only records
rebuilt for version 8. Both arms installed 1,425 native entries. In
separate 3,500-expansion profiles, the combined sample share of the two
VM internal-call handlers fell from 16.7% to 7.4%. The paired latency
shows that moving the frame work into native code did not improve the
median in this configuration.

Adding short-resume specialization to the linked-frame catalog lowered
the median from 2.451 to 2.288 ms in another six-pair CPU 12 replay.
One candidate process took 3.653 ms. Both catalog variants matched all
five full replies in compiler-free replays.

Sharing a precompiled copy-and-dispatch helper for nonempty images reduced
catalog text by 2.59 MB compared with duplicating the copy at each site.
With the same 1,425 installed entries, AddBlocker took 1.970 ms against
2.019 ms for the legacy catalog in six alternating CPU 12 pairs. The
empty-image case dispatches directly. All five holdouts reproduced their
full replies with an empty compiler search path. A generated 521-entry
catalog linked two translation units into one library with one copy of
the helper.

#### Whole-module Foundation control

The same held-out Foundation request ran at a median of 0.291 ms with
WasmKit's whole-module C backend and 0.272 ms with JSC (1.07×). The
portable catalog with donor PGO and specialized resumes took 1.956 ms.
The VM, portable catalog, whole-module library, and JSC produced the
same full expansion reply. The comparison used three fresh processes on
CPU 10 with 300 warmups and 101 measured expansions per process.

This control library was compiled from Foundation and can only serve
that binary. Its latency separates the performance of WasmKit's
whole-module backend from the work remaining in the portable catalog.

The analogous Stringify control ran at 0.421 ms against JSC's 0.437 ms
(0.97×), with the portable catalog at 2.408 ms on the same CPU and
request. Each engine produced the same full expansion reply.

#### Coverage and execution cost of continuations

A Foundation-only diagnostic catalog trained on Foundation's own VM
profile installed 1,025 native entries. It took 2.796 ms against 0.606 ms
for whole-module AOT and 0.545 ms for JSC in a separate three-process
comparison. All replies matched. A separate warmed profile with this
catalog attributed 73.7% of sampled user cycles to the catalog library
and 16.1% to the WasmKit executable. The portable catalog had previously
attributed 42.7% to the catalog and 52.1% to the executable. The higher
native coverage leaves substantial execution time inside the
continuations themselves.

A CPU 0 counter run measured 1.594 ms for the Foundation-only catalog
and 0.303 ms for whole-module AOT. Subtracting a separate process with
the same 250 warmup expansions and one timed expansion from each
1,800-sample process gave about 5.46 million versus 2.90 million retired
user instructions per expansion. The continuation path retired 0.89
instructions per cycle and had about 64,000 branch misses per expansion,
compared with 2.49 instructions per cycle and 3,900 misses for whole-module
AOT. In a separate branch-miss sampling run, the catalog library accounted
for 74% of samples. The largest individual contributor was the catalog's
shared continuation body for function 2019, at 6.6% of samples.

An AddBlocker-only diagnostic catalog installed 1,553 native entries.
On CPU 4 it reached 1.570 ms against 3.479 ms for the VM and 0.319 ms
for JSC in three fresh processes with 260 warmups and 101 measured
expansions each. All three full replies matched. The catalog was compiled
from AddBlocker for this diagnostic. Its median still reached 4.93× JSC.

In five profiled expansions, both endpoints of 85.2% of AddBlocker's
guest calls and 26.7% of Foundation's had an exact or bound-literal body
key in the artifact with the Binaryen 119 donors. The measurement uses
body keys before checking the remaining link requirements. About 4.5%
of the Foundation-only profile was spent preparing indirect calls.

#### Earlier Testing donor built with `-Osize`

The October 25, 2024 Testing build at `db37b51` uses the same compiler
revision and size-optimization setting as Foundation. Its complete
binary has prospective opcode-and-operand matches for 97.9% of
Foundation's VM self time and 60.5% of Stringify's. Normalizing immutable
globals and folding constants across the previous donors raised
Foundation's prospective coverage only from 49.0% to 49.2%. The earlier
Testing binary therefore provided a separate source of coverage.

The older Testing binary traps in its startup under the current replay
driver. We ranked its bodies using only its own static call counts. The
selected catalog entries match keys for 83.3% of Foundation's VM self
time and 39.8% of Stringify's. In the Foundation call trace, both
endpoints of 70.9% of guest calls match body keys in the selected donor
alone. These figures precede the catalog's link checks.

Adding 4,838 entries from this donor lowered Foundation's median from
1.944 ms to 1.546 ms and Stringify's from 1.595 ms to 1.503 ms in six
alternating pairs on CPU 4. This build omitted the exact and bound-literal
entries for one very large donor function. The two generated functions
totaled 15.2 MB of C and still occupied a Clang worker after the other
75 batches had finished. The catalog library and index grew from 110.8
MB combined to 166.3 MB. One fixed catalog reproduced the full VM reply
for each of the five held-out plugins. The process trace showed only
WasmKit starting, with an empty compiler search path.

The build including both large entries completed separately. It added
3.8 MB of library code and installed the same number of entries on each
of the five one-request replays. Their full replies also matched.

The five-way gate ran three fresh processes per engine on CPU 0 with
300 warmups and 101 measured expansions per process. Full expansion
replies matched at the gate. The catalog accelerated every guest over
the VM, and every guest exceeded the 2× JSC target.

| Held-out guest | VM median | Catalog median | JSC median | Catalog / JSC |
| --- | ---: | ---: | ---: | ---: |
| Stringify | 2.285 ms | 1.466 ms | 0.235 ms | 6.24× |
| Foundation | 2.982 ms | 1.589 ms | 0.304 ms | 5.22× |
| AddBlocker | 3.180 ms | 1.689 ms | 0.290 ms | 5.82× |
| CaseDetection | 37.448 ms | 20.516 ms | 2.449 ms | 8.38× |
| KeyNames | 4.789 ms | 2.812 ms | 0.429 ms | 6.56× |

#### Locals across native calls

In an AddBlocker experiment, 382 catalog entries kept selected locals in
C temporaries between calls. The experiment applied only to straight-line
entries and wrote back modified locals if the next segment read them.
Six alternating pairs took 1.980 ms with the change and 1.963 ms with the
previous catalog on CPU 4. The candidate reproduced all five replies
without invoking a compiler. This experiment does not change the
checked-in leaf optimization, which keeps its locals in C temporaries
for the entire function and requires no writeback.

Replacing 366 leaf entries in the catalog with the earlier Testing donor
gave the new prologue to 210 entries with non-parameter locals. In six CPU
4 pairs, Foundation took 1.539 ms against 1.563 ms with the original leaf
entries, and Stringify took 1.502 ms against 1.517 ms. The benchmark kept
the original leaf symbols local in the test library and exported their
replacements. All five plugins reproduced their full VM replies without
invoking a compiler.

Specializing the busiest resume in each of 48 large, shared continuation
bodies also left AddBlocker within the previous range. Six alternating
pairs on CPU 12 took 2.412 ms with specialization and 2.407 ms with the
previous catalog. Resume selection used the NodeInventory profile.
Clang reused that profile for unchanged functions and discarded the
stale counts for rewritten wrappers. The specialized library reproduced
all five full replies without invoking a compiler.

#### Inlining small memory leaves

An experimental emitter inlined small scalar callees with loads or
stores after checking their complete body keys. It reserved the original
guest stack space and materialized the callee's frame only on a memory
trap. A regression test exercised eager and lazy catalog binding and
checked the backtrace and the value stored before a later load trapped.

The frozen library added 564 specialized caller entries from Testing
and NodeInventory. In the existing five-expansion traces, 1,445 of
206,503 Foundation calls and 1,070 of 272,955 AddBlocker calls had a
specialized caller match and matching embedded callees. These estimates
precede the full link checks. All five full VM replies matched in
compiler-free replays.

In six alternating CPU 4 pairs against the older Testing catalog,
Foundation went from 1.767 to 1.884 ms, Stringify from 1.588 to 1.644 ms,
and AddBlocker from 1.695 to 1.716 ms. The experiment is preserved on
`experiment/aot-memory-leaves`. The selected catalog retains the original
continuations.

#### Catalog call graph coverage

We audited the same five-expansion VM traces against the 15,113-entry
catalog. The audit checked body keys, direct-call signatures, embedded
typed callees, and global types. The percentages count calls from a
matched caller, divided by all profiled calls. These are prospective
matches before linking.

| Target requirement | Foundation | AddBlocker |
| --- | ---: | ---: |
| Target matches a catalog body | 82.90% | 85.23% |
| Target has no indirect calls and all its immediate callees match | 60.02% | 46.58% |
| Target and all transitively reachable callees match, with no indirect calls | 27.14% | 19.68% |

Requiring the full downstream call graph to be native excludes most of
the calls between prospective native bodies. A typed native call path
that supports transitions back to the VM has substantially more
opportunity than one confined to closed call graphs.

Across the five Foundation expansions there were 6,725 calls from a
matched caller to an unmatched target and 26,070 in the other direction.
AddBlocker had 16,932 and 21,113, respectively. These counts estimate the
boundary traffic if all prospective matches were linked. They exclude
calls where both ends use the same tier.

#### Indexed typed calls in the whole-module control

We recompiled 174 Foundation caller bodies in the whole-module control
with their direct C calls replaced by typed calls through a read-only
function-pointer table. The selected callers accounted for 90.1% of
the edges in the VM profile. The rewrite changed 6,903 static call sites.
The compiled code used indirect machine calls and the full expansion
replies matched the direct-call build and JSC.

In six alternating CPU 4 replays, the direct-call control took 0.303 ms,
the indexed-call control took 0.320 ms, and JSC took 0.306 ms. The indexed
variant had about 5,500 user branch misses per expansion against 3,600
for the direct variant, substantially below the 64,000 measured for the
same-plugin continuation catalog. This control keeps one native instance
and a global function-pointer table. It isolates typed call indirection
while leaving per-instance linking and VM boundary costs for a mixed
replay.

#### Projected Testing profile

We mapped the newer Testing profile to the October 2024 Testing binary
by matching opcode sequences, without using any held-out profile to
select donor functions. The extra 373 catalog entries reproduced all
five full replies without a compiler. In six alternating CPU 4 pairs,
Foundation took 1.567 ms with these entries and 1.569 ms without them.
Stringify took 1.562 ms with them and 1.506 ms without them. The selected
catalog excludes the additional entries.

#### Separate stack and memory alias scopes

We rebuilt the first six catalog batches from the earlier Testing donor
with C `restrict` on the VM stack and linear-memory parameters, keeping
the manifest and all other batches unchanged. The five compiler-free
replays matched the full VM replies. In six alternating CPU 0 pairs,
Foundation took 1.569 ms instead of 1.597 ms, and Stringify took 1.534 ms
instead of 1.507 ms. This change was not enabled.

#### Returning from the VM to a typed caller

An offline fixture enters an interpreted function from typed C using
the ordinary guest stack and validated call record. Its terminal handler
returns to C and supplies the refreshed memory pointer and size. A
trapping callee skips that handler and leaves the error and guest frames
for the existing outer dispatcher. The fixture agreed with interpreted
execution on scalar results, a load after interpreted memory growth, a
store before a trap, the trap's two guest frames, and stack exhaustion
before the callee's first side effect. The linked libraries were prepared
before execution and replayed without a compiler on the search path.

In eight alternating CPU 4 rounds on the optimized runtime, each mode
ran 500,000 iterations with one scalar call per iteration. The median
includes the loop and callee, along with the call and return.

| Call path | Median per iteration |
| --- | ---: |
| VM caller to VM callee | 8.55 ns |
| Catalog continuation to VM callee | 5.21 ns |
| Typed C caller to VM callee and back | 7.59 ns |
| Typed C caller to typed C callee | 1.45 ns |

We also traced five warmed expansions of the three remaining held-out
plugins and applied the same catalog call-graph audit used for Foundation
and AddBlocker. A matched source calling an unmatched target estimates a
potential native-to-VM fallback. The estimates assume body and dependency
matches survive linking and count Wasm-to-Wasm calls only.

| Held-out guest | Both endpoints match | Potential native-to-VM calls per expansion |
| --- | ---: | ---: |
| Stringify | 34.16% | 4,582 |
| Foundation | 82.90% | 1,345 |
| AddBlocker | 85.23% | 3,386 |
| CaseDetection | 78.56% | 30,587 |
| KeyNames | 80.56% | 3,459 |

The scalar fallback costs about 2.4 ns more per iteration than today's
continuation. Its purpose is to preserve the typed caller between VM
calls and make cheaper typed-to-typed calls possible in the rest of the
graph. The fixture does not measure those savings on macro expansions.

A second fixture bound one typed function pointer before execution to
either the C callee or the interpreter adapter. Both bindings used the
same precompiled C code and the same indirect call instruction. In an
eight-round replay, the indexed C callee took 1.34 ns per iteration and
the indexed interpreter adapter took 8.52 ns. The direct fixture modes
in that same replay took 1.35 ns and 7.53 ns, respectively. The added
cost is on the interpreter path in this fixture.

We separately rewrote 475 catalog bodies at 4,307 direct call sites to
keep C locals live across synchronous VM calls. The diagnostic interpreter
used software bounds checking and disabled Wasm exception handling.
The frozen catalog reproduced all five held-out replies with an empty
compiler search path and used the same index as the previous catalog.

| Held-out guest | Original catalog | Synchronous calls |
| --- | ---: | ---: |
| Foundation | 1.427 ms | 1.513 ms |
| Stringify | 1.355 ms | 1.361 ms |
| AddBlocker | 1.445 ms | 1.481 ms |

These were six alternating pairs on CPU 4. The rewritten bodies still
entered callees through the direct-threaded handler convention, including
callees that had a catalog entry. This measures synchronous fallback
and retained locals without typed native-to-native calls in the macro
replay. The diagnostic is preserved on `experiment/aot-synchronous-calls`.

Allowing ordinary load and store alignment hints and static offsets to
vary between the October Testing donor and its holdouts barely changed
the prospective opcode coverage. It remained 60.52% of Stringify's VM
self time and moved from 97.86% to 97.87% for Foundation. This leaves
Stringify's limited code coverage as a separate problem from the call ABI.

Applying Binaryen 109 and 117 with `-Os` to the independent Swift 6.0.2
NodeInventory linker output raised the union of prospective Stringify
body matches from 64.35% to 67.69% of profiled VM self time. The union
also includes the earlier Testing donor and raw NodeInventory output.
Binaryen 119 and 121 added no further matches to that union. Both older
optimizer variants reproduced NodeInventory's own reference reply.
Catalog selection used their NodeInventory profiles.

The frozen addition contained 971 entries and reproduced all five
held-out replies without invoking a compiler. In six alternating CPU 4
pairs, Foundation took 1.332 ms with the addition and 1.354 ms without
it. Stringify took 1.333 ms with the addition and 1.313 ms without it.
The selected catalog excludes these entries.

#### Prebound native entries

An eager linker experiment bound eligible direct callees to precompiled
C entry points. Other callees used the existing interpreter call handler
with a return head that restored the native caller's memory view. The
fixture exercised a linked native call, VM memory growth, a trap with its
guest frames intact, guest stack exhaustion, and recursion through the VM
after the native depth limit.

With two native functions in a scalar loop, the ordinary continuation
path took 3.60 ns per iteration. Calling the native body through the
guest slots took 4.20 ns. Passing the scalar argument and result through
the C ABI took 2.42 ns. These are eight alternating rounds of one million
iterations and include the caller's loop.

The broader scalar artifact rewrote 4,558 bodies with 23,000 linked call
sites across the five donor batches. In the existing traces, prospective
direct calls between linked bodies reached 15.75% of Foundation's edges
and 15.29% of AddBlocker's, but only 0.99% of Stringify's and 1.48% of
CaseDetection's. None of the recorded KeyNames edges had both linked
endpoints. The artifact reproduced all five held-out replies with no
compiler invocation.

In six alternating CPU 0 pairs under the same eager runtime settings,
Foundation went from 1.659 to 1.866 ms, Stringify from 1.739 to
1.818 ms, and AddBlocker from 1.790 to 1.937 ms. A separate Foundation
counter replay measured 6.98 million
retired instructions and 75,000 branch misses per expansion with the
ordinary catalog. The linked variant retired 7.70 million instructions
and had 82,000 branch misses. The faster native call in isolation did
not offset the costs of the mixed implementation.

The broad scalar artifact took 6.05× to 9.18× JSC's median expansion
time across the five holdouts. The version 9 loader and the experimental
catalog builders are on `experiment/aot-linked-native-entries`. The
selected catalog still uses the ordinary continuation ABI.

A guarded variant entered the scalar ABI from the VM only when the
caller had at least one prebound native callee. Native callers could
still reach eligible leaf bodies. Under the same eager settings, the
guard preserved all five replies without invoking a compiler. The
guarded artifact still increased median expansion time in six
alternating pairs per guest.

| Held-out guest | Ordinary catalog | Guarded scalar entry |
| --- | ---: | ---: |
| Foundation | 1.612 ms | 1.711 ms |
| Stringify | 1.761 ms | 1.792 ms |
| AddBlocker | 1.801 ms | 1.933 ms |

The guarded artifact stayed between 5.98× and 9.00× JSC across all five
held-out guests.

A separate profile of the selected catalog attributed 44.43% of
Stringify's sampled user cycles to WasmKit and 45.91% to the catalog
library. CaseDetection spent 38.92% in WasmKit and 54.78% in the library.
Slow direct calls and indirect-call preparation accounted for 8.23% of
sampled cycles on Stringify and 13.07% on CaseDetection. The three
hottest catalog functions we inspected had 90, 255, and 2,274 call
sites. Two included indirect calls. The broad scalar experiment
excluded those bodies because of its size and direct-call limits.

#### Large guest frames in native continuations

The existing frame-image helper handles images up to 128 bytes. A
larger frame goes through the Swift call handler. The experimental
version 10 linker lets the native continuation initialize the complete
target image after the stack check, then tail-dispatches to the callee.
For an uncompiled callee, the ordinary first call still compiles it
and patches the call record before later calls take the native path.
The existing versions retain their frame-size limits. The change is on
`experiment/aot-full-frame-images`.

The focused mixed-AOT suite passed with eager and lazy linking, including
17- and 128-local frames, repeated calls that dirty the reused frame, and
stack exhaustion before the callee can perform a store. A single frozen
library with 13,961 eligible direct call sites reproduced all five
held-out replies without any compiler invocation. A diagnostic build
counted no large copies across the initial expansion replays of
Foundation, Stringify, CaseDetection, or KeyNames. AddBlocker performed
312,065 large copies during startup and the first expansion combined.
Its second expansion added 667 copies. This limits the likely impact
on warmed expansion time with the current catalog.

The optimized 128-local loop ran one million calls per round with the
same native library in both modes. Median time across eight alternating
pairs was 18.01 ns per iteration with the VM slow handler and 19.73 ns
with the native frame copy. In six paired AddBlocker replays, warmed
expansion time rose from 1.853 to 1.898 ms. A separate optimized gate
verified all five complete replies and measured 6.70× to 8.39× JSC for
the large-frame artifact. The experiment remains on its branch.

All six CoreMark runs validated their checksums. Baseline and experimental
medians were 2,381 and 2,336 iterations per second. Individual pairs
varied in both directions, and the first pair overlapped another process
on the same physical core.

Two further CoreMark pairs ran without a competing process on the same
physical core. Their medians were 2,356 iterations per second on the
baseline and 2,355 on the experiment. All four checksums validated.

#### Renumbered local variables

A static scan across twelve independent donor binaries and optimizer
variants compared function shapes against four held-out VM profiles.
Both forms normalize integer literals and the indices of calls and
globals. The second form also maps non-parameter locals by first use
and value type, so changing a local's index or adding an unused local
does not change the match. Parameter indices, function signatures, and
memory operands stay in the comparison.

| Held-out guest | Profiled VM self time with a matching donor shape | After normalizing locals |
| --- | ---: | ---: |
| Foundation | 98.27% | 98.27% |
| Stringify | 68.25% | 68.69% |
| AddBlocker | 93.82% | 93.82% |
| CaseDetection | 99.95% | 99.95% |

These are prospective matches across full donor binaries. Catalog
selection, code generation, and dependency checks can each lower
coverage at runtime. Normalizing local indices recovered less than half
a percentage point on Stringify and changed none of the other three
profiles, so the catalog matcher does not include this normalization.

A separate diagnostic logged which bodies the selected frozen catalog
actually activated during startup and two expansions. All four replies
matched the VM reference. Weighting those installed bodies by the
previous VM-only profiles gives 90.42% for Foundation, 57.66% for
Stringify, 86.92% for AddBlocker, and 86.83% for CaseDetection. This
estimates the original VM work covered by the installed bodies. It
does not measure where the accelerated replay spends its time.

The hottest CaseDetection body missing from the catalog accounted for
2.64% of its profiled VM self time. The body shape matched function
33393 in the independent Swift 6.2 NodeInventory linker output, where
the donor's own profile ranked it 65th. The continuation emitter
rejected that donor body at `i32.div_s`. Ten other audited donor
bodies were rejected at signed or unsigned integer division.
This is a code-generation gap in bodies that already have donor
matches. The diagnostic used the held-out profiles to explain misses
and did not use them to select a shipping catalog.

#### Checked integer arithmetic in native continuations

The version 11 experiment lowers signed and unsigned integer division and
remainder for both scalar widths. It checks division by zero and signed
division overflow before using C arithmetic. Signed remainder returns zero
for the minimum signed value modulo −1. The two exceptional cases tail
dispatch to VM trap handlers. The checked arithmetic support landed in
`d298a079`.

The frozen catalog added 190 variants selected by independent
NodeInventory donor profiles. The optimized runner reproduced all five
held-out replies and invoked no child executable. CaseDetection's
one-request replay activated 1,168 entries, up from 1,145. The added
bodies accounted for 4.52% of its previous VM self-time profile. The
corresponding estimates were 2.93% on AddBlocker, 1.94% on Foundation,
and 0.73% on Stringify. These estimates used matched bodies and their
typed dependencies before replay. Clang emitted a native `idivl` in
the literal-bound variant of the newly covered hot CaseDetection body.

In six alternating process pairs on CPU 8, both arms used the same native
library. The earlier manifest omitted the 190 checked-arithmetic entries.
Each process warmed up with 300 expansions and measured 101.

| Held-out guest | Earlier manifest | Checked integer entries | Checked integer time / JSC |
| --- | ---: | ---: | ---: |
| Foundation | 1.704 ms | 1.645 ms | 5.37× |
| Stringify | 1.823 ms | 1.809 ms | 6.76× |
| AddBlocker | 1.769 ms | 1.659 ms | 5.92× |
| CaseDetection | 22.432 ms | 21.040 ms | 7.93× |
| KeyNames | 2.895 ms | 2.849 ms | 6.70× |

The JSC ratios come from a separate three-process gate that compared full
replies. The paired CaseDetection median fell by 6.2%. Two further
counter pairs on CPU 6 recorded about 5.4% fewer retired user instructions
and 9.8% fewer user branch misses over the whole process with the new
entries. Each process in the counter replay ran 501 expansions,
including warmup. Every guest still exceeds the 2× JSC target.

All 159 WasmKit tests passed, including 16 mixed-AOT tests. The eight
new width/operation combinations
also passed with Clang's integer divide-by-zero and signed overflow
sanitizers enabled. CoreMark checksums validated in both modes, with
medians of 2,280 iterations per second on the base build and 2,248 on
the experiment across two pairs.

Alternating CoreMark controls gave a 1.6% lower median on CPU 0 and a
0.7% higher median on CPU 10. The control builds retired about 168.25
billion user instructions per process, with the largest count difference
below 0.00004%. CoreMark runs entirely in the interpreter in this
comparison.

#### Layout of function tables in the holdouts

All five held-out modules have one local function table. The table is
neither imported nor exported, and the module bodies contain no
`table.set`, `table.grow`, `table.fill`, `table.init`, or
`table.copy` instructions. The table scan detected imports, exports,
and writes in separate test fixtures.

In the earlier call profiles, 11.33% of CaseDetection's recorded
Wasm-to-Wasm calls originated in catalog bodies with a `call_indirect`
and went to a callee that was absent from the caller's direct targets.
The same lower-bound count was 8.41% for Stringify, 7.49% for AddBlocker,
and 6.81% for Foundation. The profiles group events by caller and
callee, so they cannot determine the target distribution at an
individual call site.

#### Cached private-table calls

The first experiment kept the frozen version 11 library and changed only
how WasmKit enters indirect callees. During linking it checked that the
table was private and that the guest could not write it. It then bound
the continuation to a cache with the same two operand slots. A cache hit
requires the same selector and expected signature. The existing VM
handler resolves misses and reports traps. The cache only holds
same-instance targets with a small frame image.

One diagnostic CaseDetection build counted 284,023 hits and 1,434
misses across four additional expansions after the first request. The
instrumented run measured coverage rather than timing. The optimized
runner reproduced all five full replies from the same library with no
compiler invocation.

| Held-out guest | Cache disabled | Swift cache |
| --- | ---: | ---: |
| Foundation | 1.668 ms | 1.675 ms |
| Stringify | 1.860 ms | 1.847 ms |
| AddBlocker | 1.739 ms | 1.693 ms |
| CaseDetection | 22.206 ms | 21.882 ms |
| KeyNames | 2.961 ms | 2.889 ms |

These are six paired warmed process medians on CPU 8. The separate JSC
gate measured 5.56× to 7.84×. In six separate cold pairs, the proof scan
raised CaseDetection's median process wall time from 748 ms to 881 ms
and Foundation's from 683 ms to 801 ms. The Swift implementation remains
on `experiment/aot-private-table-cache`.

All 160 WasmKit tests passed for the Swift-cache experiment.

A second experiment filled the cache with the callee's frame layout and
entry address on a validated miss. A hit initializes the guest frame and
tail-dispatches directly from C. The cold path still uses the same VM
resolver. All five full replies matched with the same frozen catalog
and no compiler invocation. All 18 focused tests passed in both dispatch
modes. Lean checked the packed-key equality, lookup refinement, and
stack-bound arithmetic in `Documentation/Proofs/PrivateTableCache.lean`
on `experiment/aot-private-table-c-dispatch`.

| Held-out guest | Cache disabled | Swift dispatch | C dispatch |
| --- | ---: | ---: | ---: |
| Foundation | 1.749 ms | 1.761 ms | 1.738 ms |
| Stringify | 1.925 ms | 1.909 ms | 1.878 ms |
| AddBlocker | 1.825 ms | 1.798 ms | 1.768 ms |
| CaseDetection | 22.639 ms | 22.028 ms | 21.992 ms |
| KeyNames | 3.068 ms | 3.012 ms | 3.006 ms |

These are six alternating warmed process triples on CPU 8, all using
the C experiment's engine and the same artifact. The separate JSC gate
measured 5.19× to 7.89×. Two CaseDetection counter pairs on CPU 0 retired
7.2% fewer user instructions with the C handler enabled. User cycles
were effectively unchanged and user branch misses increased by 4.0%.

#### Cache invalidation on table writes

The follow-up on `experiment/aot-table-cache-invalidation` registers
the cache with its private table. A scalar write clears its bucket.
Bulk writes clear the affected buckets, bounded by the cache size.
Growth preserves the association between the table and its cache.
This removes the module scan from catalog activation. Lean checked
the refinement after invalidation and the bound on bulk invalidation.

An optimized probe exercised table set, init, copy, growth, and fill
after warming the cache. It matched the expected results with eager
and lazy linking and with either dispatch handler. All five held-out
plugins also reproduced their full replies using the unchanged frozen
catalog and no compiler invocation.

| Held-out guest | Cache disabled | C dispatch with write invalidation | C time / JSC |
| --- | ---: | ---: | ---: |
| Foundation | 1.589 ms | 1.569 ms | 5.06× |
| Stringify | 1.763 ms | 1.752 ms | 6.81× |
| AddBlocker | 1.653 ms | 1.600 ms | 5.77× |
| CaseDetection | 20.726 ms | 19.808 ms | 7.78× |
| KeyNames | 2.852 ms | 2.734 ms | 6.56× |

The first two columns are from six alternating pairs using the same
engine and catalog. Each process warmed up with 300 expansions and
measured 101. The JSC ratios are from a separate three-process gate.
In six cold pairs, CaseDetection's process median was 632.5 ms
disabled and 632.8 ms enabled. Foundation measured 603.2 ms disabled
and 616.1 ms enabled. CoreMark validated on both builds, with medians
of 2,280 iterations per second on the checked-integer base and 2,325
on the experiment.

Two CaseDetection counter pairs on CPU 2 retired 9.4% fewer user
instructions and used 3.6% fewer user cycles with the write-invalidation
variant enabled. User branch misses changed by 0.4%. The counters include
both the 200 warmup expansions and the 301 measured expansions.

The full suite passed all 161 tests for the C dispatcher with the
private-table scan. The benchmarks for write invalidation used
`c37171c1`. A subsequent refinement limits `table.copy` invalidation
to its destination range. An optimized storage probe using the table
implementation checked that writes preserve unrelated buckets and
covered collisions, growth, and bulk writes larger than the cache.
All 161 WasmKit tests passed for the refined write-invalidation build
at `e5bb5fc5`.

#### Standalone continuation resumes

Large native continuation functions dispatch through a shared resume
switch. A resume whose outgoing branches all target labels in its own
segment can execute a separate copy of that segment. The shared body
still serves other resumes and their cross-segment branches. The new
entries recover the same operand base, reload the same incoming stack
slots, and use the existing tail-dispatch ABI.

An offline relink tested this layout with the write-invalidation engine
at `c37171c1`. In each donor group and catalog variant, it selected
the first 16 bodies with at least eight eligible resumes in the donor
manifest order. This replaced 30,222 entries across 410 bodies. The
catalog index was byte-identical and the library grew from 112.7 MiB to
118.8 MiB. All five held-out plugins produced matching full replies
with the frozen artifact and an unusable compiler path. Each trace
recorded only the WasmKit executable.

| Held-out guest | Shared resume bodies | Standalone resumes | Standalone time / JSC |
| --- | ---: | ---: | ---: |
| Foundation | 1.500 ms | 1.482 ms | 5.07× |
| Stringify | 1.676 ms | 1.646 ms | 6.54× |
| AddBlocker | 1.533 ms | 1.485 ms | 5.81× |
| CaseDetection | 18.456 ms | 17.608 ms | 7.29× |
| KeyNames | 2.592 ms | 2.475 ms | 6.25× |

The first two columns are from six alternating process pairs with 300
warmup and 101 measured expansions per process on CPU 8. Both modes
installed the same number of native functions. The JSC gate ran
separately. In two CaseDetection counter pairs on CPU 0, the standalone
layout reduced user branch misses by 12.6%, user cycles by 6.2%, and
retired user instructions by 0.9%. These counters include warmup.
Disassembly of the replacement for `wk_bound_2_45_resume_2` shows the
resume entering its own stack and memory operations directly.

In the separate JSC gate the standalone catalog also took 29% to 52%
less time than the VM across the five requests. Every JSC ratio
exceeded the 2× release threshold. In a warmed CaseDetection profile,
the two shared resume bodies that motivated the experiment fell from
8.7% to 3.1% of sampled user cycles combined. The direct call handlers
and catalog indirect handler together accounted for 19.7% of sampled
cycles in the new profile.

The catalog builder exposes this layout through
`aot --continuation --continuation-split-resumes <path>`. The file maps
training Wasm filenames to arrays of defined-function indices. The
emitter tracks labels and branches during lowering and emits a separate
entry only when all branch targets stay in the segment. In a fixture
with a backward branch across a call, the branch still used the shared
body while a later resume entered its segment directly. Default
generated C matched the baseline byte for byte for that fixture. All
160 WasmKit tests passed.

A separate build with the new emitter selected functions 45 and 122
from the NodeInventory donor. CaseDetection activated both entries
and reproduced its full VM reply with only WasmKit executing. The
latencies in the table above are from the larger offline relink.

#### Repeated spills in standalone resumes

An offline relink removed 12,031 stores from 5,567 standalone resumes.
Each removed store wrote a slot that the segment had loaded and had not
assigned since that load. The catalog index and installed native
function counts were identical to the previous standalone artifact.
All five benchmark replies matched the VM, with WasmKit as the only
executable in each trace. A further ten requests produced seven
matching full replies and three matching guest trap kinds.

| Held-out guest | Standalone resumes | Without repeated spills |
| --- | ---: | ---: |
| Foundation | 1.584 ms | 1.622 ms |
| Stringify | 1.754 ms | 1.726 ms |
| AddBlocker | 1.593 ms | 1.611 ms |
| CaseDetection | 19.878 ms | 19.709 ms |
| KeyNames | 2.634 ms | 2.628 ms |

These are six alternating pairs on CPU 0 with 300 warmups and 101
measured expansions. Two separate CaseDetection counter pairs on CPU 2
retired effectively the same number of user instructions with either
library. The changed library used 1.0% more user cycles and had 1.2%
more user branch misses in those pairs. The selected artifact retains
the original standalone resume code.

#### Local slots initialized by the guest

The catalog already omits the interpreter constant pool from native
entry frames. The experiment at `0412b38c` also trims the leading
locals that the matched guest function never reads or always writes
in its straight-line entry prefix before reading them. It leaves the
parameter area, frame size, and slot addresses intact. A focused test
checks that a conditional write cannot suppress the default value, in
both eager and lazy catalog binding. All 163 WasmKit tests passed on
`experiment/aot-trim-initialized-locals`.

The same engine and standalone catalog ran with the optimization
enabled and disabled. All five held-out plugins reproduced their full
VM replies, and WasmKit was the sole executable in each trace. Ten
additional requests yielded seven matching full replies and three
matching guest trap kinds.

| Held-out guest | Original local image | Trimmed local image | Trimmed time / JSC |
| --- | ---: | ---: | ---: |
| Foundation | 1.535 ms | 1.504 ms | 5.15× |
| Stringify | 1.712 ms | 1.719 ms | 6.67× |
| AddBlocker | 1.518 ms | 1.479 ms | 5.40× |
| CaseDetection | 18.243 ms | 17.521 ms | 6.99× |
| KeyNames | 2.506 ms | 2.432 ms | 5.95× |

The first two columns report six alternating process pairs on CPU 8,
each with 300 warmups and 101 measured expansions. The JSC ratios
come from the separate release gate. The accelerated engine used
30% to 54% less time than VM-only in that gate. Two CaseDetection counter pairs
on CPU 4 retired 2.0% fewer user instructions, used 2.4% fewer user
cycles, and recorded 4.8% fewer branch misses with trimming enabled.

In six cold pairs, Foundation's process median moved from 596.5 to
606.1 ms and CaseDetection's from 621.8 to 623.6 ms. All four CoreMark
controls validated. The two disabled runs averaged 2,428 iterations
per second and the two enabled runs averaged 2,401.

Of the 11,023 catalog entries with a nonempty local image, the
straight-line audit identified 8,152 that could trim it, including
3,994 with an empty result. A separate control-flow audit identified
10,667 entries that could trim their image and 9,014 with an empty
result. A single pass over structured Wasm agreed with a worklist
data-flow analysis across the audited entries. These counts measure
the catalog statically. They motivate encoding the stronger result
offline so the loader can avoid parsing the guest body a second time.
The experimental index contains the stronger counts with the same
native library. The current loader can read that index and reproduce
the CaseDetection reply. Application of the recorded counts still
requires loader support.

#### Native resumes with small branch-reachable groups

The standalone resume layout copied one segment when every outgoing
branch remained inside it. A follow-up relink also copied two- and
three-segment groups whose branches stay inside the group. A wrapper
reloads the operand stack at entry. Branches inside the wrapper keep
the current C operand values. The existing shared body still handles
entries that need larger groups.

The relink selected 10,331 additional resume wrappers in 380 of the
previously selected donor bodies. It kept the same index and grew
the shared library from 118.8 MiB to 121.9 MiB. All five expansion
replies matched the VM, and each trace recorded only WasmKit.

| Held-out guest | Single-segment resumes | With small resume groups |
| --- | ---: | ---: |
| Foundation | 1.498 ms | 1.487 ms |
| Stringify | 1.712 ms | 1.709 ms |
| AddBlocker | 1.509 ms | 1.493 ms |
| CaseDetection | 17.950 ms | 17.599 ms |
| KeyNames | 2.507 ms | 2.472 ms |

The two columns use six alternating pairs on CPU 6 with the
straight-line local trimming engine, 300 warmups, and 101 measured
expansions per process. CaseDetection retired 0.6% fewer user
instructions, used 0.8% fewer user cycles, and had 3.4% fewer user
branch misses in two separate counter pairs on CPU 4.

The opt-in emitter implementation landed at `8d2b0149` after all
161 WasmKit tests passed. Focused tests exercise a back edge within
a copied group and a branch table whose group is too large. A
separate build with the emitter selected two
NodeInventory donor bodies. CaseDetection activated both and
reproduced the full VM reply with only WasmKit executing.

#### Local initialization summaries emitted offline

The implementation at `bfacb278` records a count of locals that
still need initialization in the trusted catalog after analyzing the
validated donor. The loader applies the count after matching the
full function key. Missing or out-of-range counts retain the full
local image. The Swift analyzer agreed with the independent
control-flow calculation across all 11,023 audited entries.
Focused tests cover the default value on a skipped write, a write
in both arms, eager and lazy activation, and older catalog records.
Separate emitter fixtures exercised loop back edges, branch tables,
and traps. All 163 WasmKit tests passed on the offline metadata branch.

| Held-out guest | Full local image | Runtime prefix scan | Offline analysis |
| --- | ---: | ---: | ---: |
| Foundation | 1.598 ms | 1.543 ms | 1.440 ms |
| Stringify | 1.688 ms | 1.731 ms | 1.692 ms |
| AddBlocker | 1.550 ms | 1.516 ms | 1.372 ms |
| CaseDetection | 19.926 ms | 18.924 ms | 17.724 ms |
| KeyNames | 2.781 ms | 2.684 ms | 2.495 ms |

Six alternating triples on CPU 8 used the same frozen library, with
300 warmups and 101 measured expansions per process. The full-image
and offline modes used the same binary. The prefix scan used the
earlier runner. In two separate CaseDetection counter pairs, the
offline mode retired 11.4% fewer instructions, used 10.6% fewer
cycles, and had 10.4% fewer branch misses than the full-image mode.
Removing the second parse had mixed cold process measurements.
The offline mode took 683.9 ms for Foundation and 679.2 ms for
CaseDetection, compared with 681.0 ms and 695.9 ms for the prefix scan.
All four CoreMark checksums validated.

The combined artifact uses the offline counts and the small
resume groups. Frozen hashes were checked before and after the
release gate. All five full replies matched the VM, with WasmKit as
the sole executable in each trace. Seven additional requests
reproduced full replies and three matched guest trap kinds.

| Held-out guest | VM only | Combined catalog | JSC | Combined time / JSC |
| --- | ---: | ---: | ---: | ---: |
| Foundation | 3.422 ms | 1.586 ms | 0.359 ms | 4.42× |
| Stringify | 2.699 ms | 1.878 ms | 0.284 ms | 6.61× |
| AddBlocker | 3.614 ms | 1.569 ms | 0.307 ms | 5.11× |
| CaseDetection | 39.738 ms | 16.765 ms | 2.672 ms | 6.27× |
| KeyNames | 5.373 ms | 2.438 ms | 0.467 ms | 5.22× |

The gate used three fresh processes per guest and engine on CPU 6,
with 300 warmups and 101 measured expansions. The combined artifact
reduced median time by 30% to 58% versus VM-only. Every ratio
exceeded the 2× release threshold. A separate CaseDetection profile
of the combined artifact attributed 5.1% of sampled user cycles to
the cached indirect-call dispatcher, 3.0% to the internal-call
handler, and 2.4% to its slow path.

The runner for this gate did not activate the 4,096-region pack
already present in the shared library. A follow-up at `0683bcac`
activates the trusted pack when a function has no catalog match or
its whole-function entry cannot link. The debug replay reproduced
all five replies without invoking a compiler. A CaseDetection
profile sampled execution in the region handlers, confirming the
pack was used.

#### Activating the native region fallback

The optimized runner at `0683bcac` used the same combined artifact
with and without activating the pack. Six alternating pairs on CPU 8
used 300 warmups and 101 measured expansions per process. The
compiler-free check matched every full reply and verified the frozen
catalog hashes.

| Held-out guest | Whole-function entries only | With the region pack | With regions / JSC |
| --- | ---: | ---: | ---: |
| Foundation | 1.555 ms | 1.582 ms | 4.36× |
| Stringify | 1.931 ms | 1.681 ms | 6.17× |
| AddBlocker | 1.602 ms | 1.517 ms | 4.97× |
| CaseDetection | 19.360 ms | 18.887 ms | 6.17× |
| KeyNames | 2.534 ms | 2.499 ms | 5.28× |

The JSC ratios are from a separate three-process gate on CPU 2. That
gate measured 38% to 60% lower median expansion time than VM-only.
The region fallback runner passed all 163 WasmKit tests in 28 suites.
In six cold process pairs on CPU 4, region activation increased
Foundation's process median from 721.0 to 802.0 ms and
CaseDetection's from 752.4 to 841.1 ms. All four CoreMark runs
validated their checksums. The previous runner averaged 2,026
iterations per second and the new runner averaged 1,998.

An instruction-based sample of CaseDetection's earlier whole-function
catalog run recorded 4,649 samples in the indirect dispatcher and
29 in its slow handler. The first cache-record load had 91 L1 hits
among 133 samples. That distribution points to the hit path and its
dependent loads as the better target for further work on indirect
calls.

#### Result-copy returns in precompiled regions

An offline relink adds 226 return-ending regions selected from
Testing, MMIO, and the two NodeInventory donor profiles. The native
region copies the result and returns directly within one instance.
If the saved continuation needs to restore instance state, it
dispatches to the original VM return handler before copying. The
loader change is at `1d245f20`.

A C fixture exercised 4,096 calls covering both same-instance
returns and the original-handler fallback. Debug replay reproduced
all five full replies without invoking a compiler, and sampled
CaseDetection in the new return-ending regions. Optimized replay
also matched all five replies and verified the catalog hashes. The
extra request set produced seven matching replies and three matching
guest trap kinds.

| Held-out guest | Existing regions | With return fusion | With return fusion / JSC |
| --- | ---: | ---: | ---: |
| Foundation | 1.490 ms | 1.486 ms | 4.70× |
| Stringify | 1.583 ms | 1.581 ms | 6.15× |
| AddBlocker | 1.438 ms | 1.432 ms | 4.56× |
| CaseDetection | 16.034 ms | 16.055 ms | 6.25× |
| KeyNames | 2.264 ms | 2.291 ms | 5.01× |

The pair comparison used the same optimized runner on CPU 8 and six
alternating process pairs per guest. The JSC ratios came from a separate
gate on CPU 2. CoreMark validated its checksums in all four runs. The
existing and return-fusion runners averaged 2,167 and 2,188 iterations
per second, respectively. The small, mixed changes in the paired macro
measurements leave the existing region pack as the candidate.
The return-fusion runner passed all 163 WasmKit tests in 28 suites.

#### Call edges covered by installed native entries

Intersecting the installed whole-function entry indices with the
warmed VM call profiles shows where the catalog covers both ends of a
call. Percentages are weighted by call count and exclude host
endpoints. This census measures coverage on the VM profile. The
actual mixed-tier call path still depends on which call sites link.

| Held-out guest | Installed functions | Profiled guest calls | Both installed | Only caller installed | Only callee installed | Neither installed |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1,064 | 206,503 | 86.52% | 2.17% | 10.34% | 0.97% |
| Stringify | 1,033 | 173,332 | 35.13% | 13.25% | 34.20% | 17.42% |
| AddBlocker | 1,464 | 272,955 | 89.73% | 4.60% | 4.85% | 0.82% |
| CaseDetection | 1,170 | 3,146,260 | 87.23% | 1.55% | 7.29% | 3.93% |
| KeyNames | 1,125 | 411,640 | 81.95% | 3.91% | 11.00% | 3.15% |

For four guests, over 80% of the profiled calls already have entries
at both ends. Measuring the calling path between those entries can
explain more about the remaining gap than entry counts alone.
Stringify has more calls through functions with missing entries, so
coverage remains a larger factor there.

In a warmed CaseDetection process using the existing region pack,
70.04% of user-cycle samples were in the catalog shared library and
26.59% in the engine executable. The cached indirect handler and four
direct call handlers together accounted for 13.53% of samples. The
catalog share includes native entry, body, and resume code. The
profile puts a limit on the gain from tuning only the engine call
handlers and motivates comparing the native bodies and their
continuations against a whole-module reference.

#### CaseDetection whole-module and guest-specific controls

Three alternating process rounds on CPU 8 used the same request,
300 warmups, and 101 measured expansions. Every mode reproduced the
same full expansion reply. The portable candidate in this
comparison is the frozen portable library with the existing region
pack. The two diagnostic libraries were generated from the exact
CaseDetection guest.

| Mode | Median expansion | Time / JSC |
| --- | ---: | ---: |
| JSC | 2.593 ms | 1.00× |
| Whole-module AoT | 3.305 ms | 1.27× |
| Guest-specific continuation catalog | 14.727 ms | 5.68× |
| Frozen portable catalog | 16.167 ms | 6.24× |
| VM only | 36.478 ms | 14.07× |

The guest-specific catalog improved median expansion time by 8.9%
over the frozen catalog. It generated 981 entries using the guest's
VM profile. The same portable region pack was available in both
catalog modes.

In a separate CPU 4 counter comparison, subtracting the one-sample
run from the 401-sample run with the same 240 warmups gave 73.7 million
versus 54.3 million retired user instructions per expansion for the
portable and guest-specific catalogs. The respective cycle counts
were 58.3 and 57.6 million, and branch misses were approximately
545,000 and 639,000. A separate sample attributed 85.6% of the
guest-specific run's user cycles to its catalog library, including
10.3% in two shared continuation bodies. Their 256 and 91 resume
segments have 175 and 76 independent control-flow groups,
respectively, when grouping both ends of every native branch.

#### Partitioning independent resume groups

The opt-in emitter at `38b65431` places the endpoints of every native
branch in the same C body. Each independent group has its own resume
dispatch. A call still uses the catalog's existing slot and resume ABI.
The default fixture emitted identical C before and after the change,
and both layouts produced the same VM results for 1,024 fixture inputs
with an unusable compiler path. The full WasmKit suite passed all 161
tests in 28 suites, including both resume-group fixtures.

| Guest-specific CaseDetection catalog | Median expansion |
| --- | ---: |
| Original C, Clang `-O2` | 13.843 ms |
| Original C, Clang `-O3` | 13.307 ms |
| Independent resume groups, Clang `-O2` | 10.258 ms |

Six rotating rounds on CPU 4 used the same optimized runner and
regional fallback library, with 250 warmups and 81 measured expansions
each. All three variants installed 1,041 native functions and
reproduced the full VM reply. The smaller dispatch groups cut the
median by 25.9% against `-O2`. These libraries use a profile of the
exact guest.

The portable trial outlined 4,864 wrappers from 220 bodies on the
existing donor selection list. It kept the catalog index byte-for-byte
and reproduced all five full replies, with WasmKit as the only
executable in the traces.

| Held-out guest | Existing portable catalog | With independent groups | With groups / JSC |
| --- | ---: | ---: | ---: |
| Foundation | 1.522 ms | 1.505 ms | 4.46× |
| Stringify | 1.529 ms | 1.523 ms | 5.73× |
| AddBlocker | 1.385 ms | 1.400 ms | 4.67× |
| CaseDetection | 16.201 ms | 15.921 ms | 6.21× |
| KeyNames | 2.394 ms | 2.348 ms | 4.90× |

The first two columns use six alternating process pairs on CPU 6. The
JSC gate ran separately on CPU 2. No guest reached the 2× threshold.
Mapping the earlier CaseDetection samples to the installed symbols
showed that the trial affected only one of six inspected hot native
bodies.

A broader offline relink outlined 131,416 resume wrappers across 2,486
donor bodies and reused the same catalog index. It reproduced the
five full replies with WasmKit as the only executable in each trace.

| Held-out guest | Existing catalog | Broader grouping | Broader grouping / JSC |
| --- | ---: | ---: | ---: |
| Foundation | 1.476 ms | 1.412 ms | 4.58× |
| Stringify | 1.548 ms | 1.572 ms | 5.66× |
| AddBlocker | 1.437 ms | 1.394 ms | 4.39× |
| CaseDetection | 16.378 ms | 16.617 ms | 6.01× |
| KeyNames | 2.396 ms | 2.312 ms | 4.84× |

The paired timings use six alternating process pairs on CPU 0 and the
JSC gate used CPU 2. The library grew by 28.6%, from 127.8 to 164.3
MB. Six cold process pairs on CPU 6 gave 674.6 to 676.7 ms on
Foundation and 682.2 to 674.1 ms on CaseDetection. We kept the
existing library because the larger artifact had mixed warmed results
and every guest remained above the JSC threshold.

A second donor-only comparison built catalogs from October 2024
Testing and NodeInventory 6.0 with the same 1,067 indexed entries.
Both layouts reproduced the five holdouts. In six alternating CPU 8
pairs, the smaller test catalog's grouped timings were within 2.5%
of the original layout for every guest.

#### Branch costs with independent resume groups

On the CaseDetection guest-specific diagnostic, processor counters
gave the following per-expansion estimates. The measurements on CPU 4
subtract a one-sample process from a 401-sample process with the same
240 warmups.

| Code layout | User cycles | Instructions retired | Branch misses |
| --- | ---: | ---: | ---: |
| Original continuations | 53.13 M | 54.34 M | 613,368 |
| Independent groups | 40.20 M | 51.52 M | 363,233 |
| Whole-module AoT | 12.23 M | 39.62 M | 28,075 |

A separate AMD IBS profile of the grouped catalog classified 1,506 of
1,993 resolved user-space mispredictions as indirect jumps. The
hottest return jump reached 105 distinct observed targets. Its most
frequent target accounted for 33 of 408 samples at that jump and 2 of
its 226 mispredictions. A direct prediction for that one target would
cover little of the observed cost. The whole-module control used
ordinary calls and returns more often and had 14 sampled indirect
jump mispredictions in its separate profile.

Reusing explicit Wasm-local reads inside straight-line generated code
passed a 1,024-input control covering writes, branches, loads, and a
call. It also reproduced the full CaseDetection reply. In eight
alternating pairs the guest-specific grouped catalog took 11.798 ms
and the read-cache variant took 11.921 ms on CPU 4. The selected
catalog excludes the read cache.

Reordering grouped CaseDetection functions using 1,866 sampled native
branch edges gave 11.501 ms, compared with 10.877 ms in the original
link order. Both arms linked the same function-section objects with
LLD, installed 1,041 native functions, and reproduced the same reply.
The timings use eight alternating process pairs on CPU 4.

#### Native return prediction at different fan-outs

A C microbenchmark compared one shared indirect return jump with
an ordinary machine call and return to the selected caller. Both
variants used the same outer indirect dispatch and arithmetic.
Four alternating runs per mode used ten million iterations on CPU 6
and produced the same checksum for each fan-out.

| Return targets | Indirect return | Machine call and return |
| ---: | ---: | ---: |
| 1 | 2.48 ns | 3.57 ns |
| 2 | 6.58 ns | 7.41 ns |
| 8 | 10.27 ns | 10.16 ns |
| 32 | 14.13 ns | 10.50 ns |
| 128 | 16.63 ns | 11.02 ns |

The machine return helped when the shared return jump had many
destinations. A selective CaseDetection probe targets 187 resume
sites observed in the guest-specific branch profile to measure this
tradeoff with Wasm frames, stack checks, and real instruction streams.
The probe uses software bounds checks, disables Wasm exception
handling, and runs a guest with no Wasm tail calls. The runtime guard
bypasses the probe at a call site unless its actual native callee
matches the profiled candidate. A fixture exercised memory growth,
a callee trap with both guest frames intact, a store before the trap,
and successful execution after the trap. An instrumented replay
counted 3,314,307 successful returns through the native sentinel
over the handshake, 20 warmups, and one measured expansion. It
reproduced the VM reply without invoking a compiler.

Eight alternating process pairs gave 8.863 ms for the grouped
control and 10.277 ms for the native-return probe, with the same
1,041 installed functions. Both arms used the same software-bounds
runner, linker, and regional fallback pack. A separate CPU 2 counter
comparison measured 15.1% fewer branch misses with the probe, while
retired instructions increased by 20.7% and cycles by 14.8%.
Disassembly showed a dynamic TLS lookup on the selected call sites.
Removing that lookup with the initial-exec TLS model still gave
10.260 ms versus 9.179 ms for the control in eight alternating CPU 4
pairs. The selected accelerator keeps the existing return path.

A separate C control routed the same indirect return through two,
four, or eight jump sites based on the target address. At 128
destinations, median iteration time was 13.123 ns with one site and
14.072, 13.873, and 18.858 ns with the split sites. The extra routing
also slowed the lower fan-out cases.

#### Statically closed direct-call regions

CaseDetection installed 1,170 entries from the existing portable
catalog. Cross-referencing those entries with the guest's whole-module
C code found 955 bodies with only direct calls to guest functions or
no calls. Requiring every transitive callee to be installed and
direct-only left 305 bodies. This is a static closure check, before
checking eligibility for a typed ABI.

The warmed VM trace counted 141,202 calls within that closure and
474,191 calls into it, out of 3,146,260 guest calls. The closed regions
therefore cover only 4.5% of observed calls internally. Installed direct-
only callers reached installed callees 1,919,009 times, or 61.0% of
guest calls. The difference measures the potential reach of typed
regions that can retain their normal calling convention across
occasional mixed-tier exits.

#### Register calls with a tail exit to the VM

The open typed prototype installs the guest frame header before a
register call. At an unsupported edge, the innermost body supplies
the existing handler and saved PC. Suspended callers restore their
locals and live operand prefixes as the machine calls unwind. The
outer entry can then dispatch without a native return sentinel.
Fixtures passed nested exits, memory growth, traps and recovery.
A catalog built from a donor without an exception tag also handled
a variant with a tag, including catch, recursion, and stack
exhaustion. Lean checked that caller restoration preserves the
active callee's slot range.

An exact CaseDetection diagnostic with 19 typed bodies and 477
direct register call sites took 8.510 ms versus 8.598 ms for the
grouped control in eight alternating CPU 4 pairs. Expanding to 178
typed bodies gave 8.768 ms versus 8.673 ms in a separate paired run.
The implementation also tested entering typed callees on validated
private-table cache hits. The table fixture recorded 498 typed hits
and passed table replacement, a null-entry trap, and recovery. It
also passed with the cache disabled.

| Exact CaseDetection diagnostic | Median expansion |
| --- | ---: |
| Grouped control | 8.779 ms |
| Direct register calls | 8.639 ms |
| Direct and cached indirect register calls | 8.427 ms |

Six rotating rounds on CPU 4 used 250 warmups and 81 measured
expansions per process. All three variants installed 1,041 native
functions and reproduced the VM reply. The cached variant completed
about 1.03 million typed indirect calls over 20 warmups and one
measurement. In the separate instrumented replays, indirect VM
exits fell from 1.19 million to 224,000. Separate CPU 2 counters
measured 14.7% more retired instructions and 21.0% fewer branch
misses per expansion than the grouped control.

The cache diagnostic checks the linked handler's identity using
the measured runner's symbol address and verifies that runner's
checksum before replay. A production catalog needs the engine to
provide this binding through its catalog ABI.

The transfer trial compiled from Testing and NodeInventory donor
profiles and retained the same 1,067 catalog entries. It replaced the
VM entry for 856 typed bodies. Both libraries reproduced all five
holdouts with WasmKit as the only executable in each trace.

| Held-out guest | Paired donor control | Open typed donor catalog |
| --- | ---: | ---: |
| Foundation | 1.917 ms | 1.974 ms |
| Stringify | 1.795 ms | 1.861 ms |
| AddBlocker | 2.793 ms | 2.784 ms |
| CaseDetection | 33.725 ms | 34.047 ms |
| KeyNames | 4.447 ms | 4.520 ms |

The medians are from six alternating process pairs on CPU 6. In
separate instrumented replays of 20 warmups and one expansion, the
typed catalog completed 48,193 register calls on Stringify and
exited to the VM 113,030 times. CaseDetection completed 184,116
register calls and exited 1,677,572 times. This donor catalog
increased latency on four guests and remains experimental.

A donor-profile gate kept 177 VM-facing typed entries while retaining
the register-call bodies for native callers. All five holdout replies
still matched. Four alternating process pairs put Foundation,
AddBlocker, CaseDetection, and KeyNames within 2.1% of the control.
Stringify improved from 2.040 to 1.869 ms in that run. Ten follow-up
pairs on a separate core measured 2.291 ms for the control and 2.319 ms
with the gate, so the improvement did not reproduce.

#### Cross-donor register calls and exit materialization

An offline registry let typed callers reach compatible register-call
entries from another donor. The registry and control used the same
index. One frozen registry reproduced all five VM replies, and the
process traces showed only the WasmKit executable. Four alternating
process pairs on CPU 0 measured the following expansion medians.

| Held-out guest | Donor control | Cross-donor registry |
| --- | ---: | ---: |
| Foundation | 2.271 ms | 2.244 ms |
| Stringify | 2.184 ms | 2.211 ms |
| AddBlocker | 3.694 ms | 3.900 ms |
| CaseDetection | 38.653 ms | 40.769 ms |
| KeyNames | 5.132 ms | 5.391 ms |

Two exact-guest CaseDetection experiments reduced the work required
to reconstruct guest state on VM exit. Deferring three guest header
stores until exit moved 2,241 static store sequences. Lean checked
that restoring a header commutes with writes outside its slot range.
The native-call path must avoid reading the deferred header. Sparse
local restoration followed reachable branch and return continuations
and reduced emitted local stores from 98,162 to 86,324 across 4,002
call sites. The trap path still restored all current locals. Both
variants passed nested exits, memory growth, traps and recovery,
exceptions, recursion, stack exhaustion, and private-table mutation.

| Exact CaseDetection experiment | Paired control | Variant |
| --- | ---: | ---: |
| Deferred frame header | 10.561 ms | 10.597 ms |
| Sparse local restoration | 11.168 ms | 11.083 ms |
| Clang 21 profile-guided typed bodies | 10.448 ms | 8.511 ms |

Each row is a separate eight-pair run on CPU 4. Build load varied
during the runs. The two frame changes moved the median by less
than 1%. The Clang experiment trained on CaseDetection itself
and measures the gain possible on that exact guest. The selected
portable catalog was unchanged.

The donor-only PGO trial used TestingOpt119 and NodeInventoryRaw60
expansions to train the four typed-body translation units. The
Clang 21 control and PGO build shared the catalog index, compiler
optimization level, and remaining objects. Both reproduced all five
held-out replies with WasmKit as the only executable in each trace.
Four alternating process pairs on CPU 12 gave these expansion medians.

| Held-out guest | Clang control | Donor-trained PGO | Counter distribution overlap |
| --- | ---: | ---: | ---: |
| Foundation | 2.096 ms | 2.100 ms | 30.11% |
| Stringify | 2.012 ms | 2.016 ms | 22.00% |
| AddBlocker | 3.199 ms | 3.246 ms | 1.98% |
| CaseDetection | 34.812 ms | 34.825 ms | 15.21% |
| KeyNames | 4.838 ms | 4.878 ms | 12.33% |

The overlap column sums the smaller of the donor and guest shares
at each counter in the instrumented typed code. Both distributions
are normalized independently. Held-out counters were collected in
separate diagnostic replays after the PGO library was frozen.
AddBlocker reached only functions that had counts in training, but
the distribution of counter activity overlapped by just 1.98%.
Median changes ranged from 0.04% to 1.47% higher with PGO. The
exact-guest speedup did not transfer through this donor profile.

The next relink replaced 62 entries in the full frozen library
using the archived C for the TestingOpt119 and NodeInventoryRaw60
donors. The two libraries shared the same linker, index, and region
pack. The relink reproduced all five VM replies with WasmKit as
the only executable in each trace. Four alternating process pairs
on CPU 4 gave these expansion medians.

| Held-out guest | Full relink control | With typed replacements |
| --- | ---: | ---: |
| Foundation | 1.298 ms | 1.311 ms |
| Stringify | 1.356 ms | 1.356 ms |
| AddBlocker | 1.391 ms | 1.315 ms |
| CaseDetection | 15.133 ms | 15.421 ms |
| KeyNames | 2.301 ms | 2.267 ms |

Only one of 3,200 CaseDetection user-cycle samples landed in a
replacement entry or typed body. For AddBlocker the count was
zero of 3,775. The AddBlocker improvement did not repeat in ten
alternating process pairs on CPU 0, where the control took
1.273 ms and the relink took 1.313 ms.
The full relink remains experimental.

Moving the registry lookup to a separate helper also reproduced all
five replies. In four alternating CPU 6 pairs with the two-donor
library, Stringify's median fell by 1.1% and the other medians rose
by 1.3% to 2.6%. For a full-library test, 95 entries matched the donor
metadata and 64 also had matching generated frame and operand
layouts. The relink replaced those 64 entries and reproduced all
five replies with the region pack active and no compiler invocation.
The library grew from 129.6 MB to 158.3 MB because it also retained
the helper's donor bodies. Three alternating pairs on CPU 4 measured
2.2% less expansion time on KeyNames and increases of 0.1% to 2.1%
on the other four guests. The selected library does not use this
lookup.

#### Donor-guided code placement and linear memory alias analysis

Cycle profiles of TestingOpt119 and MMIOOpt119 selected 42 installed
catalog bodies that accounted for 35.3% of catalog samples across the
two donors, weighted equally. The first build recompiled 31 bodies
whose active symbols all came from the original source object.
A follow-up also rebuilt the remaining 11 shared bodies and retained
their already-specialized resume entries. The index and region pack
were identical across the test arms.

The control recompiled the same C fragments with separate function
sections. The placement variant used the donor symbol order at link
time. The alias variant used the control's link recipe and qualified
the linear memory argument with C's `restrict`. The VM operand stack
and linear memory are separate allocations. This changed the
disassembly of 24 of the 31 initial fragments. Each library in both
builds reproduced all five full VM replies with WasmKit as the only
executable in the replay traces.

| Held-out guest | Selected catalog | Relink control | Donor placement | Restricted memory |
| --- | ---: | ---: | ---: | ---: |
| Foundation | 1.181 ms | 1.201 ms | 1.189 ms | 1.181 ms |
| Stringify | 1.277 ms | 1.279 ms | 1.267 ms | 1.266 ms |
| AddBlocker | 1.173 ms | 1.158 ms | 1.151 ms | 1.132 ms |
| CaseDetection | 14.182 ms | 14.052 ms | 14.383 ms | 14.398 ms |
| KeyNames | 2.007 ms | 2.010 ms | 2.017 ms | 1.985 ms |

The table uses five rotating process rounds on CPU 4 with 225
warmups and 81 measured expansions. A separate coverage audit found
that these bodies accounted for zero AddBlocker samples even in the
last quarter of its cycle profile. Its timing changes therefore
cannot establish a speedup in those bodies.

In four separate counter pairs on CPU 0, the placement variant
changed retired instructions by less than 0.1% on both AddBlocker
and CaseDetection. Branch misses fell 4.7% on AddBlocker and rose
3.8% on CaseDetection. These counters cover complete processes.
The 42-body follow-up also gave mixed results on CPU 12. For example,
the restricted-memory median on AddBlocker went from 1.221 to
1.224 ms relative to its relink control. The selected catalog
retains its original code placement and memory arguments.

A selection audit added optimized Testing and MMIO variants and
three NodeInventory builds, with equal weight per donor family.
Held-out samples were used only to evaluate the resulting ranks.
The last quarter of each profiled process reduces the influence of
initialization on the following cycle shares. The audit excluded
the October Testing variant because the benchmark request trapped
in VM-only replay as well.

| Held-out guest | Original 42 bodies | Diverse 42 | Diverse 96 | Diverse 256 |
| --- | ---: | ---: | ---: | ---: |
| Foundation | 5.37% | 5.00% | 5.93% | 9.07% |
| Stringify | 4.87% | 4.06% | 5.27% | 5.68% |
| AddBlocker | 0.00% | 4.14% | 8.90% | 16.98% |
| CaseDetection | 3.19% | 5.33% | 9.85% | 18.96% |
| KeyNames | 2.06% | 1.32% | 6.18% | 11.91% |

Under a model where only the selected bodies change, even
eliminating all sampled work in the diverse 256 would save about
6% to 19% of user cycles on these replays. That scale is below the
54% to 68% reduction in expansion latency needed to move the
selected catalog's five earlier medians below twice JSC's.

#### Reusing scalar memory range checks in catalog code

An offline probe reused a successful scalar bounds check when a later
access in the same straight-line C block used the same Wasm address
bits and no greater offset plus width. It kept the first check in
place and discarded its range facts at labels, branches, calls,
and unrecognized statements. The proof models the matching address
bits, the unchanged memory bound, and the earlier successful check.
It also verifies that a scalar wasm32 endpoint fits in the emitted
uint64_t addition. See `MemoryRanges` in
`Documentation/Proofs/MixedTierCalls.lean`.

Fixtures compared software and mprotect-backed memory with VM execution.
They exercised narrower accesses, address reassignment, conditional entry,
stores before a later trap, memory growth, and large offsets. A separate
catalog bound different guest literals from the ones in its donor.
Across both memory modes, 7,200 generated scalar access cases matched
the VM's values and traps.

The initial relink removed 1,688 of 9,545 emitted checks in 29 of 42
donor-selected bodies. The broader relink chose from the 256 diversified
donor ranks, removing 7,680 checks in 171 shared bodies. It kept the
catalog's preexisting specialized resumes. A follow-up also transformed
89 of those resume fragments and removed another 5,497 checks. The
171 shared-body objects contained 51,839 conditional jumps in the
control and 46,297 after the change. These are static disassembly
counts. Existing unreachable paths and differences in Clang's control
flow affect how many of those jumps execute.

All three catalog variants used the original index and dynamic
export names. Each produced all five held-out VM replies with
WasmKit as the sole executable in the process traces.

| Held-out guest | 171 bodies control | 171 bodies with reuse | Including resumes control | Including resumes with reuse |
| --- | ---: | ---: | ---: | ---: |
| Foundation | 1.205 ms | 1.186 ms | 1.334 ms | 1.363 ms |
| Stringify | 1.269 ms | 1.267 ms | 1.437 ms | 1.435 ms |
| AddBlocker | 1.280 ms | 1.289 ms | 1.325 ms | 1.269 ms |
| CaseDetection | 14.734 ms | 14.934 ms | 15.178 ms | 14.544 ms |
| KeyNames | 1.997 ms | 2.036 ms | 2.037 ms | 2.035 ms |

Each pair of columns is from its own five-round test. The 171-body
test used CPU 12, and the test including resumes used CPU 0. Both
used 190 warmups and 81 measured expansions per process. Separate
whole-process counters on CPU 4 measured 0.24% fewer retired
instructions on AddBlocker and 0.23% fewer on CaseDetection for
the 171-body build. Cycles rose 4.1% and 1.1% respectively.
The test including resumes was faster on AddBlocker and
CaseDetection than its relink control, while Foundation slowed.

The combined replay on CPU 2 used three fresh processes per
guest and engine, 300 warmups, and 101 measured expansions.
Expansion medians were 41% to 60% lower than VM-only and
4.35× to 6.11× JSC's. The library was 137.2 MB, up from
127.8 MB for the selected catalog. The range-reuse libraries
remain experimental.

#### Guarded direct dispatch within the continuation ABI

On the same CaseDetection request, whole-module AOT retired 39.63
million user instructions and incurred about 23,200 branch misses
per expansion. The guest-specific grouped catalog retired 51.51
million instructions with about 357,400 misses. These counts subtract
a replay with the same 150 warmups and one measured expansion from
a 401-expansion process, both pinned to CPU 8.

The diagnostic gives hot direct calls and returns a named C target
only when the linked code pointer equals that target. It passes the
same stack, operand pointer, memory, and execution state as the
indirect dispatch. The indirect path handles a different linked body
or resume. Disassembly confirmed direct machine branches. A fixture
exercised the direct paths and fallback, including rebinding a donor
caller to a different guest callee.

The CaseDetection-only probe used guest traces to select 96 call
sites and 64 return targets, representing about 32% and 15% of
profiled guest call edges respectively. All four libraries reproduced
the whole-module reply with WasmKit as the sole executable in replay.
Six rotating CPU 4 rounds used 190 warmups and 81 measured expansions.

| CaseDetection replay | Median expansion |
| --- | ---: |
| Recompiled control | 9.188 ms |
| Guarded calls | 9.166 ms |
| Guarded returns | 8.764 ms |
| Both guards | 8.739 ms |

In a separate counter comparison, both guards lowered cycles per
expansion by 4.4% and branch misses by 2.9%, while retired instructions
rose by 0.8%. A two-target return probe took 10.449 ms versus 10.726 ms
for its control in six CPU 0 rounds. A further probe checked both
the callee and its resume slot before dispatching to a private
leaf with a direct return. It took 9.457 ms versus 9.484 ms for
the build with both original guards in six CPU 4 rounds.

The portable relink selected 144 call sites and 96 return targets
from TestingOpt119, MMIOOpt119, and NodeInventoryRaw60 VM traces.
It kept the frozen catalog index and the existing specialized resumes.
The two relinks reproduced all five held-out replies without
invoking a compiler. After freezing the selection, an audit compared
each predicted entry and resume symbol with the installed catalog
symbols in held-out replays. The counts estimate opportunities
from observed VM edges with matching direct call sites.

| Held-out guest | VM edges with two native entries | Possible direct calls | Possible direct returns |
| --- | ---: | ---: | ---: |
| Foundation | 178,658 | 16,825 | 2,495 |
| Stringify | 60,887 | 8,980 | 1,475 |
| AddBlocker | 244,925 | 0 | 90 |
| CaseDetection | 2,744,405 | 6,695 | 0 |
| KeyNames | 337,325 | 2,730 | 0 |

The CaseDetection trace contained 3,146,260 edges. Two native
entries were installed for 87% of those edges. A donor call
guard matched 0.21% of the edges. The return guard count was zero.

In five rotating CPU 12 process rounds, the portable guards raised
median expansion time by 2.1% to 5.4% on four plugins compared with
the identically recompiled control. KeyNames improved by 1.5%.
The strict replay gate used three fresh processes per guest and
engine on CPU 2, with 300 warmups and 101 measured expansions.
The portable guard catalog reached 4.68× to 6.32× JSC's medians.
The selected catalog retains its existing dispatch path.

#### Caching the installed native dispatch head

The linker knows which native entry it actually installed. A prototype
used that information to replace the dependent read of the entry head
at a continuation call. For zero-byte frame images, the prototype used
the image's unused pointer slot for the native head. The existing
nonempty-image helper still initializes the frame and dispatches with
its original operands.

A second layout packed a signed resolver-relative offset in the upper
32 bits of the stack-check slot. The low bits retained the stack bound.
Sites converted from fixed frame layouts used the existing linked
frame addend. The test runner used the default 512 KiB Wasm stack.
For interpreted targets, the offset selected a precompiled resolver
that read the current entry head. This preserves the effect of
interpreter call-handler updates. Only installed native continuations
were eligible for caching. `DispatchHead` in the Lean proof models
this stability condition and the packed stack bound.

Both layouts passed eager and lazy fixtures on original and rebound
guests. The counters recorded 302 cached dispatches and 101 resolver
dispatches in each test run. The image layout also exercised 100
nonempty images per run. The fixtures checked traps and successful
execution after a trap. With a 2 KiB VM stack, both layouts preserved
the VM's 31-frame stack-exhaustion backtrace. The previous loader
used VM execution for both new catalog formats.

Ten alternating microbenchmark rounds on CPU 12 measured 3.076 ns
per dispatch with the dependent head load, 3.072 ns with a cached
head, and 3.093 ns with the packed offset. Dispatch through the
resolver took 9.525 ns. The loop used the same target sequence for
all modes.

The broad packed relink rewrote 220 shared-body fragments and 100
specialized resume fragments using the previous donor-only ranks.
It encoded 15,645 distinct packed call operands. The paired control
was relinked from the same archived sources with the ordinary layout.

| Held-out guest | Selected catalog | Relink control | Packed layout |
| --- | ---: | ---: | ---: |
| Foundation | 1.202 ms | 1.199 ms | 1.201 ms |
| Stringify | 1.295 ms | 1.285 ms | 1.292 ms |
| AddBlocker | 1.185 ms | 1.212 ms | 1.160 ms |
| CaseDetection | 14.711 ms | 15.070 ms | 14.044 ms |
| KeyNames | 1.985 ms | 1.969 ms | 1.945 ms |

The medians are from five rotating CPU 4 rounds with 180 warmups
and 81 measurements. This variant changes both head dispatch and
frame address calculation at sites that previously baked their
frame offsets into C. An audit identified 601,591 potentially
eligible native-to-native packed calls in CaseDetection's 3,146,260
profiled edges, about 19.1%. These opportunities use installed
symbols and direct call-site matches. An instrumented replay averaged
252 resolver calls per expansion on CaseDetection, 10 on KeyNames,
and zero on the three other holdouts.

Both relinks reproduced all five held-out replies with WasmKit as the
only executable in each trace. The packed catalog ran at 4.79× to
6.26× JSC's medians in the three-process CPU 2 gate. It remains
experimental, and the previous frozen catalog is still selected.

#### Whole-AoT bodies with typed link records

The whole-module control puts direct call targets, global indices, and
indirect-call type IDs in the generated C. The typed link record assigns
each dependency a slot in the caller's record. A native call loads the
target's code and record, passes ordinary typed arguments, and returns
through the machine call stack. Global accesses and indirect calls use
the current instance. The indirect call still checks the table bounds,
entry, and signature. Wasmtime's `VMFuncRef` is a reference for the
checked signature and context. WAMR's Fast JIT function-pointer table
provides a reference for selecting a compiled entry or a tier-specific
transition stub.

The compact layout loads the target's record and then its code pointer.
The paired layout stores those two pointers together in the caller's
slot so the processor can load them independently. The Lean
`TypedLink` model checks that the two lookup layouts agree if their
pointers agree at binding time. It also checks that changing type IDs by
an injective renumbering preserves successful lookups and traps. The
model covers lookup semantics.

A fixture called the same compiled body address with two independent
instances. Each instance supplied its own callee, global slot, and
table type ID. Across 320 comparisons with the original whole-AoT
modules, the borrowed body agreed on results, changes to globals and
memory, wrong-signature and null entries, out-of-bounds indices, and
successful calls after a trap. The fixture used Clang's function-type
sanitizer in trap mode.

The first replay changed direct calls and indirect type IDs while
keeping globals at their original indices. Disassembly of CaseDetection
function 6077 showed a record load followed by a memory-indirect call in
the compact arm. The paired arm loads the record and issues the indirect
call from adjacent slots at the same base address. Both use machine
returns. All modes reproduced the complete VM reply.

| Guest | Direct whole-AoT | Compact slots | Paired slots | JSC |
| --- | ---: | ---: | ---: | ---: |
| CaseDetection | 3.871 ms | 4.336 ms | 4.448 ms | 3.165 ms |
| Foundation | 0.337 ms | 0.392 ms | | 0.409 ms |

Five rotating process rounds on CPU 0 used 240 warmups and 101 measured
expansions. The CaseDetection direct column uses the rebuilt control
with the same C compilation flags as the paired and compact arms.
The extra lookup and record argument added 12.0% in that compact replay.
The paired layout added another 2.6%, so the full-binding experiment
uses compact records.

The shared library contains 1,021 distinct typed bodies from
TestingOpt119, MMIOOpt119, and NodeInventoryRaw60. Selection considered
the first 600 ranked functions per donor and deduplicated C bodies after
renumbering direct targets and globals, binding indirect type IDs, and
keeping the integer literals. Clang compiled the 5.23 MB library before
either guest was matched. Matching compares the normalized C exactly,
including typed parameters and calls. Each guest control binds matched
records to this library and retains its own whole-AoT code for the
remaining bodies, instance setup, and exports.

| Guest | Direct whole-AoT | All bindings, guest code | All bindings, donor library | JSC | Donor mode / JSC |
| --- | ---: | ---: | ---: | ---: | ---: |
| CaseDetection | 3.202 ms | 3.656 ms | 3.596 ms | 2.470 ms | 1.46× |
| Foundation | 0.296 ms | 0.347 ms | 0.364 ms | 0.293 ms | 1.24× |

Five rotating process rounds on CPU 0 used 300 warmups and 101
measured expansions. The full replies matched VM-only and JSC, each
typed replay's process trace contained only WasmKit, and the frozen
manifest and library hashes matched before and after both replays.
The CaseDetection control linked 780 functions to 119 frozen symbols.
Foundation linked 717 functions to 194, with 95 symbols common to both
link graphs. A separate warmed cycle profile sampled 18 of the same
frozen symbols executing in both guests. The donor library accounted
for 284 of 1,520 CaseDetection samples and 194 of 588 Foundation samples
in the final half of each profile.

A separate census measures both-endpoint match coverage in the original
VM call profiles. The literal-slot columns allow generated C integer
constants to differ by occurrence and width. These are matching
estimates. The timed library retains the original constants.

| Guest | Exact C, three donors | Literal slots, three donors | Literal slots, seven donors |
| --- | ---: | ---: | ---: |
| CaseDetection | 5.90% | 25.86% | 99.92% |
| Foundation | 16.15% | 51.38% | 52.24% |

The seven-donor census adds TestingOctober25Opt119, MMIOOptZ119,
NodeInventoryRaw62, and NodeInventoryLinkOnly62. In 15 separately
instrumented expansions, the three-donor frozen matches cover 21.75%
of CaseDetection's VM self time and 35.00% of Foundation's. Considering
all bodies from the three donors with literal slots raises the
respective estimates to 35.47% and 47.69%. The independent
NodeInventoryRaw62 donor alone accounts for the CaseDetection result.
With exact C it matches both ends of 61.89% of the profiled guest
calls and 68.00% of VM self time. Allowing literal slots raises
coverage to 99.92% of both endpoints and 99.94% of VM self time.

Both diagnostic controls require guest-specific native code. The
portable release still uses its existing catalog. The measured
typed call cost leaves room below twice JSC for both exact-guest
controls. Realizing that margin with the reusable library requires
binding guest state and connecting unmatched calls to the VM.

#### Binding typed literal records at load time

The next experiment compiles four donor profiles into exact typed
bodies and bodies that read bound literal values. TestingOpt119,
MMIOOpt119, NodeInventoryRaw60, and NodeInventoryRaw62 supply the
rankings. The guest's validated C body can match a literal template
when the operations, dependencies, and widths agree. A separate match
records the original bits of each literal occurrence. This includes
lowered floating-point bit patterns and load and store displacements.

An initial layout stores 32-bit words after the existing dependency
slots and reads two words for a 64-bit literal. The second layout keeps
constants up to 255 in the compiled body. It stores each remaining
64-bit value in a single slot and uses a fixed-size `memcpy` to read its
object representation. For the fixture's i64 XOR, Clang emits one
64-bit memory operand for the literal. The combined library prefers
exact entries and uses the second layout for the remaining matches.

The loader checks the guest and donor identities, slot bounds, record
order, and entry resolution before publishing the records. A runtime
fixture rejected eight malformed binding inputs or mismatched
libraries. A pair of fixtures reproduced scalar results, float bits,
memory traps, and indirect-call traps in 562 comparisons. Additional
load-time comparisons checked both literal layouts. Lean verified the
word reconstruction and preservation of the original slot positions.

The replays use a single whole-AoT fallback binary per guest across
the catalog modes. Load-time binding loads the frozen donor DSO and
writes the checked records from a trusted sidecar file. The benchmark
builder matches the sidecar against the guest before replay. These
fallback binaries are diagnostic controls that still contain
guest-specific native code.

| Held-out guest | Guest-code fallback control | Fully bound literals | Small constants kept | Prefer exact, then bind | JSC |
| --- | ---: | ---: | ---: | ---: | ---: |
| CaseDetection | 3.595 ms | 4.936 ms | 3.595 ms | 3.565 ms | 2.417 ms |
| Foundation | 0.333 ms | 0.399 ms | 0.346 ms | 0.342 ms | 0.277 ms |
| Stringify | 0.297 ms | 0.336 ms | 0.296 ms | 0.296 ms | 0.241 ms |

Five rotating replays per mode on CPU 0 used 300 warmups and 101
measurements. The three bindings reproduced each complete request
reply against the VM and JSC with WasmKit as the only executable
in the bound replay traces. The 7.11 MB small-constant library reached
1.23× to 1.49× JSC across the three controls. The 15.57 MB combined
library yielded similar latency. In separate warmed profiles,
combined-library symbols accounted for 1,467 of 1,671 CaseDetection
samples, 275 of 618 Foundation samples, and 217 of 506 Stringify
samples in the final half of each run. Nineteen of the same library
symbols executed in all three.

| Held-out guest | Exact matches, VM self time | All literals bound, VM self time | Small constants kept, VM self time |
| --- | ---: | ---: | ---: |
| CaseDetection | 61.19% | 91.22% | 90.48% |
| Foundation | 35.91% | 45.83% | 45.76% |
| Stringify | 34.25% | 43.84% | 43.78% |

These coverage estimates intersect frozen entry matches with a
separate VM self-time profile. The small-constant CaseDetection
binding has 27,940 literal cells, down from 157,223 with every
literal bound. Preferring exact entries saves another 2,540 cells.
That reduction preserves nearly all the measured match coverage
and recovers the cost observed when binding every literal.

The default requests also reproduced the VM replies after 100
untimed expansions. For six additional requests, the small-constant
and combined libraries reproduced three full replies and three trap
kinds. The whole-AoT driver reports numeric trap codes. These checks
cover the trap kind and leave guest backtrace parity unmeasured.

A donor-only coverage audit expanded the profiled set of 2,065
small-constant templates. One hop adds every static callee of a
profiled donor function. Two hops add their direct callees. The
all-bodies column includes all four donors.

| Held-out guest | Profiled set | One direct hop | Two direct hops | All donor bodies |
| --- | ---: | ---: | ---: | ---: |
| CaseDetection | 90.48% | 92.41% | 92.68% | 99.95% |
| Foundation | 45.76% | 45.83% | 45.91% | 47.68% |
| Stringify | 43.78% | 43.89% | 43.91% | 45.43% |

The audit weights body matches by VM self time. Two direct hops use
3,653 distinct templates. Adding the possible targets of indirect
calls from the profiled functions raises that separate candidate to
30,767 templates and reaches 92.79%, 46.10%, and 44.28% respectively.
A separate census adds all templates from the vendored Testing and
MMIO modules and the independent NodeInventory60 builds postprocessed
with Binaryen 109 and 117 to the frozen profiled set. This raises
Foundation's prospective coverage to 52.74% and Stringify's to
58.13%. The Binaryen 109 variant contributes 6.45 and 11.15 points
respectively. Those extra candidates were not in the timed libraries.

The larger sets are coverage estimates. The current portable release
continues to use the existing catalog with its VM fallback.

#### Typed donor bodies with interpreter fallback

An experimental runner binds the same small-constant donor bodies into
a WasmKit instance. The single 7.99 MB DSO includes precompiled scalar
adapters derived from donor signatures and a fixed family of common
scalar signatures. WasmKit provides the guest's globals, table entries,
linear memory, and WASI imports. Native code and interpreted functions
access the same memory and scalar global. Functions that perform
`memory.grow` stay in the VM, and the fallback callback refreshes the
native base and length after any interpreted call.

For this prototype, a preparation command validates the guest and
emits source for exact template matching. The replay consumes only
the matching records and the original Wasm. It loads no guest-specific
native library. The fallback slots point to precompiled adapters that
invoke the original interpreter definitions. In the other direction,
selected definitions are installed as typed host functions in the
instance's function index space.

An eight-function fixture used a separate donor and guest. It exercised
VM-to-native calls, typed-to-VM indirect calls, re-entry into the donor,
and a native load after interpreted memory growth. The results, memory
contents, and prior global writes agreed with the VM. A VM fallback
trap and a native bounds trap propagated to the caller, and the next
invocation succeeded. This prototype covers validated scalar wasm32
replays with the whole-AoT table restrictions and at most one scalar
global. The typed tier still has a separate depth check and incomplete
native trap diagnostics.

| Held-out guest | VM only | Typed donor plus VM | JSC | Mixed time / JSC |
| --- | ---: | ---: | ---: | ---: |
| CaseDetection | 33.847 ms | 27.170 ms | 2.435 ms | 11.16× |
| Foundation | 2.750 ms | 6.892 ms | 0.307 ms | 22.42× |
| Stringify | 2.191 ms | 7.994 ms | 0.254 ms | 31.48× |

Two rotating process rounds on CPU 0 used 120 warmups and 81 timed
expansions. All three mixed replays reproduced the full VM and JSC
reply. The mixed replay file traces show WasmKit as the sole executable,
one frozen donor library, and no guest-native fallback library or
emitted C source opened. Library and manifest hashes matched before
and after the replays.

| Held-out guest | VM-to-typed entries per expansion | Typed-to-VM fallbacks per expansion |
| --- | ---: | ---: |
| CaseDetection | 47,779 | 12,547 |
| Foundation | 14,416 | 1,665 |
| Stringify | 11,828 | 4,594 |

The estimates subtract a separately counted one-expansion replay from
a 20-expansion replay with the same handshake and warmup. Typed-to-typed
calls do not increment either counter. The cost of entering small native
functions from the interpreter overwhelms the native work saved on
Foundation and Stringify. CaseDetection has enough native work per
entry to beat VM-only execution, and its remaining transitions still
put it outside the release target. Six macro requests reproduced their
full replies, including the three default requests after 25 warmups.
Three other requests reproduced the VM's trap kind.

The first entry-selection probe discarded every donor body with fewer
than 64 generated C statements. That also removed the body from the
native-to-native call graph. In one 50-warmup diagnostic round it
raised CaseDetection to 180.3 ms and roughly 191,000 VM fallbacks per
expansion. Keeping the same donor bodies available to native callers
while limiting VM-facing entries avoids that effect. The 64-statement
entry filter yielded about 30,442 VM entries and 6,407 fallbacks for
CaseDetection, 8,150 and 697 for Foundation, and 3,202 and 2,094 for
Stringify in four-versus-one counted replays.

A separate slot-based bridge reads scalar parameters and writes the
result through existing interpreter frame slots. Its fixture and
counted replays agreed with the value-based bridge, including memory
growth and trap recovery in the fixture. The independently linked
build used for these checks slowed the Foundation VM baseline to
107.3 ms, so its timings cannot be compared with the whole-module-
optimized release measurements. The portable release still uses the
previous continuation catalog.

#### Scalar frame slots in the optimized runner

Two rotating process rounds on CPU 0 used 120 warmups and 81 timed
expansions. Both runs used the same precompiled donor library and
WasmKit build with whole-module optimization. The entry filter installs
only bodies with at least 64 generated C statements as VM-callable
entries. Donor bodies of every size remain available to native callers.

| Held-out guest | VM only | All VM-facing entries | VM-facing entry filter | Filtered / JSC |
| --- | ---: | ---: | ---: | ---: |
| CaseDetection | 35.914 ms | 21.242 ms | 16.247 ms | 6.52× |
| Foundation | 2.867 ms | 5.402 ms | 3.922 ms | 13.02× |
| Stringify | 2.288 ms | 6.122 ms | 3.665 ms | 12.07× |

The VM and JSC baselines in the table come from the filtered round
set. Filtering cut VM-to-native calls from about 47,781 to 30,439
per expansion for CaseDetection, 14,436 to 8,150 for Foundation, and
11,835 to 3,196 for Stringify. Native-to-VM fallbacks also declined,
from 12,549 to 6,401, 1,665 to 697, and 4,594 to 2,094 respectively.
Only CaseDetection improved over VM-only with this bridge.

A Foundation profile with the filter spent 4.6% of sampled user
cycles in Swift retain, 4.2% in release, 3.5% in the slow decrement,
and 2.5% in weak-reference loads. The interpreter's host-function
call path accounted for another 2.5%. Those are flat samples from
the replay process and include runtime work outside the bridge.

#### Cached direct-threaded fallback

The scalar-slot prototype can cache the interpreter entry and frame
layout after the first successful fallback to a Wasm function. The
native adapter uses that entry to dispatch directly into WasmKit's
existing instruction sequence on a reusable execution stack. The
interpreter returns through a continuation that supplies the updated
memory base and size. Host imports and uncached callees still use the
Swift callback. The prototype requires direct threading and software
bounds checking.

The fixture exercised an indirect call into the cached VM entry,
memory growth, and re-entry into donor code. A debugger breakpoint
confirmed dispatch through the cached return continuation. The VM
and mixed runs agreed on results, memory contents, global writes, and
trap kinds. A conditional trap in the warmed callee also propagated
and the next invocation succeeded. Its mixed backtrace omitted the
callee and donor frames that appeared in the VM-only backtrace.

The cached adapter uses the same donor bodies and binding manifests
as the callback adapter. CaseDetection, Foundation, and Stringify
reproduced their full VM and JSC replies after seven warmup
expansions. The mixed replay traces showed WasmKit as the sole
executable and the frozen donor library as the only accelerator
library. The benchmark still prepares trusted matching records
for each Wasm input before replay.

Three rotating process rounds on CPU 2 used 100 warmups and 61 timed
expansions. Both adapters used the same optimized WasmKit runner,
guest bindings, and donor body objects. The debugger also reached the
cached interpreter continuation in Foundation's optimized replay.
These medians use the 64-statement VM entry filter.

| Held-out guest | VM only | Swift callback | Cached interpreter entry | JSC | Cached / JSC |
| --- | ---: | ---: | ---: | ---: | ---: |
| CaseDetection | 31.643 ms | 14.879 ms | 14.612 ms | 3.202 ms | 4.56× |
| Foundation | 2.549 ms | 3.499 ms | 3.859 ms | 0.289 ms | 13.34× |
| Stringify | 2.040 ms | 3.185 ms | 2.628 ms | 0.233 ms | 11.27× |

Without the filter, the callback and cached medians were 19.109
and 17.952 ms on CaseDetection, 4.908 and 5.459 ms on Foundation,
and 5.601 and 4.810 ms on Stringify. The cached adapter sets up a VM
context on each native ingress and bypasses the callback on a cache
hit. It improved two of three mixed replays and
left both Foundation and Stringify slower than VM-only. The
continuation catalog remains the five-plugin release candidate.

#### Isolating VM-to-native entry

The interpreter ran a loop calling a single scalar Wasm leaf 100,000
times per sample. The leaf loaded an i32 from guest memory and added
it and a constant to its argument. The mixed runners bound the same
precompiled donor body and returned the same checksum as the VM. A
separate counted run verified exactly 100,000 native entries and zero
native-to-VM fallbacks for each adapter.

Three processes on CPU 2 each rotated the three modes across 15
samples after warmup. These are medians of the process medians with
transition counting disabled.

| Mode | Time per loop iteration |
| --- | ---: |
| VM-only call | 6.76 ns |
| Scalar-slot entry with the callback adapter | 137.08 ns |
| Scalar-slot entry with the cached fallback adapter | 204.10 ns |

The cached adapter cost about 67 ns more per entry even with zero
fallbacks. At the measured Foundation entry rate of roughly 8,150 per
expansion, the callback adapter's 130 ns excess over VM-only would
account for about 1.06 ms if the leaf cost carried over. Foundation's
paired median needs to fall by about 2.92 ms to reach twice JSC's time.
This single-leaf estimate gives the scale of the entry cost. Even
under that estimate, Foundation would need to save more time by
replacing additional interpreted work.

#### Final five-plugin release gate

The region-enabled runner at `0683bcac` replayed the same five guests
with the frozen 15,303-entry combined catalog. Three fresh processes
per engine and guest on CPU 2 used 300 warmups and 101 measured
expansions. Full replies matched both VM-only WasmKit and JSC. In a
separate replay with an empty executable search path, every plugin
installed native entries and WasmKit was the only executed program.
Both catalog checksums matched before and after the gate.

| Held-out guest | VM only | Frozen catalog | JSC | Catalog / JSC |
| --- | ---: | ---: | ---: | ---: |
| Foundation | 2.522 ms | 1.127 ms | 0.240 ms | 4.70× |
| Stringify | 1.968 ms | 1.361 ms | 0.204 ms | 6.67× |
| AddBlocker | 2.604 ms | 1.110 ms | 0.223 ms | 4.99× |
| CaseDetection | 31.969 ms | 12.976 ms | 2.089 ms | 6.21× |
| KeyNames | 4.214 ms | 1.853 ms | 0.352 ms | 5.27× |

The catalog cut VM-only median latency by 31–59% across the five
guests. Every guest exceeded the strict under-2× JSC release gate.

#### Grouped native calls and prebound VM entry

The exact-guest diagnostic varies call grouping and VM entry
independently. The grouping build keeps the VM-facing entry set
fixed. It adds 80 native-only bodies for Foundation and 20 for
CaseDetection. Calls within a group use ordinary typed C calls. Edges
that fall back to the interpreter use the scalar bridge to populate
argument slots and resume with the instance's current memory view.
This factor measures both the added coverage and the direct edges.

The prebound runner captures the native adapter and record when it
installs each entry. It reads and writes the caller's existing scalar
slots, holds temporary invocation state on the native stack, and
borrows a fallback stack by re-entry depth. The interpreter resumes
at the caller's existing continuation through the host-call dispatch
path, including its memory refresh. This prototype has no dedicated
machine-code continuation jump.

The leaf loop ran 100,000 VM-to-native entries with zero fallbacks
per sample. On CPU 4, the median cached-adapter iteration fell from
221.62 ns to 102.69 ns with prebinding. The corresponding VM-only
iterations were 7.44 ns and 7.66 ns, giving an excess of about 214 ns
and 95 ns per crossing on this leaf. The callback adapter fell from
150.52 ns to 55.54 ns. Those measurements include loop and callee work.

The reverse crossing fixture executes the same leaf from a native
loop with a native callee or a cached interpreter fallback. The
median native iteration took 2.26 ns, and the fallback iteration
took 14.58 ns. The paired excess was 12.32 ns and includes the
change in execution tier for the leaf. The prebound runner's paired
excess was 12.84 ns.

Both optimized runners passed the grouped trap fixture. All variants
preserved the result, the write before the unreachable trap, and the
next invocation. The VM backtrace contains `trap`, `inner`, and
`run`. The ungrouped bridge retains `trap` and `inner`; grouped
execution retains only `trap`. Prebinding preserved the same
backtrace behavior within each grouping configuration.

The factorial replay used six rotating rounds on CPU 2, 150 warmups,
and 61 measured expansions per process. The full default replies
matched VM-only and JSC. Separate counted runs estimate warm
crossings per expansion.

| Exact guest | Configuration | Median | Time / JSC | VM → native | Native → VM |
| --- | --- | ---: | ---: | ---: | ---: |
| Foundation | Baseline | 3.822 ms | 14.51× | 8,150 | 697 |
| Foundation | Grouped | 3.480 ms | 13.21× | 7,414 | 285 |
| Foundation | Prebound | 2.717 ms | 10.31× | 8,150 | 697 |
| Foundation | Both | 2.498 ms | 9.48× | 7,414 | 285 |
| CaseDetection | Baseline | 14.512 ms | 6.91× | 30,439 | 6,401 |
| CaseDetection | Grouped | 12.079 ms | 5.75× | 24,656 | 5,725 |
| CaseDetection | Prebound | 10.518 ms | 5.01× | 30,439 | 6,400 |
| CaseDetection | Both | 8.619 ms | 4.10× | 24,654 | 5,722 |

Foundation's VM-only and JSC medians were 2.582 and 0.263 ms.
CaseDetection's were 31.870 and 2.101 ms. Both changes together
closed 40% of Foundation's baseline gap to twice JSC's time and
57% of CaseDetection's.

The transfer check used one frozen typed donor library with prebound
entry and regular interpreter fallback. The exact-guest groups were
outside this artifact. Validated matching prepared the binding records
without invoking a native compiler. Three rotating rounds on CPU 2
used 80 warmups and 31 timed expansions. Replies on the four supported
holdouts matched VM-only and JSC. The traced replay launched only
WasmKit, and the library and manifest checksums stayed fixed.

| Holdout | VM only | Frozen library and prebound entry | Time / JSC |
| --- | ---: | ---: | ---: |
| Foundation | 2.610 ms | 2.736 ms | 9.13× |
| Stringify | 2.064 ms | 2.159 ms | 8.91× |
| CaseDetection | 32.135 ms | 10.551 ms | 2.49× |
| KeyNames | 4.212 ms | 4.095 ms | 8.96× |
| AddBlocker | — | Rejected at binding | — |

AddBlocker's 8,740 globals exceed the prototype's one-global limit.
The raw vendored donor inputs also exceed that limit. Their optimized
donor forms passed separately as controls. TestingOpt119 reached
0.572 ms (1.15× JSC), and MMIOOpt119 reached 0.994 ms (1.05× JSC).
Both controls had two VM-to-native entries and four native-to-VM
fallbacks per expansion. The five-holdout release gate remains unmet.

#### Auditing direct entry in the frozen portable catalog

The frozen combined continuation catalog already enters native code
through the direct-threaded Wasm instruction stream. The linker
installs the native entry address in the Wasm function's instruction
sequence, keeps its frame layout, and retains the interpreter body
when a candidate cannot link. The emitter stores the result in the
original frame slots and tail-dispatches via the saved continuation.
The sampled CaseDetection symbol `wk_catalog_2_23419_entry` in the
frozen library loads the return PC and caller frame and ends its
same-instance return with an indirect jump. This is a different
entry ABI from the typed donor library's Swift adapter.

An isolated run reused the scalar leaf and 100,000-iteration Wasm
loop from the typed adapter experiment. The optimized portable
engine installed only the leaf. In three alternating runs on CPU 4
it took 4.51 ns per iteration, versus 6.86 ns VM-only. The
prebound typed adapter with a fallback cache took 97.42 ns per
iteration on the same leaf, versus 221.62 ns in the earlier cached
adapter run. These are whole-iteration costs from different native
emitters. The measurements establish the cost of the existing
portable direct path; they do not isolate dispatch latency in a
same-body three-way comparison.

A direct-entry fixture preserved the result, the unreachable trap,
the store before the trap, and recovery on the next call. Both VM
and catalog backtraces showed `inner` then `outer` in this fixture.
The prior typed grouping experiment still omitted logical frames
as documented above. Hardware branch-stack sampling failed on the
benchmark host. The cycle profile ranks hot instructions and
symbols; it cannot identify the execution frequencies of resolved
caller–callee edges. A grouped run for the frozen artifact needs
counts of those edges or equivalent tracing.

Portable and exact-guest whole-module AOT runs reproduced the full
VM replies for Foundation and Stringify. Each run used 2,000 warmups
and 3,001 timed expansions on CPU 6 under a user-cycle profile.
Whole-module AOT is a guest-specific diagnostic.

| Guest | Portable median | Whole-module AOT median | Catalog library cycles | VM call/return handler cycles | Other VM instruction cycles |
| --- | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.144 ms | 0.262 ms | 65.2% | 8.9% | 16.5% |
| Stringify | 1.383 ms | 0.217 ms | 25.0% | 14.1% | 47.5% |

The shares group flat samples by code location, so the call/return
column includes calls within the VM and leaves call-related work
inside native bodies in the catalog column. The Foundation gap
includes substantial time executing selected native bodies. On
Stringify nearly half of sampled cycles are in non-call VM
instructions, including loads, stores, and integer operations.
Reducing entry cost alone leaves that interpreted work in place.

Three rotating CaseDetection rounds on CPU 4 used the same request,
150 warmups, and 61 samples. The portable direct catalog took
13.424 ms, the original typed adapter 15.466 ms, and the prebound
typed adapter 11.371 ms. JSC took 2.216 ms. All replies matched.
The two typed-adapter variants shared their donor artifact and
records. The portable continuation catalog has different installed
bodies and call edges, so the portable-to-typed difference measures
the complete configurations.

The unchanged portable baseline ran three fresh processes per
engine and guest on CPU 2 with 300 warmups and 101 measured
expansions. All five holdouts and both optimized donor controls
installed catalog entries. Full replies matched VM-only and JSC.
A separate replay with an unavailable executable search path
spawned only WasmKit, and the catalog checksums stayed fixed.

| Guest | Portable median | JSC median | Portable / JSC |
| --- | ---: | ---: | ---: |
| Foundation | 1.123 ms | 0.243 ms | 4.63× |
| Stringify | 1.369 ms | 0.203 ms | 6.76× |
| AddBlocker | 1.105 ms | 0.222 ms | 4.99× |
| CaseDetection | 13.494 ms | 2.147 ms | 6.29× |
| KeyNames | 2.011 ms | 0.374 ms | 5.38× |
| TestingOpt119 (donor) | 2.202 ms | 0.396 ms | 5.56× |
| MMIOOpt119 (donor) | 3.427 ms | 0.721 ms | 4.76× |

#### Specializing hot Foundation resumes

The lazy linker audit identified `wk_oct25_bound_0_1755` as
Foundation function 2019, the exact counterpart of `wk_f2019` in
whole-module AOT. The catalog's shared body accounted for 5.02% of
sampled process cycles. Its native resumes enter through small
wrappers and dispatch through a 314-way jump table in the shared
body. The whole-module implementation keeps the control flow in
one typed function with native call and return. In the catalog
body's 310-sample annotation, about 16% of the weight landed on
two instructions in the shared prologue and dispatch, subject to
sampling skid. This identified an avoidable step but left a
limited process-wide margin.

The diagnostic relink specializes 13 wrappers near sampled resume
blocks. Each enters a closed copy of its original C segment or
small segment group directly. The manifest is byte-identical and
the installed set remains at 1,064 functions. Call operands,
call destinations, Wasm frame slots, and the entry ABI are the
same. Relinking the original objects without the replacement
reproduced the control library byte for byte.

Eight rotating rounds on CPU 2 used 300 warmups and 101 timed
expansions. The control median was 1.173 ms and the split median
was 1.170 ms. The median paired change was 0.7% slower. VM-only
took 2.613 ms and JSC 0.255 ms. The split made no measurable
improvement, so it did not advance to the portable gate.

The default and alternate successful replies matched, and the
alternate memory trap retained the same 51 guest frames. A
focused fixture exercised both shared and split resumes and
confirmed the trap kind, guest memory write, recovery on the
next invocation, and named frames.

The warm macro-level recovery check sent two valid requests, then
the trap request, then another valid request to the same guest.
Foundation's injected trap varied between stack exhaustion and
bounds failure even in VM-only and in the control. The subsequent
expansion trapped out of bounds in all variants. This sequence
did not establish deterministic warmed trap parity.

#### Stringify coverage for the hot function at index 32440

The VM-only self-time profile ranked absolute function 32440
(defined index 32426) first at 66.85 ms of profiled self time,
or 7.1% of that profile. The next-ranked function, 32448, already
installed as `wk_catalog_2_33136`. The next missing functions
included 59 (36.69 ms), 32628 (17.64 ms), and 138 (16.26 ms).
Across the top 80, the lazy linker audit observed an installation
for every exact or bound catalog match. The other functions had
no key in the selected catalog and the emitter could lower them.
This ranks functions by their VM-only self time; the mixed-mode
hardware samples do not identify the guest PC in an interpreted
frame. Function 32440 contains a loop with memory accesses and
calls. The region-pack toggle below is an aggregate test of
existing region coverage, without a per-loop hit count.

An exact-guest diagnostic added only 32440. The lazy native set
grew from 1,033 to 1,034, with the other installed symbols
identical. In eight paired rounds on CPU 6 the median went from
1.399 to 1.264 ms, a **10.1% paired reduction**. VM-only took
2.064 ms and JSC 0.216 ms. Separate mixed-mode cycle profiles
placed 48.75% of the baseline samples in non-call VM handlers
and 43.64% after the addition, while overall sampled cycles
fell from 31.52 to 29.17 billion. With the same region pack
enabled in both configs, four paired rounds showed a smaller
2.7% median paired reduction (1.431 to 1.383 ms by separate
medians). Both sensitivity runs are diagnostics.

TestingOctober25Opt119 function 32918 has the same
literal-bound Wasm key as Stringify function 32440. Compiling
that donor body offline and relinking it with the original
portable catalog yielded a single frozen library and manifest.
The catalog matcher installed the donor body from the
validated key and dependencies, with no Stringify-native
object used in that artifact.

The default reply, trap kinds on two alternate requests, and
ordered backtrace frames matched VM-only for the donor
variant. After two successful requests, both trap requests
were followed by a retry in the same instance. VM, control,
and donor each trapped on retry, with the same trap kinds
across three runs per request. The isolated resume fixture
recovered successfully and preserved its write before the
trap.

The frozen donor variant passed the full-reply check on all five
holdouts and both donor controls. Each check traced WasmKit as
the only executable with an unavailable executable search path.
Both catalog checksums matched before and after the sweep. Three
rotating rounds used 180 warmups and 61 samples on CPU 2.

| Guest | Frozen control | Added donor body | VM-only | Donor / JSC |
| --- | ---: | ---: | ---: | ---: |
| Stringify | 1.394 ms | 1.252 ms | 2.011 ms | 5.54× |
| Foundation | 1.120 ms | 1.135 ms | 2.668 ms | 4.37× |
| CaseDetection | 12.889 ms | 13.533 ms | 31.512 ms | 6.45× |
| KeyNames | 1.983 ms | 1.995 ms | 4.544 ms | 5.32× |
| AddBlocker | 1.120 ms | 1.130 ms | 2.620 ms | 4.99× |
| TestingOpt119 (donor control) | 2.081 ms | 2.101 ms | 4.883 ms | 4.36× |
| MMIOOpt119 (donor control) | 3.414 ms | 3.444 ms | 9.435 ms | 4.46× |

Only Stringify installed an additional body in this sweep. Its
median fell by 10.2%. The CaseDetection median increased by 5.0%
despite an unchanged installed count. The cause of that shift
was outside the scope of the paired sweep. Every holdout
remained above the release gate.

#### Expanding coverage with matched donor bodies

This sweep starts from the frozen artifact that added the
TestingOctober25Opt119 body for Stringify function 32440. For
each of five guests, it ranks VM-only self time by function and
cross-references the lazy linker audit to find bodies without an
observed standalone installation. These profiles prioritize the
search. Inlining, partial native regions, and work between calls
mean their weights cannot measure residual mixed-mode cycles.

The search screened normalized C shapes from independent Testing,
MMIO, and NodeInventory builds. A C match only nominated a
candidate. The builder emitted the donor continuation and
required equality with a target's literal-bound Wasm key before
adding it to the manifest. The ordinary catalog loader still
checked frame requirements and dependencies. The builder retained
48 distinct new donor keys, with the previous catalog and
Stringify donor body carried forward. For example, one
NodeInventoryRaw60 body linked to definitions in Stringify,
CaseDetection, and KeyNames. No native body came from one of the
five measured guests.

The same five replay requests informed candidate selection, so
the gate on those requests tests the tuned batch. The separate
requests check semantic parity.

Three rotating process rounds on CPU 2 used 180 warmups and 61
measured expansions. Every full reply matched VM-only and JSC.
The traced candidate replay launched only WasmKit for all seven
guests, and both catalog files retained their checksums.

| Guest | Frozen control | Expanded catalog | VM-only | Median paired change | Expanded / JSC |
| --- | ---: | ---: | ---: | ---: | ---: |
| Stringify | 1.379 ms | 1.334 ms | 2.189 ms | −3.3% | 5.27× |
| Foundation | 1.257 ms | 1.198 ms | 2.721 ms | −2.3% | 4.15× |
| CaseDetection | 13.050 ms | 12.340 ms | 33.235 ms | −6.3% | 5.59× |
| KeyNames | 1.854 ms | 1.756 ms | 4.183 ms | −5.4% | 4.84× |
| AddBlocker | 1.125 ms | 1.090 ms | 2.644 ms | −3.1% | 4.74× |
| TestingOpt119 (donor control) | 2.045 ms | 2.053 ms | 4.907 ms | +1.5% | 4.67× |
| MMIOOpt119 (donor control) | 3.447 ms | 3.478 ms | 9.460 ms | +0.9% | 4.57× |

The lazy linker audit observed 7 additional installations on
Foundation, 15 on Stringify, 20 on CaseDetection, 17 on
KeyNames, and 12 on AddBlocker. A separate counter run on CPU 12
recorded 9.9% fewer retired user instructions on CaseDetection
with 200 warmups and 500 samples per process. Its process cycle
count fell by 9.4%. The same counter test on Stringify measured
2.8% fewer instructions and 0.8% more cycles.

The ten alternate requests matched VM-only and the control.
All three trap cases preserved their ordered guest frames.
Stringify's warmed retries again produced matching traps.
Foundation's first warmed trap remained inconclusive because
the control varied between stack exhaustion and bounds failure.
Every configuration then trapped out of bounds on retry.

#### Transfer to two new macro plugins

The expanded 48-body catalog and its predecessor were frozen
before this replay. Two new Wasm executables used the SwiftSyntax
example implementations `OptionSetMacro` (member role) and
`AddAsyncMacro` (peer role). Each executable registered only its
designated macro. The build reused the Swift 6.2.0 Wasm SDK and
the SwiftSyntax library objects from the KeyNames fixture,
compiled the new plugin sources to Wasm, and optimized them with
Binaryen 121. This tests transfer to new macro implementations
with the same library and toolchain family. Neither plugin nor
its requests participated in donor or body selection.

The successful requests expand an eight-case options enum and
a callback-to-async peer function. Separate requests expect
diagnostics for an options struct without its nested enum and
for applying the async macro to an already-async function.
The benchmarks use full parsed reply equality, rotate the
engines on CPU 2, and use 300 warmups and 101 measured
expansions per process. During the traced candidate replays,
WasmKit ran with an unavailable executable search path.

Six rotating rounds produced the following medians. The expanded
catalog installed 16 additional entries in each plugin, from
1,271 to 1,287 for Options and from 1,275 to 1,291 for AsyncPeer.

| New plugin | Prior catalog | Expanded catalog | VM-only | JSC | Expanded / JSC |
| --- | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 10.129 ms | 9.582 ms | 22.318 ms | 1.561 ms | 6.14× |
| AsyncPeerPlugin | 3.618 ms | 3.384 ms | 8.062 ms | 0.645 ms | 5.25× |

The expanded catalog saved 57.1% and 58.0% versus VM-only.
The median paired reductions versus the prior catalog were
5.4% and 6.6%. Both successful expansions and both diagnostics
matched VM-only and JSC in full. In a separate same-instance
check, a valid request following each diagnostic reproduced
the VM's successful expansion. The checksums of both artifacts'
replay inputs and the expanded catalog were verified after the
sweep. The traced candidate reply for each plugin launched
only WasmKit.

Separate flat user-cycle profiles attributed 64.1% of Options
cycles and 59.2% of AsyncPeer cycles to catalog code. Non-call
VM instruction handlers accounted for 21.4% and 19.0%, while
VM call and return handlers accounted for 7.4% and 7.2%.
These are process-wide symbol-location shares and include
startup. They do not count call work performed inside catalog
bodies. The new workloads independently confirm that the
remaining gap includes a large cost inside native catalog
code. Both miss the under-2× release gate.

#### Donor-trained PGO for hot catalog bodies

This experiment holds the expanded 48-body catalog manifest
fixed. It ranks native body fragments in cycle profiles of
TestingOpt119, MMIOOpt119, and NodeInventoryLinkOnly62. The
24 selected fragments account for 9.84%, 23.82%, and 5.94% of
the sampled process cycles, respectively. Neither OptionsPlugin
nor AsyncPeerPlugin informed the ranking or the compiler profile.

The relink localizes the original exported wrappers in the
affected objects and supplies matching wrappers rebuilt from
the same donor sources. Existing separately compiled resume
overrides keep their exports. Both comparison libraries use
the same relink and Clang 21 O2 flags. The candidate adds
an instrumentation profile collected from the three donor
replays. Instrumentation stays in the training library.
The original frozen artifact serves as a third control for
differences introduced by rebuilding and relinking.

The manifest bytes and visible dynamic symbol sets are identical
between the O2 relink and the PGO relink. The instrumented donor
replies matched the frozen artifact on all three training requests.
Despite the selected fragments' prominence in the donor profiles,
their symbols account for only 1.52% of sampled OptionsPlugin
cycles and 1.20% of AsyncPeerPlugin cycles in the earlier frozen
catalog profiles. The donor ranking therefore targets only a small
part of those workloads.

The frozen PGO relink and O2 control had identical exported symbol
sets and identical manifests. All five gate replies and both donor
controls matched VM-only and JSC, and each traced candidate replay
launched only WasmKit. Ten alternate requests matched the control,
including the three trap kinds and their guest backtraces. On the
independent plugins, the diagnostics and subsequent valid expansions
in the same instance also matched VM-only.

Three gate rounds on CPU 4 used 180 warmups and 61 measured
expansions. The paired changes compare the PGO and O2 relinks.

| Guest | O2 relink | PGO relink | Median paired change | PGO / JSC |
| --- | ---: | ---: | ---: | ---: |
| Stringify | 1.377 ms | 1.380 ms | +0.2% | 5.34× |
| Foundation | 1.179 ms | 1.172 ms | −0.8% | 4.35× |
| CaseDetection | 13.107 ms | 12.902 ms | −2.4% | 5.48× |
| KeyNames | 1.931 ms | 1.883 ms | −1.9% | 4.69× |
| AddBlocker | 1.217 ms | 1.223 ms | +1.2% | 5.03× |
| TestingOpt119 (donor control) | 2.144 ms | 2.157 ms | +1.3% | 4.50× |
| MMIOOpt119 (donor control) | 3.875 ms | 3.659 ms | −3.0% | 4.24× |

A separate counter replay on CPU 6 used 200 warmups and 401 timed
expansions. OptionsPlugin's user cycles fell by 3.8% and branch
misses by 4.2%; retired instructions changed by less than 0.1%.
AsyncPeerPlugin's user cycles fell by 0.9% and branch misses by
3.1%, also with less than a 0.1% instruction change. These
process-level counts include startup.

The independent macro replay used six rotating rounds on CPU 2,
300 warmups, and 101 measured expansions. The catalog installed
1,287 entries for OptionsPlugin and 1,291 for AsyncPeerPlugin in
all three native configurations.

| Independent plugin | Original frozen | O2 relink | PGO relink | Median paired change vs O2 | PGO / JSC |
| --- | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 10.535 ms | 10.451 ms | 10.086 ms | −3.9% | 6.06× |
| AsyncPeerPlugin | 3.491 ms | 3.505 ms | 3.364 ms | −1.3% | 5.14× |

All full replies and diagnostics matched VM-only and JSC, and
the traced candidate replays launched only WasmKit. The catalog
and guest checksums matched before and after both gates. No guest
cleared the under-2× JSC gate.

#### Clang O3 on donor-ranked catalog bodies

The catalog keeps explicit checks on scalar linear-memory accesses.
WasmKit can fall back to malloc-backed storage when the virtual
reservation fails, even with mprotect configured. Direct-threaded
execution can also switch the active memory. A guarded catalog
would need to verify that the active memory has a suitable
reservation and fault handler at every eligible entry. Wasmtime
checks the reservation against the maximum index plus the access
offset and width before it elides the explicit check. WAMR
establishes the thread-local signal environment for AOT invocation.
Neither condition follows from the portable catalog ABI.

The 90 donor-ranked C fragments in this experiment contain 12,394
scalar loads and 6,296 scalar stores in the emitted source. Of the
loads, 12,339 have an offset plus width within the default 64 KiB
guard. These are static sites, including repeated code in resume
functions. The guard-size test alone cannot justify check removal.

The relink compares Clang 21 O2 and O3 for these same 90 fragments.
Both use the same native calling convention and object order. The
preexisting independently emitted resume overrides retain their
exports. The catalog manifest and dynamic export names are
identical across the two relinks. The donor selection accounts for
21.62% of sampled user cycles on TestingOpt119, 39.43% on
MMIOOpt119, and 16.82% on NodeInventoryLinkOnly62. The same symbols
account for only 3.28% on independent OptionsPlugin and 2.97% on
AsyncPeerPlugin in the earlier frozen-catalog profiles.

O3 produced identical object text before relocation for 40 of the
90 fragments. The recompiled objects contain 1,845,124 bytes of
text with O3 and 1,837,548 bytes with O2, a 0.41% increase.

The holdout and donor controls used three rotating rounds on CPU 4,
180 warmups, and 61 measured expansions per process. Paired change
is the median of the per-round O3/O2 changes.

| Guest | O2 relink | O3 relink | VM-only | JSC | Paired change | O3 / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Stringify | 1.347 ms | 1.377 ms | 2.198 ms | 0.262 ms | +2.7% | 5.25× |
| Foundation | 1.177 ms | 1.207 ms | 2.737 ms | 0.279 ms | +0.8% | 4.33× |
| CaseDetection | 12.541 ms | 12.727 ms | 34.230 ms | 2.317 ms | +1.5% | 5.49× |
| KeyNames | 1.920 ms | 1.918 ms | 4.636 ms | 0.394 ms | +0.9% | 4.87× |
| AddBlocker | 1.202 ms | 1.195 ms | 2.897 ms | 0.249 ms | -0.2% | 4.80× |

Donor controls used the same replay procedure.

| Guest | O2 relink | O3 relink | VM-only | JSC | Paired change | O3 / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.187 ms | 2.144 ms | 5.385 ms | 0.535 ms | -1.9% | 4.00× |
| MMIO | 3.768 ms | 3.700 ms | 10.229 ms | 0.811 ms | -0.2% | 4.56× |

The independent guests used four rotating rounds on CPU 2, 200
warmups, and 81 measured expansions per process. The original frozen
catalog's medians were 10.446 ms on OptionsPlugin and 3.716 ms on
AsyncPeerPlugin.

| Guest | O2 relink | O3 relink | VM-only | JSC | Paired change | O3 / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 10.304 ms | 10.429 ms | 24.174 ms | 1.685 ms | +1.2% | 6.19× |
| AsyncPeerPlugin | 3.707 ms | 3.695 ms | 8.697 ms | 0.738 ms | -0.1% | 5.01× |

The O2 and O3 relinks installed the same number of native entries
on every guest. Full replies matched VM-only and JSC across the
nine replays. WasmKit was the sole executable in the candidate
traces. Ten alternate requests matched the VM, including three
trapping requests with backtrace parity. Both independent plugins
returned matching diagnostics and then reproduced the valid reply
in the same instance. The candidate checksums matched before and
after both benchmark sweeps.

O3 improved the Testing donor control by 1.9% in the paired replay.
The independent guests changed by +1.2% and −0.1%, with O3 still
at 6.19× and 5.01× JSC. The five tuning holdouts ranged from 4.33×
to 5.49× JSC. The original frozen catalog remains selected.

#### Coverage and the whole-module ceiling on independent plugins

The same frozen catalog from the independent transfer experiment
installed 1,287 entries on OptionsPlugin and 1,291 on AsyncPeerPlugin
in a lazy-binding audit. Cross-referencing those function indices
with a separate VM-only self-time profile assigns 92.2% and 91.3%
of the corresponding VM-only self time to functions that received
native entries.

For each guest, 75 of the 80 VM functions with the largest self
times installed native entries. The five misses were eligible for
the continuation emitter but had neither an exact key nor a
literal-bound key in the frozen manifest. Those misses account
for 5.23% of OptionsPlugin and 5.01% of AsyncPeerPlugin VM-only
self time. The other missing functions outside the top 80 account
for 2.61% and 3.73%, respectively. A shape scan normalized literals
and link operands in 11 archived donor builds. It found no candidate
for the five OptionsPlugin misses and one candidate among the
AsyncPeerPlugin misses. That candidate accounts for 0.31% of
AsyncPeerPlugin's VM-only self time. A shape hit is a candidate
for emitter and linker validation.

The hottest sampled frozen-catalog symbol on both guests was
`wk_catalog_2_33128_body`. It linked to function 33176 in OptionsPlugin
and 33156 in AsyncPeerPlugin, counting imports. Its 1,185-byte
body has a resume selector and indirect continuation jumps.
The corresponding whole-module bodies are each 698 bytes.
They use direct calls to other compiled guest functions and
a machine return.

The matched replay used four rotating process rounds, 240 warmups,
and 101 timed expansions. OptionsPlugin ran on CPU 2 and
AsyncPeerPlugin on CPU 4. Both were already-built Wasm inputs.
The whole-module controls were compiled separately with Clang 21
O2 from each exact guest. The frozen portable arm used the same
donor library and manifest for both guests.

| Independent guest | VM-only | Frozen portable | Exact whole-module AOT | JSC | Portable / JSC | Whole / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 23.355 ms | 10.536 ms | 2.060 ms | 1.734 ms | 6.07× | 1.19× |
| AsyncPeerPlugin | 8.915 ms | 3.793 ms | 0.832 ms | 0.807 ms | 4.70× | 1.03× |

Successful and diagnostic replies matched across all four modes.
The portable replay used an unavailable executable search path,
and after the affinity wrapper the trace showed only WasmKit.
The portable artifact and input hashes matched before and after
the sweep. The exact-guest AOT libraries are diagnostic controls.

Three hardware-counter pairs per engine subtract a one-sample
process from a 301-sample process with the same 200 warmups.
The table reports median user-mode events per additional expansion.

| Guest | Engine | Cycles | Retired instructions | Branch misses | Indirect branch misses |
| --- | --- | ---: | ---: | ---: | ---: |
| OptionsPlugin | VM-only | 97.92 M | 138.32 M | 2,090,016 | 2,070,570 |
| OptionsPlugin | Frozen portable | 41.38 M | 53.56 M | 445,245 | 390,756 |
| OptionsPlugin | Exact whole-module AOT | 8.40 M | 27.46 M | 17,989 | 4,953 |
| AsyncPeerPlugin | VM-only | 34.71 M | 48.99 M | 757,868 | 749,181 |
| AsyncPeerPlugin | Frozen portable | 15.11 M | 19.25 M | 169,172 | 147,470 |
| AsyncPeerPlugin | Exact whole-module AOT | 3.22 M | 9.77 M | 8,701 | 2,281 |

The whole-module controls retire about half as many instructions
and record 65 to 79 times fewer indirect branch misses than the
portable runs. The guest-wide counters combine ABI, code
generation, and coverage differences. Coupled with the binding
audit, they prioritize work on the compiled paths the catalog
already covers. The frozen catalog still misses the under-2× JSC
gate on both independent plugins.

#### Direct entry and resume dispatch in donor bodies

These probes start from the Clang 21 O2 relink of 90 donor-ranked
fragments. Both retain the frozen manifest, installed function counts,
and visible dynamic symbols. Each replaces only its selected objects
and links the same remaining objects in the same order.

The resume switch probe trained on TestingOpt119, MMIOOpt119, and
three NodeInventoryLinkOnly62 requests. It used instrumented counts
from the exported entry and resume wrappers. Out of the candidate
bodies with at least six switch cases, it selected 11 whose busiest
selector had at least 45% of the counted dispatches, with at least
1,000 dispatches in the five replays. A conditional branch bypasses
the original switch for that selector. Ten selected selectors were
initial entries and one was a resume. Disassembly confirmed a
conditional branch ahead of the jump table in the busiest donor
body, whose entry accounted for 6.28 million of its 6.79 million
counted wrapper executions. A later instrumented replay recorded
zero calls to these selected wrappers on either independent guest.

The second probe uses a static rule on the same donor fragments.
It specializes only the initial entry in bodies with a single resume
and at most 12 KiB of C in the shared body. Clang inlines the clone
with a constant selector into the entry wrapper and retains the
original body for the resume wrapper. Ten fragments met the rule.
The rule was motivated by the independent workload audit and uses
only donor source to build the artifact. On both independent
guests, five of the ten entries executed in an instrumented replay.
Across the handshake and 200 expansions, the selected entries had
11.18 million invocations on OptionsPlugin and 3.66 million on
AsyncPeerPlugin.

The two experiments ran separate matched sweeps. Holdouts and donor
controls used three rotating rounds with 180 warmups and 61 timed
expansions on CPU 4 for the switch probe and CPU 12 for the entry
clone. OptionsPlugin and AsyncPeerPlugin used four rounds with
200 warmups and 81 timed expansions on CPUs 2 and 6, respectively
for the two probes. Paired change is the median per-round change.

| Guest | Switch probe O2 → variant | Paired change | Variant / JSC | Entry clone O2 → variant | Paired change | Variant / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Stringify | 1.388 → 1.379 ms | -0.8% | 5.58× | 1.480 → 1.516 ms | +1.8% | 5.15× |
| Foundation | 1.192 → 1.241 ms | -0.7% | 4.20× | 1.416 → 1.337 ms | -5.6% | 3.88× |
| CaseDetection | 13.042 → 13.358 ms | +2.6% | 5.69× | 13.640 → 14.203 ms | +2.9% | 5.52× |
| KeyNames | 2.210 → 1.995 ms | -9.2% | 5.05× | 2.017 → 2.000 ms | +0.7% | 4.92× |
| AddBlocker | 1.307 → 1.301 ms | -0.5% | 4.57× | 1.254 → 1.239 ms | -0.1% | 4.93× |

Donor controls used the same procedure.

| Guest | Switch probe O2 → variant | Paired change | Variant / JSC | Entry clone O2 → variant | Paired change | Variant / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.732 → 2.705 ms | +1.9% | 4.00× | 2.357 → 2.409 ms | +1.1% | 4.86× |
| MMIO | 4.228 → 4.253 ms | -2.0% | 4.11× | 3.687 → 3.741 ms | +1.5% | 4.60× |

The two independent plugins were also replayed with each frozen
artifact.

| Guest | Switch probe O2 → variant | Paired change | Variant / JSC | Entry clone O2 → variant | Paired change | Variant / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 10.654 → 11.114 ms | +4.3% | 6.24× | 11.369 → 11.666 ms | -1.0% | 5.92× |
| AsyncPeerPlugin | 4.249 → 4.254 ms | +0.0% | 4.86× | 3.894 → 3.824 ms | -0.1% | 4.99× |

A KeyNames instrumented replay reached zero wrappers from the
switch probe's selected bodies. The six-pair timing repeat on
CPU 2 measured a 0.7% reduction, compared with 9.2% in the
initial gate.

In separate hardware-counter pairs, the switch probe recorded
2.4% fewer indirect branch misses on Testing and 6.2% fewer on
MMIO. On the independent guests the entry clone reduced retired
branches by 1.4% and 1.3%, respectively, while cycles rose by
4.7% and 2.0%. The aggregate counters include all code executed
during an expansion.

Both libraries matched the full replies across the seven
holdouts and independent plugins and the two donor controls.
The candidate traces launched only WasmKit. Ten alternate
requests reproduced the same replies or traps. All three
trapping requests preserved guest backtraces. The independent
plugins matched the VM's diagnostics and subsequent successful
expansion in the same instance.

The original frozen catalog remains selected. Both probes stayed
above twice JSC's median expansion time on every guest.

#### Broad typed calls through linked catalog entries

This relink replaces 3,638 entries from eight archived donor
groups in the selected frozen catalog. It uses the original
manifest and exports. The generator uses donor C with scalar
signatures, at most six scalar parameters, at most one result,
and fixed operands on entries that call other functions. Calls
that require the linked frame-image form stay in continuations.
Both library variants use the same linker and base objects.

A typed caller checks the existing Wasm stack bound, reads the
callee entry selected by the catalog linker, and finds a typed
body registered with that address and scalar signature. It uses
an ordinary machine call on a hit. On a miss, depth limit, or
trap, it restores the guest values and unwinds the machine calls
before resuming the existing handler. The original resume
entries remain available to that handler.

The second variant also looks up typed targets on validated
private-table cache hits. It uses 1,726 eligible indirect call
sites. The diagnostic binds the existing C cache handler for a
checksum-verified engine binary. The table cache's selector and
type check, write invalidation, stack check, and fallback remain
in effect. The dedicated fixture observed 498 typed table hits
and matched table replacement, a null-entry trap, and recovery.
With the cache disabled it produced the same results with zero
typed table hits. The direct-call fixtures matched memory growth,
prior stores, native and VM traps, guest backtrace depth, nested
exceptions, stack exhaustion, and recovery.

The direct and cached comparisons ran as separate sweeps.
The five tuning holdouts and the donor controls ran three
rotating rounds on CPU 4 with 180 warmups and 61 measured
expansions. The two independent plugins ran four rounds on
CPU 2 with 200 warmups and 81 measurements. Paired change is
the median of each round's latency change.

| Guest | Continuations → typed direct | Paired change | Typed direct → with cached indirect calls | Paired change | Cached / JSC |
| --- | ---: | ---: | ---: | ---: | ---: |
| Stringify | 1.340 → 1.372 ms | +2.3% | 1.513 → 1.667 ms | +4.8% | 5.22× |
| Foundation | 1.194 → 1.224 ms | +2.3% | 1.428 → 1.468 ms | +0.4% | 3.85× |
| CaseDetection | 13.574 → 14.060 ms | +3.6% | 15.097 → 16.074 ms | +2.4% | 6.40× |
| KeyNames | 2.343 → 2.779 ms | +18.5% | 2.110 → 2.121 ms | +0.8% | 5.19× |
| AddBlocker | 1.435 → 1.436 ms | +0.0% | 1.312 → 1.282 ms | -2.3% | 5.00× |

Donor controls.

| Guest | Continuations → typed direct | Paired change | Typed direct → with cached indirect calls | Paired change | Cached / JSC |
| --- | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.866 → 3.128 ms | +9.2% | 2.356 → 2.341 ms | +2.1% | 4.75× |
| MMIO | 3.895 → 4.120 ms | +2.4% | 4.053 → 4.006 ms | -2.5% | 4.53× |

Independent plugin replays.

| Guest | Continuations → typed direct | Paired change | Typed direct → with cached indirect calls | Paired change | Cached / JSC |
| --- | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 11.150 → 11.371 ms | +4.9% | 12.320 → 12.538 ms | +1.2% | 6.93× |
| AsyncPeerPlugin | 4.683 → 4.981 ms | +6.0% | 4.126 → 4.079 ms | -1.2% | 5.52× |

Instrumented runs counted successful lookups in the typed
registry. The estimates subtract one measured expansion from
21 with the same 25 warmups. All 3,638 entries registered
successfully. Counts exclude calls that reach the ordinary
handler before the lookup.

| Guest | Typed calls per expansion, direct | Typed calls per expansion, with cached indirect |
| --- | ---: | ---: |
| CaseDetection | 80,473 | 96,085 |
| OptionsPlugin | 77,386 | 92,849 |
| AsyncPeerPlugin | 25,944 | 30,852 |
| Testing | 556 | 980 |
| MMIO | 2,162 | 5,381 |

The cached variant completed about 20% more typed calls on the
two independent plugins. In separate hardware-counter runs the
direct variant retired 23.0% and 21.8% more instructions on
OptionsPlugin and AsyncPeerPlugin than the continuation control.
Indirect branch misses fell by 14.0% and 8.6%. In an Options
profile, the registry lookup accounted for 3.45% of sampled
instructions in the direct variant and 4.37% in the cached
variant. The remaining instruction increase also includes entry
conversion, calls, exits, and changes in generated body code.

Both frozen libraries matched VM-only and JSC replies on all
nine workloads. Candidate process traces launched only WasmKit.
The ten alternate requests matched the VM's replies and trap
kinds, and all three trapping requests preserved their guest
backtraces. The independent plugins recovered in the same
instance after their diagnostic requests. Library, index,
and runner checksums were verified for both sweeps. The
continuation catalog remains selected.

#### Frame headers and the private typed-call register convention

These experiments start from the frozen 3,638-entry typed catalog
with direct and cached indirect calls. Both keep the linked call
targets, registry, continuation fallback, exported ABI, and
manifest fixed. They use the same checksum-verified engine for
the private-table cache handler.

The first relink defers the three guest frame-header stores on
15,739 native call sites. Typed bodies use explicit frame and
operand pointers. The saving slots carry the interpreter frame
chain. When a body requests a VM exit, each suspended caller
restores its child's header while the machine stack unwinds.
The published frame chain is then available to the interpreter
and trap handler. The frame-capacity check stays before the
native call.

The second relink uses Clang's x86-64 `preserve_none` calling
convention on the private typed definitions and their matching
function-pointer types. The VM-facing entries and registry
helper keep their existing conventions. For example, the C
compiler emitted six register pushes in the original
`typed_33128` prologue and one in the new convention. Other
callers can spill values across the same call.

Both variants passed fixtures with ordinary typed calls, a
nested VM exit, memory growth, stores before a trap, trap
backtraces, and recovery. The private-table fixture exercised
498 typed hits per variant and preserved table replacement,
the null-entry trap, and recovery with the cache enabled and
disabled.

The matched sweeps compare both probes with the original typed
catalog, the continuation catalog, VM-only, and JSC. The
holdout and donor-control runs used three rotating rounds on
CPU 4 with 180 warmups and 61 measured expansions. The
independent-plugin runs used four rounds on CPU 2 with 200
warmups and 81 measurements. Paired change compares each
probe with the typed control within each round.

| Guest | Continuations | Typed control | Deferred headers | Paired change | Private ABI | Paired change | JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Stringify | 1.422 ms | 1.528 ms | 1.513 ms | +0.0% | 1.557 ms | +2.1% | 0.272 ms |
| Foundation | 1.328 ms | 1.517 ms | 1.461 ms | -2.0% | 1.462 ms | -0.4% | 0.365 ms |
| CaseDetection | 14.024 ms | 14.751 ms | 15.488 ms | +3.3% | 15.861 ms | +0.6% | 2.523 ms |
| KeyNames | 1.987 ms | 2.093 ms | 2.101 ms | +0.3% | 2.185 ms | +3.7% | 0.416 ms |
| AddBlocker | 1.197 ms | 1.282 ms | 1.284 ms | +0.3% | 1.269 ms | -1.3% | 0.250 ms |

Donor controls.

| Guest | Continuations | Typed control | Deferred headers | Paired change | Private ABI | Paired change | JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.217 ms | 2.261 ms | 2.246 ms | -1.0% | 2.267 ms | -0.2% | 0.477 ms |
| MMIO | 3.742 ms | 3.915 ms | 3.834 ms | -1.7% | 3.966 ms | +2.1% | 0.831 ms |

Independent plugin replays.

| Guest | Continuations | Typed control | Deferred headers | Paired change | Private ABI | Paired change | JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 11.350 ms | 12.165 ms | 12.156 ms | -0.6% | 12.366 ms | +1.8% | 1.912 ms |
| AsyncPeerPlugin | 3.771 ms | 4.075 ms | 4.046 ms | -0.4% | 4.168 ms | +3.2% | 0.750 ms |

Three hardware-counter pairs subtract a one-sample process
from a 201-sample process with the same 150 warmups. On
OptionsPlugin and AsyncPeerPlugin respectively, deferring
headers cut retired instructions by 0.83% and 0.32% and
indirect branch misses by 5.76% and 1.24%. The private
register convention cut instructions by 3.18% and 2.57%.
Its indirect branch misses increased by 0.92% and 6.97%.

Each variant matched VM-only and JSC replies on all nine
workloads. The candidate process traces launched only
WasmKit. Alternate trapping requests matched trap kinds
and guest backtraces. Both independent plugins matched the
diagnostic reply and the next valid expansion in the same
instance. The runner and catalog hashes matched before and
after both sweeps.

The frozen continuation catalog remains selected. Both
typed probes remain above the under-2× JSC release gate.

#### Link-time binding for typed direct calls

The typed direct catalog normally reads the installed callee head
and checks its scalar signature in the native registry on each
call. In this probe the loader resolves the typed head after it
has linked the actual guest target. Version-12 instruction
streams allocate one preceding metadata word per call ordinal.
The typed body indexes that prefix while the handler
and resume stream keeps its original layout. Stack and depth
checks stay on the call path.

Eager linking fills the slot after all native heads are known.
Lazy linking leaves the slot empty until the existing compiling
call resolves and publishes the compatible callee. Calls with a
frame mismatch, unavailable head, or signature mismatch use
the original handler. Indirect calls retain the base behavior.
The new format version requires the typed resolver export.
The older loader ran the version-12 artifact in VM mode,
installed zero native entries, and reproduced the full reply.

The relink changes 14,013 direct sites in the same 3,638-entry
donor catalog. The only new export is the resolver used by the
loader. The index payload differs only in the format version.
Lean checks that the prefix leaves the original operands at
their relative positions and that a slot published from a stable
callee supplies the same target as runtime lookup. The proof is
in `PreboundTypedOperands` in
`Documentation/Proofs/MixedTierCalls.lean`.

The rebinding fixture matched the VM with both eager and lazy
linking. It reached three prebound calls in eager mode and two
in lazy mode on the original and rebound guest. It also checked
memory growth, a store before a trapping VM call, trap backtraces,
and successful execution after the trap. The version-12 loader
rejects an artifact missing the resolver export.

The performance sweeps use the same whole-module-optimized
runner for both libraries. The holdouts and donor controls ran
three rotating rounds on CPU 4 with 180 warmups and 61 timed
expansions. The independent guests ran four rounds on CPU 2 with
200 warmups and 81 measurements. Paired change is the median
per-round latency change.

| Guest | Typed lookup | Prebound | Paired change | VM-only | JSC | Prebound / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Stringify | 1.622 ms | 1.609 ms | -0.5% | 2.580 ms | 0.310 ms | 5.19× |
| Foundation | 1.415 ms | 1.409 ms | +2.7% | 3.122 ms | 0.348 ms | 4.05× |
| CaseDetection | 14.882 ms | 14.464 ms | -6.7% | 36.571 ms | 2.395 ms | 6.04× |
| KeyNames | 2.120 ms | 2.074 ms | -1.8% | 4.864 ms | 0.397 ms | 5.22× |
| AddBlocker | 1.305 ms | 1.271 ms | -2.6% | 3.015 ms | 0.251 ms | 5.06× |

Donor controls.

| Guest | Typed lookup | Prebound | Paired change | VM-only | JSC | Prebound / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.336 ms | 2.343 ms | +1.7% | 5.712 ms | 0.519 ms | 4.52× |
| MMIO | 4.030 ms | 3.947 ms | -1.6% | 10.709 ms | 0.884 ms | 4.47× |

Independent plugins.

| Guest | Typed lookup | Prebound | Paired change | VM-only | JSC | Prebound / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 12.287 ms | 11.808 ms | -4.5% | 26.300 ms | 1.821 ms | 6.48× |
| AsyncPeerPlugin | 4.107 ms | 3.921 ms | -3.9% | 9.164 ms | 0.736 ms | 5.33× |

Three hardware-counter pairs subtract a one-sample replay from
a 201-sample replay with the same 150 warmups. Prebinding cut
retired instructions on OptionsPlugin from 66.01 million to
63.23 million per expansion and on AsyncPeerPlugin from
23.40 million to 22.54 million. In separate timed replays the
selected continuation catalog took 11.021 ms on OptionsPlugin
and 3.875 ms on AsyncPeerPlugin.

The prebound catalog matched VM-only and JSC replies on all
nine workloads, with WasmKit as the sole executable in each
candidate trace. The ten alternate requests matched the VM,
including three trapping requests with matching guest
backtraces. Both independent plugins reproduced the VM's
diagnostic reply and the following successful expansion in the
same instance. The runner and candidate checksums matched before
and after the gate.

The existing continuation catalog remains selected. The two
independent plugins exceeded the under-2× JSC target with the
prebound artifact.

#### Donor-trained guarded inlining at typed call sites

This probe holds the version-12 catalog index, installed bodies,
call edges, and entry ABI fixed. It compares the prebound typed
callee address with the original compiled body address. A match
executes an inlined copy of that body with the original arguments,
callee operands, and frame header. A different compiled target
takes the existing indirect call. Empty slots and stack or depth
failures take the existing VM path. This uses linker-verified
address identity inside one library. Wasm function names and
module indices do not select the inline path.

Ten donor replays used Testing and MMIO in two Wasm forms and
three NodeInventory requests in each of two Swift versions.
Instrumentation counted the first target seen at each site and
recorded other targets separately. Sites needed at least 99 hits
and at least 75% observed agreement on a typed callee with up to
3,200 bytes of generated C and no calls or resumes. This selected 109 sites and 43 callees,
covering at least 374,724 of 8,218,472 recorded donor typed calls.
The frozen catalog grows by 23,272 bytes. The index bytes and
dynamic symbol names are identical to the control.

| Held-out replay | Typed calls per expansion | Inline matches per expansion | Share of typed calls |
| --- | ---: | ---: | ---: |
| Stringify | 1,729 | 6 | 0.35% |
| Foundation | 1,434 | 10 | 0.70% |
| CaseDetection | 80,694 | 34,612 | 42.89% |
| KeyNames | 14,812 | 184 | 1.24% |
| AddBlocker | 1,509 | 0 | 0.00% |
| OptionsPlugin | 77,730 | 559 | 0.72% |
| AsyncPeerPlugin | 26,289 | 224 | 0.85% |

The separate coverage pass divides total calls by 50 replayed
expansions, including warmup. Every reached guard matched in
these requests. CaseDetection reached one donor-selected
byte-scanning callee at 99.4% of its guarded calls. On x86-64
the caller's machine code grew from 602 to 963 bytes. The
matching branch executes the checked loads in the caller. The
other branch still makes an indirect call through the bound
address.

The five holdouts and two donor controls used three rotating
rounds on one core with 180 warmups and 61 timed expansions per
process. The two independent guests used four rounds with 200
warmups and 81 timed expansions. Paired change is the median of
the per-round latency changes. Native entry counts match the
control in each pair.

| Guest | Prebound | Inlined | Paired change | VM-only | JSC | Inlined / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Stringify | 1.423 ms | 1.416 ms | -1.3% | 2.283 ms | 0.252 ms | 5.61× |
| Foundation | 1.249 ms | 1.204 ms | -3.7% | 2.816 ms | 0.269 ms | 4.48× |
| CaseDetection | 13.409 ms | 13.669 ms | +1.9% | 36.443 ms | 2.399 ms | 5.70× |
| KeyNames | 2.009 ms | 2.051 ms | +2.1% | 4.755 ms | 0.393 ms | 5.21× |
| AddBlocker | 1.268 ms | 1.278 ms | +0.8% | 2.934 ms | 0.248 ms | 5.15× |

Donor controls.

| Guest | Prebound | Inlined | Paired change | VM-only | JSC | Inlined / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.297 ms | 2.243 ms | -2.3% | 5.652 ms | 0.580 ms | 3.87× |
| MMIO | 3.925 ms | 3.908 ms | +0.8% | 10.699 ms | 0.810 ms | 4.82× |

Independent plugins.

| Guest | Prebound | Inlined | Paired change | VM-only | JSC | Inlined / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 10.985 ms | 10.840 ms | -1.3% | 25.083 ms | 1.718 ms | 6.31× |
| AsyncPeerPlugin | 3.940 ms | 3.937 ms | -0.1% | 8.914 ms | 0.720 ms | 5.47× |

On the same independent replays the selected continuation-only
catalog took 10.740 ms on OptionsPlugin and 3.783 ms on
AsyncPeerPlugin.

Three CaseDetection counter pairs subtract a one-sample replay
from a 101-sample replay with the same 80 warmups. Median retired
instructions went from 76.44 to 75.90 million per expansion.
Median branch misses went from 515,000 to 523,000, and median
cycles went from 57.01 to 56.25 million. The separate latency
gate measured a 1.9% paired regression even though the guard
replaced about 34,600 indirect calls per expansion.

An instrumented fixture confirmed two inline hits with lazy
linking and three with eager linking. Rebinding to a different
function of the same signature sent all two or three calls
through the fallback and changed the result as expected. Both
link modes preserved memory growth, a store before a trap,
trap kinds, guest backtrace depth, and recovery. The replay gate
matched VM-only and JSC expansion replies. Each candidate trace
recorded WasmKit as the sole executable. Ten alternate requests
matched, including three traps with the same guest backtraces.
Both independent plugins matched the diagnostic and subsequent
successful expansion in the same instance.

Guarded leaf inlining did not justify replacing the selected
continuation catalog. The latency target of under 2× JSC was
unmet.

#### Guard-page loads and grouped software checks

The guard-page probe keeps the existing checked catalog entry and
resume symbols. The runner can select alternate symbols when the
matched function uses one unshared wasm32 memory, direct execution
uses the fault guard, and the instance actually reserved at least
4 GiB plus 64 KiB. The alternate code removes scalar load checks
only for literal offsets where the sum of offset and width fits
the trailing guard. Loads use packed volatile integer accesses
and compiler barriers to preserve their order with guest effects.
Stores, dynamic offsets, and larger offsets keep software checks.
The existing loader ignores the alternate symbols. Both catalogs
keep the same index bytes and all original exports.

The first relink adds 5,048 alternate wrappers for 79 donor
fragments and elides 12,310 checks in the generated source. The
larger relink uses the same donor material and ranks additional
bodies in archived samples from the five existing tuning plugins.
It adds 7,954 wrappers for 346 fragments and elides 17,444 checks.
OptionsPlugin and AsyncPeerPlugin did not participate in selection.
The two relinks add 4,585,240 and 6,115,776 bytes respectively to
the library.

Wasmtime similarly limits guard-based accesses by the reservation
and the trailing offset guard. WAMR establishes a thread-local
fault environment for native invocation. The Lean model in
`Documentation/Proofs/MixedTierCalls.lean` proves that the largest
wasm32 index plus the allowed offset and width stays in the
reservation, and that crossing the committed end touches a guard
byte. The model assumes the actual mapped ranges and does not
model signal handling or C code generation.

The nested fixture deliberately faults across the committed boundary
and at the largest wasm32 index. Eager and lazy guarded linking
both preserved the memory-out-of-bounds trap, a prior store, and
the next successful call. The fault-based backtrace kept `caller`
and omitted `faultingLoad`. Checked execution kept both frames.

The most sampled guarded symbol on Foundation was the alternate
entry for guest function 33717. Its x86-64 entry went from 75 to
40 unsigned conditional branches in static disassembly. The
corresponding exact-guest `wk_f33717` uses ordinary machine
calls within one C function. The load change does not remove
the surrounding portable call and resume work.

The reservation fixture counted 11 alternate entries with the
fault guard active. It counted zero with software bounds checks
and zero when a 3 GiB process address-space limit forced the
4 GiB reservation to fail. The fallback kept the expected results,
trap kinds, memory growth behavior, and stores.

The gate used the same library and runner within each
checked-versus-guarded pair. Both arms used mprotect-backed
memory. A third arm uses the normal checked entries with
software memory bounds. Each process used 180 warmups and 61
timed expansions. The two independent plugins, Foundation, and
Stringify ran in four rotating rounds. The other groups ran
in three. Paired change compares the guarded arm to the
checked arm with mprotect within each round.

**79 donor fragments**

| Guest | Checked (ms) | Guarded (ms) | Software (ms) | VM-only (ms) | JSC (ms) | Paired change | Guarded / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.553 | 1.532 | 1.507 | 3.401 | 0.394 | -2.7% | 3.89× |
| Stringify | 1.582 | 1.568 | 1.517 | 2.515 | 0.347 | -1.8% | 4.52× |
| CaseDetection | 14.083 | 14.722 | 15.203 | 38.175 | 2.670 | +0.1% | 5.51× |
| AddBlocker | 1.267 | 1.286 | 1.277 | 2.989 | 0.268 | +2.0% | 4.80× |
| KeyNames | 1.975 | 1.964 | 1.959 | 4.700 | 0.413 | +0.2% | 4.75× |

Donor controls.

| Guest | Checked (ms) | Guarded (ms) | Software (ms) | VM-only (ms) | JSC (ms) | Paired change | Guarded / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.614 | 2.908 | 2.935 | 6.729 | 0.576 | +1.1% | 5.05× |
| MMIO | 4.539 | 4.389 | 4.536 | 11.669 | 1.284 | -3.1% | 3.42× |

Independent plugins.

| Guest | Checked (ms) | Guarded (ms) | Software (ms) | VM-only (ms) | JSC (ms) | Paired change | Guarded / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 11.544 | 11.864 | 11.766 | 26.958 | 1.977 | +2.6% | 6.00× |
| AsyncPeerPlugin | 3.914 | 3.866 | 3.790 | 8.952 | 0.757 | -1.9% | 5.10× |

**346 donor fragments**

| Guest | Checked (ms) | Guarded (ms) | Software (ms) | VM-only (ms) | JSC (ms) | Paired change | Guarded / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.383 | 1.371 | 1.405 | 3.094 | 0.341 | -1.7% | 4.02× |
| Stringify | 1.516 | 1.513 | 1.535 | 2.470 | 0.286 | -0.2% | 5.29× |
| CaseDetection | 13.872 | 13.964 | 14.150 | 37.149 | 2.509 | +0.6% | 5.57× |
| AddBlocker | 1.295 | 1.274 | 1.335 | 3.149 | 0.261 | -1.5% | 4.87× |
| KeyNames | 1.945 | 1.981 | 2.006 | 4.762 | 0.399 | +1.0% | 4.97× |

Donor controls.

| Guest | Checked (ms) | Guarded (ms) | Software (ms) | VM-only (ms) | JSC (ms) | Paired change | Guarded / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.528 | 2.565 | 2.546 | 6.110 | 0.551 | +1.1% | 4.66× |
| MMIO | 4.186 | 4.293 | 4.164 | 11.449 | 1.018 | -0.6% | 4.22× |

Independent plugins.

| Guest | Checked (ms) | Guarded (ms) | Software (ms) | VM-only (ms) | JSC (ms) | Paired change | Guarded / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 11.533 | 11.318 | 11.562 | 26.503 | 1.956 | -0.8% | 5.79× |
| AsyncPeerPlugin | 3.873 | 3.828 | 3.949 | 9.017 | 0.768 | -1.2% | 4.98× |

The separately compiled whole-guest diagnostics took
0.304 ms on Foundation and 0.262 ms on Stringify in the wider
sweep. These artifacts used exact guest code and served as
diagnostics only.

In the first Foundation probe, 4.47% of sampled user cycles
landed in guarded symbols. The median paired counter samples
went from 5.19 to 5.18 million retired instructions and from
5.57 to 5.44 million cycles per expansion. Counts subtract a
one-sample run from a 301-sample run after 200 warmups. The wider
OptionsPlugin probe put 29.1% of sampled user cycles in guarded
symbols. It reduced retired instructions from 53.57 to 52.37
million and branches from 7.99 to 7.53 million. Cycles
changed from 43.65 to 43.51 million and branch misses rose from
about 450,000 to 457,000.

Both catalog variants reproduced the full VM-only and JSC replies
across all nine replays. The traces showed only WasmKit, and the
frozen catalogs and runner retained their checksums. The ten
alternate requests matched the VM's replies and trap kinds.
The first catalog matched all three alternate guest backtraces.
The wider catalog matched all three alternate guest backtraces.
Both independent diagnostics and the next valid expansion
matched the VM in the same instance.

The under-2× JSC target remained unmet. The production catalog
continues to use its existing checked continuations.

#### Batching software checks across read-only loads

The isolated scan runs four adjacent 32-bit loads per iteration.
Clang generated a 16-byte vector load for the checked body.
Guarded volatile loads kept the four accesses scalar. An
isolated relink replaced the four software checks with one check
of the highest endpoint while retaining the vector load. Three
alternating process pairs with 10 timed scans after a discarded
first scan gave medians of 9.11 ms for the checked body and
10.79 ms for the guarded body. A separate three-pair comparison
gave 9.06 ms for the checked body and 5.42 ms with one grouped
software check. Each scan ran 10,485,760 iterations.

The catalog probe batches straight-line scalar reads from the
same frame local, across only temporary assignments with
nontrapping operations. A store, call, control-flow boundary,
or unrecognized expression ends the group. It compares the
largest load endpoint to the memory size before the first load.
The Lean proof checks that this succeeds exactly when all
individual checks succeed. The batching rule separately ensures
that skipping preceding reads on a trap has no guest-visible
effect.

The relink compiled 205 donor fragments with and without the
rewrite, merging 1,519 checks. Selection used static check counts,
donor profiles, and archived samples from the five tuning plugins.
The two independent plugins did not participate in selection.
The index, dynamic symbol names, and installed entry counts
matched the paired control. No guest was compiled to native code
for this artifact.

The targeted fixture checked a trap on the second read of a
group, an out-of-bounds first read, recovery, and named guest
frames. A store between loads prevented their grouping and
remained visible if the second load trapped. The VM, eager
catalog, and lazy catalog matched the expected effects.

The gate used 180 warmups and 61 samples in each process. The
two independent plugins, Foundation, and Stringify used four
rotating rounds. The other groups used three. Paired change is
the median of the per-round latency ratios.

| Guest | Checked (ms) | Grouped (ms) | VM-only (ms) | JSC (ms) | Paired change | Grouped / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.288 | 1.293 | 2.903 | 0.312 | -0.6% | 4.14× |
| Stringify | 1.506 | 1.469 | 2.398 | 0.317 | +0.3% | 4.63× |
| CaseDetection | 15.151 | 14.323 | 37.565 | 2.999 | -0.3% | 4.78× |
| AddBlocker | 1.425 | 1.410 | 3.341 | 0.298 | -1.0% | 4.74× |
| KeyNames | 2.379 | 2.119 | 5.234 | 0.481 | -5.9% | 4.41× |

Donor controls.

| Guest | Checked (ms) | Grouped (ms) | VM-only (ms) | JSC (ms) | Paired change | Grouped / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.759 | 2.672 | 6.191 | 0.673 | -3.2% | 3.97× |
| MMIO | 4.299 | 4.495 | 11.022 | 0.975 | -1.7% | 4.61× |

Independent plugins.

| Guest | Checked (ms) | Grouped (ms) | VM-only (ms) | JSC (ms) | Paired change | Grouped / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 11.220 | 11.277 | 26.394 | 2.028 | +1.2% | 5.56× |
| AsyncPeerPlugin | 4.431 | 4.467 | 10.390 | 1.091 | +3.9% | 4.09× |

All full replies matched VM-only and JSC. WasmKit was the sole
executable in the candidate traces. The ten alternate requests
agreed, including the three traps with matching guest backtraces.
Both independent diagnostics and the next valid expansion matched
in the same instance. The frozen files passed their checksum checks.

The isolated gain did not transfer to either independent plugin.
The existing continuation catalog remains selected.

#### Inlining cached indirect dispatch

AMD IBS samples put 1,890 of 2,735 classified OptionsPlugin
branch misses on indirect jumps in the frozen continuation
catalog replay. The exact whole-module AOT diagnostic had 26
indirect-jump misses out of 285 sampled branch misses. The
processes include warmup and timed expansions, and the counts
are samples rather than hardware event totals. The portable
CaseDetection replay had 2,108 indirect-jump misses out of 3,060.
The generic cached table handler's final indirect jump accounted
for 65 and 76 samples respectively. On OptionsPlugin the two
largest individual miss sites were catalog returns.

This probe copies the empty-frame hit path of the cached table
handler into generated callers. The caller uses the stack-slot
indices already present in its manifest. It compares the full
selector and type key in the existing cache record, checks the
stack bound, writes the same three guest frame slots, then
jumps to the callee. Records that need a frame image, cache
misses, and other handlers still use the original dispatch.
Table writes use the original cache invalidation. The Lean
model verifies full-key equality and the equivalence of the
two saved frame layouts.

The diagnostic fast path is enabled only for the matching
Linux x86-64 runner build ID and handler address. An older or
different runner still uses the handler in the linked operand.
The two libraries use matching offline relinks of 473 archived
donor fragments. The change reaches 5,535 indirect call sites
and adds 998,096 library bytes. The index bytes, visible export
names, and installed entry counts agree. Selection used static
site counts and older profiles of the three donors and five
tuning plugins. OptionsPlugin and AsyncPeerPlugin did not inform
selection.

An instrumented fixture recorded 500 inlined hits in both eager
and lazy mode, and zero with the cache disabled or an incompatible
runner fingerprint. The VM and catalog agreed on invalidation after
table replacement, wrong types, null entries, out-of-bounds selectors,
a store before an unreachable trap, guest backtraces, and recovery.

The diagnostic counters subtract one measured expansion from 51
after 50 warmups. No reached rewritten site used a different
handler in these replays. The remaining exits use the original
cache handler.

| Guest | Inlined hits per expansion | Cache misses | Frame or stack fallback |
| --- | ---: | ---: | ---: |
| Foundation | 2,362 | 18 | 119 |
| Stringify | 1,728 | 743 | 101 |
| CaseDetection | 67,714 | 100 | 1,330 |
| AddBlocker | 2,491 | 3 | 14 |
| KeyNames | 9,682 | 8 | 233 |
| OptionsPlugin | 48,914 | 17 | 1,186 |
| AsyncPeerPlugin | 16,445 | 25 | 329 |
| Testing | 4,987 | 57 | 70 |
| MMIO | 21,963 | 41 | 88 |

The gate used 180 warmups and 61 samples per process. Foundation,
Stringify, OptionsPlugin, and AsyncPeerPlugin used four rotating
rounds. The remaining guests used three. Paired change compares
the inlined arm with the relink control within each round.

| Guest | Original (ms) | Relink (ms) | Inlined (ms) | VM-only (ms) | JSC (ms) | Paired change | Inlined / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.583 | 1.592 | 1.608 | 3.356 | 0.435 | +1.9% | 3.70× |
| Stringify | 1.563 | 1.558 | 1.595 | 2.543 | 0.288 | -0.1% | 5.53× |
| CaseDetection | 13.419 | 14.333 | 13.864 | 37.136 | 2.507 | -3.3% | 5.53× |
| AddBlocker | 1.248 | 1.278 | 1.254 | 3.032 | 0.269 | -1.6% | 4.66× |
| KeyNames | 2.065 | 2.080 | 1.982 | 4.801 | 0.433 | -3.0% | 4.58× |

Donor controls.

| Guest | Original (ms) | Relink (ms) | Inlined (ms) | VM-only (ms) | JSC (ms) | Paired change | Inlined / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 3.154 | 2.938 | 3.004 | 6.374 | 0.655 | +4.5% | 4.59× |
| MMIO | 4.150 | 4.424 | 4.406 | 11.482 | 1.148 | -3.7% | 3.84× |

Independent plugins.

| Guest | Original (ms) | Relink (ms) | Inlined (ms) | VM-only (ms) | JSC (ms) | Paired change | Inlined / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 11.851 | 11.509 | 11.587 | 26.916 | 1.943 | +3.2% | 5.96× |
| AsyncPeerPlugin | 3.898 | 3.834 | 3.811 | 8.951 | 0.775 | -1.0% | 4.92× |

A CaseDetection repeat used six alternating rounds on CPU 14 with
115 warmups and 51 samples. Original, relink, and inlined medians
were 13.183, 13.287, and 13.286 ms. The paired change against the
relink control was -1.0%.

The OptionsPlugin counter pairs subtract a one-sample process
from a 201-sample process after 150 warmups. Retired instructions
fell from 53.55 to 53.39 million per expansion. Indirect branch
misses fell from about 398,000 to 385,000. Median cycles rose
from 42.75 to 44.04 million.

Full replies matched VM-only and JSC across the nine workloads.
Each candidate trace launched only WasmKit. The ten alternate
requests agreed, including three traps with matching guest
backtraces. The independent diagnostics and their next valid
expansions matched in the same instances. The catalog and runner
checksums matched before and after the gate.

#### Return-target diversity at hot catalog bodies

A separate diagnostic counted the linked continuation addresses
at five existing return epilogues. The same artifact ran the
holdouts and the Testing, MMIO, and NodeInventory donors. This
census subtracts one expansion from 41 with the same 80 warmups.
A target counts as direct only when its native resume symbol maps
to a direct call dependency in the catalog index. The donor
coverage columns measure the fraction of all returns whose
direct resume symbol appeared in the donor runs.

| Guest | Callee symbol | Returns per expansion | Distinct return addresses | Direct share | Direct share seen in donors |
| --- | --- | ---: | ---: | ---: | ---: |
| OptionsPlugin | `wk_catalog_2_33128` | 53,517 | 304 | 97.3% | 23.6% |
| OptionsPlugin | `wk_catalog_2_33136` | 44,534 | 120 | 72.5% | 35.6% |
| AsyncPeerPlugin | `wk_catalog_2_33128` | 17,574 | 329 | 94.8% | 27.5% |
| AsyncPeerPlugin | `wk_catalog_2_33136` | 14,187 | 138 | 72.5% | 36.7% |
| CaseDetection | `wk_catalog_2_33136` | 61,599 | 119 | 99.6% | 35.6% |
| CaseDetection | `wk_raw_catalog_0_33195` | 73,820 | 308 | 98.6% | 0.0% |

OptionsPlugin and AsyncPeerPlugin returned from `wk_catalog_2_33128`
to more than 300 different addresses. The leading return target
in both also led in all three Swift 6.2 NodeInventory donor
replays. It accounted for only about 8% of that body's returns on
each independent plugin. A clone for every directly linked native
edge could cover much more execution than clones for the
donor-observed resume names. The census is a coverage bound
before any checks on the callee ABI or code size.

The production catalog remains selected. Inlining cached indirect
dispatch did not reach the under-2× JSC gate.

#### Machine returns with Wasm stack-slot arguments

This probe uses an ordinary machine call for a linked catalog
callee and leaves its arguments and results in their existing
Wasm stack slots. The caller performs the same stack capacity
check and installs the same guest frame header. The alternate
entry executes the callee's initial native segment. If it returns
without a further call, the native caller resumes at its known
continuation. If the segment reaches an outgoing call or trap,
the entry returns the dispatch head, guest stack pointer, and
operand pointer after performing the prefix's guest effects.
The caller tail-dispatches that packet with the original guest
frame chain. The alternate entry never starts another guest
call on the machine stack.

The linker reuses the version-12 operand prefix to publish the
alternate address from the actual linked callee's entry. The
catalog registry keys entries by that address, independent of
the caller's identity. Calls without a published entry or with
an incompatible frame use the original continuation path.
The alternate copies are built from archived donor functions.
The probe derives new call sites from existing source and
manifest operands. No executable code is generated for a
loaded plugin.

The relink contains 645 alternate entries and 8,411 rewritten
direct call sites in 535 caller bodies. Selection uses older
profiles and donor return addresses rather than either
independent timing run. A second relink keeps the same
selection and changes only the private machine-call
convention to Clang `preserve_most`. The control allocates the
same operand prefix and leaves the ordinary dispatch in
place. All three use the same index bytes and export names.
The ordinary machine-call relink adds 1,563,544 bytes and the
`preserve_most` relink adds 1,457,336 bytes to the control library.

Wasmtime's function references similarly allow several entry
conventions for one callable function. Here the alternate
address stays private to the bound catalog operand. The Lean
model checks that staging the post-prefix state in a return
packet preserves the next dispatch and guest effects. It
models packet semantics and leaves compiler calling-convention
checks to the implementation fixtures.

Eager and lazy fixtures observed successful machine returns on
both an original guest and a guest with a rebound direct callee.
A separate lazy fixture observed six side exits, including a
trap in the alternate entry and a trap deeper in the interpreter.
The interpreter and both native calling conventions agreed on
trap kinds, named guest frames, memory growth, and stores
before the trap. The next invocation succeeded after either
trap. The older loader installed zero entries and reproduced
the AsyncPeerPlugin VM reply.

Separate instrumented executions subtract a one-expansion
process from a 51-expansion process with 50 warmups. Counts
cover the specialized caller sites. The last column includes
the sites that still went through the original dispatch
because the linker had no compatible alternate entry.

| Guest | Successful machine returns per expansion | Side exits | Ordinary dispatch at a specialized site |
| --- | ---: | ---: | ---: |
| Foundation | 4,130 | 2,472 | 2,776 |
| Stringify | 1,586 | 1,369 | 2,319 |
| CaseDetection | 89,810 | 25,529 | 43,215 |
| AddBlocker | 2,037 | 4,083 | 6,862 |
| KeyNames | 11,651 | 3,315 | 4,834 |
| Testing | 3,621 | 1,041 | 4,383 |
| MMIO | 16,566 | 6,631 | 13,785 |
| OptionsPlugin | 71,144 | 16,286 | 27,212 |
| AsyncPeerPlugin | 20,653 | 6,348 | 9,585 |

Both sweeps used 180 warmups and 61 timed expansions per
process with rotating arm order. Foundation, Stringify, and the
two independent plugins used four rounds. The other guests
used three. Paired change compares the machine-return catalog
with the relink control inside each round.

**System V C convention**

The comparison arm uses the original frozen continuation catalog.

| Guest | Comparison arm (ms) | Relink control (ms) | Machine return (ms) | VM-only (ms) | JSC (ms) | Paired change | Machine return / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.468 | 1.389 | 1.590 | 3.314 | 0.378 | +16.7% | 4.21× |
| Stringify | 1.558 | 1.598 | 1.653 | 2.625 | 0.294 | +1.9% | 5.62× |
| CaseDetection | 15.690 | 15.951 | 17.120 | 41.677 | 2.827 | +7.3% | 6.06× |
| AddBlocker | 1.603 | 1.562 | 1.713 | 3.638 | 0.293 | +11.9% | 5.84× |
| KeyNames | 2.390 | 2.403 | 2.600 | 5.870 | 0.515 | +8.6% | 5.04× |

Donor controls.

| Guest | Comparison arm (ms) | Relink control (ms) | Machine return (ms) | VM-only (ms) | JSC (ms) | Paired change | Machine return / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.806 | 3.008 | 2.910 | 6.359 | 0.614 | -3.1% | 4.74× |
| MMIO | 4.945 | 5.034 | 5.052 | 12.496 | 1.353 | +10.3% | 3.73× |

Independent plugins.

| Guest | Comparison arm (ms) | Relink control (ms) | Machine return (ms) | VM-only (ms) | JSC (ms) | Paired change | Machine return / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 12.459 | 12.327 | 13.440 | 28.965 | 2.073 | +8.3% | 6.48× |
| AsyncPeerPlugin | 4.901 | 4.848 | 5.124 | 10.831 | 1.055 | +5.7% | 4.86× |


**Clang `preserve_most`**

The comparison arm reruns the System V stack-slot candidate.

| Guest | Comparison arm (ms) | Relink control (ms) | Machine return (ms) | VM-only (ms) | JSC (ms) | Paired change | Machine return / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.558 | 1.400 | 1.548 | 3.359 | 0.380 | +10.5% | 4.08× |
| Stringify | 1.670 | 1.620 | 1.655 | 2.742 | 0.322 | +1.0% | 5.14× |
| CaseDetection | 16.961 | 15.100 | 15.483 | 41.158 | 2.606 | -0.5% | 5.94× |
| AddBlocker | 1.645 | 1.527 | 1.614 | 3.586 | 0.310 | +5.5% | 5.20× |
| KeyNames | 2.509 | 2.260 | 2.256 | 5.569 | 0.458 | +7.1% | 4.93× |

Donor controls.

| Guest | Comparison arm (ms) | Relink control (ms) | Machine return (ms) | VM-only (ms) | JSC (ms) | Paired change | Machine return / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.992 | 2.780 | 2.874 | 6.455 | 0.705 | +3.4% | 4.08× |
| MMIO | 4.805 | 4.636 | 4.870 | 11.710 | 0.984 | +10.0% | 4.95× |

Independent plugins.

| Guest | Comparison arm (ms) | Relink control (ms) | Machine return (ms) | VM-only (ms) | JSC (ms) | Paired change | Machine return / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 12.520 | 11.935 | 13.040 | 28.288 | 1.988 | +5.1% | 6.56× |
| AsyncPeerPlugin | 4.841 | 4.567 | 4.740 | 10.684 | 0.920 | +2.6% | 5.15× |


Separate OptionsPlugin counter pairs subtract a one-sample run
from a 201-sample run with the same 150 warmups. The System V
variant executed about 87,300 more machine returns per expansion
and dispatched about 4.15 million additional stores. Those
dispatch counts include speculative work. The separate
`preserve_most` counter sweep lowered the candidate's retired
instruction count slightly and still retired over 7 million
more instructions than its own control.

| OptionsPlugin arm | Retired instructions | Store dispatches | Near machine returns |
| --- | ---: | ---: | ---: |
| Relink control | 53.58 M | 11.74 M | 30,460 |
| System V stack-slot calls | 61.55 M | 15.88 M | 117,753 |
| Exact whole-module diagnostics | 27.46 M | 4.40 M | 498,893 |

The whole-module control has far more machine returns and
fewer stores. The stack-slot path keeps the same guest frame
stores and adds the work to preserve the caller's machine state.

A separate IBS sample classified a store as using the machine
stack when the instruction was a push, a call, or used `rsp`
in its addressing mode. Among samples with decoded user-mode
instructions, this share was 46.6% for the relink control,
57.5% for System V, and 58.1% for `preserve_most`. The sample
classification does not identify every store through an alias
of the stack pointer.

Both probes reproduced all nine VM-only and JSC replies and
kept the installed entry counts. Candidate traces showed only
WasmKit. Ten alternate requests agreed with VM-only, including
the guest backtraces of all three traps. Both independent
diagnostics matched, along with the subsequent successful
expansion in the same instances. The catalogs and runner
retained their checksums across the sweeps.

Neither machine-return relink cleared the under-2× JSC gate.
The existing continuation catalog remains selected.

#### Bulk byte comparison and reference count updates

An offline probe replaced eight existing donor entries in the selected
continuation catalog. It kept the same index, entry ABI, guest binding,
and call edges. The relink control used the same object split and link
order with the original entry bodies. The byte-only and reference-count-only
arms isolate the two changes. The combined arm includes both.

- Three byte comparison entries scan eight bytes at a time and return
  the difference of the first unequal byte pair. Two byte equality
  entries use a bulk equality check. The fast paths first check both
  full ranges against committed guest memory using widened arithmetic.
  If a range fails the check, the original loop preserves the order
  of early mismatches and traps. The catalog binds a single unshared
  memory. A second sweep tried inline loads for equality up to 16 bytes.
- One retain and two release entries update the count on paths that
  cannot trap or call onward. The release paths elide the temporary
  global store when the final store overwrites the same slot. They
  preserve the temporary value when the guest binds the two accesses
  to different globals. Other branches enter the original code.

The x86-64 candidate and inline equality follow-up each agreed with the
original entries on 205,079 differential C fixtures. These checked exact
comparison results, memory and global effects, boundary addresses,
traps, and exits to the original continuation. The release fixture also
checked all 27 assignments of the three global accesses to three slots.
The Lean model checks the equal-block step and the shadowed-store
identity in [MixedTierCalls.lean](../../Documentation/Proofs/MixedTierCalls.lean).

The instrumented catalog showed that bulk scans rarely had much work
to skip. OptionsPlugin executed about 16,942 equality checks per
expansion, with 15,091 on lengths below eight bytes. CaseDetection
executed 34,112 checks below eight bytes and 261 on lengths from eight
through 31. Both recorded zero equality checks of 32 bytes or more.
OptionsPlugin also took about 44,534 retain and 43,803 release fast
paths, including null and immortal cases, with 9,714 release slow exits.

A separate OptionsPlugin counter sweep subtracts a one-sample run from
a 201-sample run with the same 150 warmups. Median retired instructions
fell from 53.56 million to 52.73 million per expansion, while retired
branch misses rose from 434,911 to 479,830. Median user-mode cycles rose
from 42.49 million to 46.02 million.

**Bulk bytes and reference counts**

Each process used 180 warmup expansions and 61 timed expansions on the
same request. Arms rotated across three or four paired rounds with
software bounds checks. AddBlocker uses a five-round repeat after the
initial sweep showed large timing swings across multiple arms. Times are
in milliseconds. The paired columns report the median of within-round
ratios for the combined arm against the relink control and JSC.

Five holdouts.

| Guest | Selected | Relink | Bytes | Reference counts | Combined | VM-only | JSC | Paired change | Candidate / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.320 | 1.314 | 1.356 | 1.296 | 1.280 | 2.900 | 0.360 | -3.3% | 3.69× |
| Stringify | 1.433 | 1.451 | 1.437 | 1.435 | 1.457 | 2.313 | 0.277 | +1.0% | 5.28× |
| CaseDetection | 13.099 | 14.160 | 13.648 | 14.216 | 13.721 | 35.733 | 2.475 | -4.1% | 5.59× |
| AddBlocker | 1.281 | 1.293 | 1.309 | 1.278 | 1.309 | 3.101 | 0.271 | -3.5% | 4.85× |
| KeyNames | 2.295 | 2.209 | 2.276 | 2.249 | 2.311 | 5.357 | 0.464 | +1.2% | 5.00× |

Independent plugins.

| Guest | Selected | Relink | Bytes | Reference counts | Combined | VM-only | JSC | Paired change | Candidate / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 10.843 | 10.839 | 10.917 | 11.067 | 11.087 | 24.785 | 1.841 | +1.8% | 6.05× |
| AsyncPeerPlugin | 4.568 | 4.341 | 4.525 | 4.541 | 4.600 | 9.898 | 0.944 | +4.5% | 5.01× |

Donor controls.

| Guest | Selected | Relink | Bytes | Reference counts | Combined | VM-only | JSC | Paired change | Candidate / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.528 | 2.487 | 2.387 | 2.393 | 2.525 | 5.712 | 0.593 | +3.5% | 4.24× |
| MMIO | 4.194 | 4.206 | 4.154 | 4.133 | 4.180 | 10.737 | 0.993 | -3.2% | 4.21× |

**Short inline equality**

The follow-up kept the combined arm as its matched reference and used
the same warmup and sample counts. The paired columns compare inline
equality with the combined arm and JSC. Times are in milliseconds.

Five holdouts.

| Guest | Relink | Combined | Inline equality | VM-only | JSC | Paired change | Candidate / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.424 | 1.429 | 1.518 | 3.200 | 0.382 | +4.8% | 3.85× |
| Stringify | 1.628 | 1.704 | 1.662 | 2.593 | 0.329 | -2.3% | 5.02× |
| CaseDetection | 14.832 | 15.256 | 15.430 | 38.089 | 2.731 | +0.2% | 5.78× |
| AddBlocker | 1.320 | 1.263 | 1.281 | 3.124 | 0.273 | +1.4% | 4.70× |
| KeyNames | 1.997 | 2.174 | 2.080 | 4.757 | 0.442 | +1.6% | 4.70× |

Independent plugins.

| Guest | Relink | Combined | Inline equality | VM-only | JSC | Paired change | Candidate / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 11.804 | 12.112 | 12.442 | 27.234 | 1.981 | +2.7% | 6.18× |
| AsyncPeerPlugin | 3.989 | 3.978 | 4.021 | 9.359 | 0.785 | +1.3% | 5.01× |

Donor controls.

| Guest | Relink | Combined | Inline equality | VM-only | JSC | Paired change | Candidate / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.705 | 2.728 | 2.758 | 6.324 | 0.617 | +2.5% | 4.67× |
| MMIO | 4.582 | 4.469 | 4.532 | 12.037 | 1.068 | +1.1% | 4.49× |

**Correctness checks**

Both candidates reproduced the full replies on all nine regular
requests, including the replies from VM-only and JSC. On ten alternate
holdout requests, seven successful replies matched VM-only and three
traps matched in kind and guest backtrace. The two independent
plugins matched VM-only on a diagnostic request and the subsequent
valid expansion in the same instance. The startup traces showed only
the WasmKit executable. Each sweep checked the frozen index, native
library, and runner hashes before and after replay, and measured
identical installed entry counts for all candidate and control arms.

The combined arm improved Foundation by 3.3% and CaseDetection by 4.1%
against the matched relink control. Both candidates slowed both
independent plugins against their own paired references. No candidate
cleared the under-2× JSC gate on any workload. The existing continuation
catalog remains selected.

#### Donor-trained accumulator branches in the VM fallback

This probe precompiles seven integer accumulator producers and their
following conditional branches in the engine. The linker keeps the
same frozen function catalog. During VM translation, the resolved
opcodes and operand widths select a template. The first handler is
replaced and the original branch slot remains in place. The generated
handler uses the original producer and branch semantics, carries the
integer in the accumulator, and dispatches once at the branch exit.
A failing load leaves at the original trap continuation before it can
take the branch. The probe requires ordinary direct-threaded execution
with native regions enabled.

Twenty-second mixed-tier replays of Testing and MMIO supplied the
selection. The sampler decodes the next lowered opcode from the
interrupted handler when its frame and instruction pointer are still
recognizable. The seven producer–branch pairs with at least five
samples across the donors qualified. The independent inputs were
sampled after the selection closed.

| Guest | Samples with decoded VM instruction | Samples starting a selected pair |
| --- | ---: | ---: |
| Testing donor control | 2,148 | 143 |
| MMIO donor control | 1,532 | 66 |
| OptionsPlugin | 2,186 | 35 |
| AsyncPeerPlugin | 2,439 | 60 |

The counts cover samples at recognizable VM locations. Fewer than 3% of the decoded samples
on either independent guest start one of the selected pairs.

A focused loop alternating between zero and nonzero loaded values took
7.900 ns per iteration with the existing regions and 7.641 ns with the
new pair, a 3.5% median paired reduction across eight alternating
rounds. Each process used nine warmups and 31 measurements of 200,000
iterations. A breakpoint confirmed that the loop reached
`wasmkit_tc_nativeRegionI32LoadToAccAndSlotBrIfNotAcc`. The x86-64
disassembly shows one indirect dispatch for the fused handler and one
for each of the original handlers. The focused bounds fixture
preserved both branch results, the state update before a trapping
load, the named `test` and `outer` frames, and recovery on the next
valid call. The checked [Lean model](../../Documentation/Proofs/MixedTierCalls.lean)
covers the branch and trap cursor calculations.

Separate warmed cycle samples found the new handlers at 22 of 4,764
sampled locations on Stringify and 81 of 22,035 on OptionsPlugin.
Stringify retired 6.17 million instructions per expansion with the
existing regions and 6.13 million with the added regions in a
counter sweep. Median indirect branch misses remained near 81,000.

The nine-workload gate used the same engine binary and frozen catalog
in every mixed arm. The selected configuration disables VM regions.
The existing region arm enables the earlier templates, and the
candidate enables the seven new templates in addition. Each process
used 180 warmups and 61 timed expansions. Foundation, Stringify, and
the independent plugins used four rotating rounds. The remaining
workloads used three. Times are in milliseconds. The paired columns
compare the candidate with existing regions and JSC within each round.

Five holdouts.

| Guest | Selected | Existing regions | Accumulator regions | VM-only | JSC | Paired change | Candidate / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.520 | 1.523 | 1.648 | 3.366 | 0.395 | +4.4% | 4.15× |
| Stringify | 1.516 | 1.501 | 1.509 | 2.436 | 0.311 | +0.6% | 4.96× |
| CaseDetection | 13.732 | 14.886 | 14.414 | 38.062 | 2.520 | -3.2% | 5.72× |
| AddBlocker | 1.261 | 1.242 | 1.244 | 3.005 | 0.256 | -0.6% | 4.82× |
| KeyNames | 1.995 | 2.010 | 2.008 | 4.725 | 0.409 | -0.2% | 4.91× |

Independent plugins.

| Guest | Selected | Existing regions | Accumulator regions | VM-only | JSC | Paired change | Candidate / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 11.242 | 11.657 | 12.019 | 26.034 | 1.856 | +1.9% | 6.29× |
| AsyncPeerPlugin | 3.856 | 3.821 | 3.832 | 8.955 | 0.777 | -0.7% | 5.00× |

Donor controls.

| Guest | Selected | Existing regions | Accumulator regions | VM-only | JSC | Paired change | Candidate / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.778 | 2.986 | 3.119 | 6.449 | 0.686 | +4.4% | 4.30× |
| MMIO | 4.055 | 4.223 | 4.071 | 11.473 | 1.007 | -3.6% | 4.12× |

The installed catalog counts stayed fixed across the mixed arms.
Full replies agreed with VM-only and JSC on all nine regular requests.
Ten alternate holdout requests agreed with VM-only, including the kinds
and guest frames of the three traps. Both independent diagnostics and
the next valid expansion matched in the same instances. The traced
candidate runs invoked only WasmKit. The engine and frozen library
and index hashes agreed before and after the sweeps.

The focused speedup had limited reach in macro replay. CaseDetection
improved by 3.2% against the existing regions and remained slower
than the selected configuration. The independent guests stayed at
6.29× and 5.00× JSC. The existing continuation catalog remains
selected and the seven templates remain experimental.

#### Keeping guest locals in compiled continuation bodies

A Clang 21 relink of the selected donor catalog promotes addressable
guest locals to compiler-managed values. The original C reloads and
stores these locals through the guest frame even inside the same
native region. The probe reads the current slot at entry, keeps
subsequent accesses in the cached value, and writes dirty slots back
before every tail dispatch. A fixed result home that overlaps a
cached local uses the same value. Calls with unsupported frame
accesses retain their original path.

The selection used archived donor profiles from Testing, MMIO, and
NodeInventory. The two catalogs use the same 512 candidate fragments,
with promotion applied to 3,003 slots in 505 generated functions
across 500 fragments. They use the same linker inputs, catalog index,
dynamic symbols, and engine. The relink control resolves the same
local references directly to the frame. No guest supplied code to
the build.

A C fixture reached loops, bounds exits, a synchronous test callee that
reentered at a public resume, and a result that aliases a local.
It compared all frame slots, memory, exit kinds, and resumed results
across 65,408 cases. The checked [Lean model](../../Documentation/Proofs/MixedTierCalls.lean)
covers delayed local writeback.

Each replay used 180 warmups and 61 timed expansions. Foundation,
Stringify, and the independent plugins used four rotating rounds. The
remaining workloads used three. Times are in milliseconds. The
paired columns compare the candidate with its relink control and JSC
in each round.

Five holdouts.

| Guest | Selected | Relink | Full writeback | VM-only | JSC | Paired change | Candidate / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.335 | 1.307 | 1.366 | 3.013 | 0.359 | +3.6% | 3.83× |
| Stringify | 1.490 | 1.475 | 1.501 | 2.416 | 0.272 | +1.6% | 5.52× |
| CaseDetection | 14.400 | 14.566 | 14.548 | 36.096 | 2.453 | -0.1% | 5.78× |
| AddBlocker | 1.424 | 1.482 | 1.512 | 3.464 | 0.295 | -3.2% | 5.12× |
| KeyNames | 2.405 | 2.328 | 2.410 | 5.213 | 0.609 | +1.0% | 3.75× |

Independent plugins.

| Guest | Selected | Relink | Full writeback | VM-only | JSC | Paired change | Candidate / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 11.469 | 11.582 | 11.377 | 25.852 | 1.938 | -1.5% | 5.81× |
| AsyncPeerPlugin | 4.607 | 4.634 | 4.483 | 10.030 | 0.894 | -3.2% | 4.99× |

Donor controls.

| Guest | Selected | Relink | Full writeback | VM-only | JSC | Paired change | Candidate / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.526 | 2.516 | 2.687 | 5.905 | 0.583 | +7.5% | 4.63× |
| MMIO | 4.090 | 4.272 | 4.423 | 11.102 | 1.112 | +3.5% | 3.90× |

Full replies matched VM-only and JSC, and each traced candidate
process invoked only WasmKit. Ten alternate requests matched VM-only,
including trap kinds and guest frames on all three traps. Both
independent guests matched the diagnostic and the next valid
expansion in the same instance. The engine and catalog checksums
and installed entry counts agreed across replays.

The full-writeback variant improved the two independent guests by
1.5% and 3.2% against the relink control. OptionsPlugin retired
53.88 million instructions per expansion, up from 53.56 million in
the relink, while median indirect branch misses fell from 404,693
to 392,628. The candidate remained at 5.81× and 4.99× JSC on the
independent guests.

##### Omitting dead writebacks

The follow-up uses the same 500 rewritten fragments and 3,003 frame
slots. Its control is byte-identical to the full-writeback relink.
A backwards liveness analysis adds an edge from a compiled call to
its verified resume inside the same generated function. A slot is
live if any path reads it before the next write. Unresolved resumes,
trap exits, and explicit frame accesses keep the full writeback.
Normal returns can discard dead private locals. The pass removed
8,998 potential writeback operations across 489 generated functions.

A differential fixture exercised both a resume that consumes a
previously written local and one that overwrites it before reading it.
Across 130,816 cases the original and candidate produced the same
results, guest-memory effects, trap exits, and resumed values. In
56,356 cases the fixture observed a dead slot whose writeback was
omitted. The checked Lean model covers observation after a slot is
overwritten or reaches the end of its lifetime.

The second sweep added the full-writeback candidate to each rotating
round. The paired columns compare the live-writeback candidate with
the relink control and JSC. Times are in milliseconds.

The candidate preserved all nine complete replies, the trap kinds and
guest frames in the three trapping requests, and same-instance
recovery on the two independent plugins. The installed entry counts,
index, and engine were fixed. The traced replays launched only WasmKit.
Separate cycle profiles attributed 726 of 8,604 catalog samples on
OptionsPlugin and 247 of 3,022 on AsyncPeerPlugin to functions that
this probe changed. That is about 8% of sampled catalog execution on
each independent guest.

In a separate OptionsPlugin counter sweep, median load dispatches
fell from 25.00 million to 24.40 million per expansion and store
dispatches fell from 11.79 million to 11.60 million. These dispatch
counters can include speculative work. Median retired instructions
stayed near 53.55 million. The measured coverage leaves most catalog execution outside the probe.

Five holdouts.

| Guest | Selected | Relink | Full writeback | Live writeback | VM-only | JSC | Paired change | Candidate / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.506 | 1.501 | 1.607 | 1.593 | 3.400 | 0.384 | +4.7% | 4.14× |
| Stringify | 1.593 | 1.589 | 1.655 | 1.608 | 2.587 | 0.317 | +1.9% | 5.09× |
| CaseDetection | 13.863 | 15.633 | 15.393 | 15.081 | 39.140 | 2.584 | +1.5% | 5.84× |
| AddBlocker | 1.210 | 1.247 | 1.263 | 1.250 | 2.929 | 0.250 | +0.2% | 5.01× |
| KeyNames | 1.963 | 1.943 | 1.953 | 1.946 | 4.614 | 0.398 | +1.5% | 4.92× |

Independent plugins.

| Guest | Selected | Relink | Full writeback | Live writeback | VM-only | JSC | Paired change | Candidate / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 11.777 | 11.758 | 12.022 | 11.847 | 26.701 | 1.989 | -1.0% | 5.99× |
| AsyncPeerPlugin | 3.693 | 3.759 | 3.708 | 3.752 | 8.807 | 0.716 | +0.4% | 5.16× |

Donor controls.

| Guest | Selected | Relink | Full writeback | Live writeback | VM-only | JSC | Paired change | Candidate / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.763 | 2.883 | 3.007 | 2.946 | 6.498 | 0.682 | +7.4% | 4.32× |
| MMIO | 4.274 | 4.499 | 4.966 | 4.761 | 11.722 | 1.104 | +4.3% | 4.31× |

Omitting dead writebacks left OptionsPlugin and AsyncPeerPlugin at
5.99× and 5.16× JSC. The two writeback probes remain experimental.
The selected continuation catalog is the release-gate baseline.

##### Applying the pass across the donor archive

The earlier donor-ranked build reached about 8% of the sampled
catalog code on the independent plugins. This sweep drops the
profile ranking and audits the frozen donor archive. Of 15,352
entries, 11,773 had a unique active entry and C source matching the
frame-slot criteria. The measured library uses all 11,360 eligible
fragments at or below 200,000 bytes. It leaves 413 larger fragments
at their original implementations. In the earlier profiles those
larger fragments accounted for 672 of 13,722 samples on
OptionsPlugin and 219 of 5,435 on AsyncPeerPlugin.

The compiler transformed 10,460 fragments, promoting 42,381 local
slots across 10,655 generated functions and eliding 123,514 potential writebacks. The catalog grew
from 128.4 MB to 177.7 MB. The wide relink without promotion was
172.6 MB. The index, dynamic exports, installed entry counts, and
engine remained fixed.

The wide build found an insertion-point bug in the LLVM prototype:
the stored insertion point could refer to an address marker erased
during promotion of an earlier slot. A stable temporary anchor now
holds that position until the pass finishes. The measured catalog was
rebuilt with the correction. A differential fixture for the affected
donor body matched results and both return handlers across 16,384
cases. A separate fixture varied bound parameter-slot offsets across
784,896 executions, including traps, observable memory changes,
and resumed calls. The two libraries also passed 205,079 differential
cases using eight existing donor entries with aliased global bindings
and guest memory boundary cases.

All nine macro replies matched VM-only and JSC. The two diagnostic
replays matched VM-only again on the next valid request in the same
instance. All three trapping requests matched the trap kind and
guest frames. The traced candidate processes invoked only WasmKit
and the frozen artifacts retained their checksums.

The replay rotates the selected catalog, an archive-wide relink
control, the earlier donor-ranked candidate, the archive-wide
candidate, VM-only, and JSC. Each process uses 180 warmups and 61
timed requests. Foundation, Stringify, and the independent guests
use four rounds. The other guests use three. Times are in
milliseconds. The paired columns compare the archive-wide candidate
against the archive-wide relink and JSC within each round.

Five holdouts.

| Guest | Selected | Relink | Donor-ranked | Wide candidate | VM-only | JSC | Paired change | Candidate / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.682 | 1.727 | 1.706 | 1.859 | 3.587 | 0.478 | +6.3% | 3.79× |
| Stringify | 1.967 | 1.896 | 1.874 | 2.018 | 2.972 | 0.473 | +7.6% | 4.35× |
| CaseDetection | 16.297 | 16.610 | 16.706 | 18.423 | 43.805 | 2.971 | +8.3% | 6.20× |
| AddBlocker | 1.521 | 1.544 | 1.602 | 1.585 | 3.614 | 0.328 | +5.0% | 4.84× |
| KeyNames | 2.473 | 2.475 | 2.439 | 2.563 | 5.717 | 0.546 | +3.8% | 4.70× |

Independent plugins.

| Guest | Selected | Relink | Donor-ranked | Wide candidate | VM-only | JSC | Paired change | Candidate / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 13.440 | 13.039 | 13.218 | 13.950 | 30.407 | 2.426 | +7.0% | 5.85× |
| AsyncPeerPlugin | 4.951 | 4.698 | 4.763 | 4.945 | 10.777 | 0.923 | +5.3% | 5.36× |

Donor controls.

| Guest | Selected | Relink | Donor-ranked | Wide candidate | VM-only | JSC | Paired change | Candidate / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 3.182 | 3.078 | 3.316 | 3.333 | 7.047 | 0.793 | +8.3% | 4.65× |
| MMIO | 5.155 | 5.598 | 5.456 | 5.712 | 13.388 | 1.302 | +0.1% | 4.41× |

The two independent replays were repeated with the oversized-fragment
build stopped and no other benchmark group running. Both regressions
persisted in the four-round repeat.

| Guest | Relink (ms) | Wide candidate (ms) | Paired change | Candidate / JSC |
| --- | ---: | ---: | ---: | ---: |
| OptionsPlugin | 9.949 | 10.323 | +3.8% | 6.21× |
| AsyncPeerPlugin | 3.456 | 3.524 | +2.1% | 5.21× |

A separate cycle profile attributed 4,290 of 8,262 catalog samples
on OptionsPlugin and 1,600 of 2,989 on AsyncPeerPlugin to rewritten
symbols. Compared with the earlier roughly 8% coverage, the tested
build reached more than half of the catalog execution sampled on
each independent plugin.

The OptionsPlugin counter replays used the same request. The
whole-module artifact was compiled separately from that exact
guest in an earlier experiment and is a diagnostic only. All three
arms produced the same complete reply. The table reports median
user-mode events per expansion. Load and store dispatches include
speculative work.

| OptionsPlugin arm | Cycles | Retired instructions | Load dispatches | Store dispatches |
| --- | ---: | ---: | ---: | ---: |
| Relink control | 43.99 M | 53.56 M | 24.84 M | 11.84 M |
| Wide candidate | 45.91 M | 54.31 M | 25.10 M | 11.66 M |
| Exact whole-module diagnostic | 8.67 M | 27.46 M | 6.86 M | 4.41 M |

The wide candidate reduced store dispatches by 1.6%. In a separate
paired counter replay, indirect branch misses rose from 408,618
to 436,077 per expansion. The tested catalog slowed all nine
macro workloads against the matched control. The larger fragments
remain on their original implementations, and the selected
accelerator remains unchanged.

#### Merging the catalog size filter ranges

Loading the index for the combined catalog previously tried to insert
4,901,983 body sizes into a set with 158,331 distinct values. The
loader now sorts the ranges and visits only the uncovered part of
each range. The resulting filter, candidate order, and file format
are identical. Two index tests passed, including an unordered union
with gaps and a truncated index.

Six alternating process pairs on CPU 4 measured the same frozen
combined catalog and the same engine core with region activation
enabled. The merged ranges reduced median cold process time from
726.1 to 651.1 ms on Foundation and from 752.7 to 675.5 ms on
CaseDetection. These times include startup, binding, and a single
expansion. The new loader reproduced all five held-out replies
with WasmKit as the only executable in each trace.

#### Reserving guest stack space for typed calls

The version-12 prebound call path checks the remaining Wasm stack
space at every typed direct call. This experiment moves the check to
the VM-facing entry. The loader publishes a typed target only if its
resolved stack-pointer advance and callee frame together require at
most 4 KiB. The entry starts an eight-edge typed chain only when the
remaining budget strictly exceeds 32 KiB. Calls beyond eight edges,
calls on a tight stack, and unbound targets take the existing
continuation path with its normal checks. The version-13 loader
validates the catalog's declared bound before linking. The previous
loader ran the fixture in the VM with zero native entries.

The matched control uses the same cap and keeps the original per-edge
check. The reservation variant removes that check. A separate variant
also defers three guest-frame header stores until a typed callee
escapes or traps. In the fixture disassembly, reservation removes a
load, subtraction, comparison, and conditional branch at the typed
call. The deferral variant moves the frame-header stores behind the
success test. A build that explicitly skips the reservation at 771
leaf wrappers produced a byte-identical shared library. Clang already
removes those unused checks. The Lean model checks that each bounded
edge satisfies the original strict comparison and preserves the
reservation for the remaining edges.

The 14,013 call sites, donor bodies, and prebound edges are fixed
across the three variants, with the cap verified by the linker.
The archived version-12 prebound catalog and the selected
continuation catalog are comparison baselines. Each process uses
180 warmups and 61 timed expansions. Foundation, Stringify, and the
two independent guests use four rotating rounds. The other guests
use three. Times are in milliseconds.

Eager and lazy fixtures passed with a relocated callee. With a normal
stack they reached three and two typed edges, respectively. A 4 KiB
stack forced the reservation path to fall back, and a separate 8-byte
edge cap excluded the test edges at link time. Both cases preserved
results, memory effects, and recovery. The stack-exhaustion fixture
matched the VM's trap and the full sequence of 62 or 1,022 guest
frames, depending on the configured stack size.

All nine macro replies matched the VM and JSC. The ten alternate
requests matched the VM, including trap kinds and frame sequences on
three trapping requests. Both independent plugins matched the VM on
a diagnostic request and the following successful expansion in the
same instance. Each traced candidate replay invoked only WasmKit.
Checksums matched before and after replay. The three matched arms
installed the same number of native entries on each guest. On
AsyncPeerPlugin the version-13 cap changed the lazy installation
count from 1,291 in the version-12 baseline to 1,290.

The paired columns report the median per-round changes.

Five holdouts.

| Guest | Selected | Prebound v12 | Checked | Reserved | Deferred headers | VM | JSC | Reserved vs checked | Deferred vs checked | Deferred / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.426 | 1.590 | 1.589 | 1.543 | 1.561 | 3.243 | 0.363 | +0.8% | -2.1% | 4.09× |
| Stringify | 1.730 | 1.846 | 1.731 | 1.825 | 1.814 | 2.712 | 0.323 | -0.9% | +2.9% | 6.07× |
| CaseDetection | 15.859 | 16.361 | 17.306 | 16.965 | 16.677 | 40.893 | 3.335 | -0.4% | -1.9% | 5.19× |
| AddBlocker | 1.557 | 1.589 | 1.710 | 1.631 | 1.607 | 3.476 | 0.301 | -4.8% | -2.0% | 5.35× |
| KeyNames | 2.457 | 2.449 | 2.594 | 2.598 | 2.472 | 5.565 | 0.534 | -0.6% | -5.4% | 4.71× |

Independent plugins.

| Guest | Selected | Prebound v12 | Checked | Reserved | Deferred headers | VM | JSC | Reserved vs checked | Deferred vs checked | Deferred / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 13.043 | 13.401 | 13.414 | 12.651 | 13.064 | 29.044 | 2.184 | -4.9% | -2.7% | 6.07× |
| AsyncPeerPlugin | 3.790 | 4.335 | 4.446 | 4.463 | 4.427 | 9.457 | 0.751 | +0.6% | +2.4% | 5.53× |

Donor controls.

| Guest | Selected | Prebound v12 | Checked | Reserved | Deferred headers | VM | JSC | Reserved vs checked | Deferred vs checked | Deferred / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.777 | 3.006 | 2.809 | 2.618 | 2.671 | 6.005 | 0.652 | -5.2% | -5.3% | 4.26× |
| MMIO | 5.129 | 5.342 | 5.422 | 5.203 | 5.448 | 12.920 | 2.482 | -4.0% | +0.5% | 2.20× |

A separate instrumented build counted actual entries and edges
after excluding the 771 leaf wrappers. The measurement subtracts
one replay from 51 replays after the same 50 warmups. Counts below
are rounded per expansion. None of the macro replays exhausted the
entry reservation. Every counted edge reached the per-edge check in
the checked control.

| Guest | Reservation entries | Per-edge checks removed | Typed calls |
| --- | ---: | ---: | ---: |
| Foundation | 6,297 | 3,053 | 1,396 |
| Stringify | 9,689 | 4,625 | 1,668 |
| CaseDetection | 191,046 | 112,007 | 80,473 |
| AddBlocker | 9,395 | 5,920 | 1,503 |
| KeyNames | 38,948 | 20,922 | 14,521 |
| OptionsPlugin | 209,987 | 107,185 | 77,385 |
| AsyncPeerPlugin | 67,346 | 37,479 | 25,943 |
| Testing (donor) | 13,024 | 5,006 | 556 |
| MMIO (donor) | 47,247 | 15,034 | 2,162 |

Every measured guest reached more reservation entries than typed
edge checks. The native bodies can still be entered from the VM
when no outgoing typed edge is taken. On OptionsPlugin, reservation
raised median retired instructions from 63.23 M to 64.03 M per
expansion. Deferring headers kept instructions above the control
at 63.80 M, with store dispatches dropping from 16.25 M to
15.96 M. The exact-guest whole-module diagnostic retired 27.46 M
instructions. Its build is excluded from the frozen release gate.

The independent plugins and donor controls were repeated serially on
CPU 4 after the other measurements ended. The paired columns are
medians of the per-round change against the capped checked control.
Testing and MMIO are donor controls in both sweeps.

| Guest | Selected | Checked | Reserved | Deferred headers | VM | JSC | Reserved vs checked | Deferred vs checked | Reserved / JSC | Deferred / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 10.454 | 11.015 | 11.120 | 11.017 | 24.467 | 1.711 | +1.1% | -0.2% | 6.52× | 6.42× |
| AsyncPeerPlugin | 3.644 | 3.857 | 3.814 | 3.841 | 8.615 | 0.705 | -0.7% | +0.2% | 5.40× | 5.49× |
| Testing | 2.140 | 2.220 | 2.244 | 2.258 | 5.361 | 0.475 | +1.1% | +0.1% | 4.77× | 4.77× |
| MMIO | 3.672 | 3.863 | 3.833 | 3.918 | 10.411 | 0.786 | -0.7% | +1.4% | 4.87× | 4.98× |

The quiet repeat puts both independent guests above 5× JSC and the
donor controls above 4.7× JSC. MMIO's JSC median during the concurrent
sweep was 2.482 ms, compared with 0.786 ms when replayed alone. That
difference accounts for the lower apparent ratio in the first sweep.
Against the checked control, the independent quiet replays moved
by at most 1.1%. The selected continuation catalog was faster than
either reservation variant on both independent guests. The
reservation variants remain experimental.

#### Static and executed call closure on independent plugins

An audit joined the frozen catalog's installed entries to each
independent plugin's exact whole-module C call graph. The percentages
below use user-cycle samples attributed to whole-module Wasm function
bodies. A direct-only root has no indirect call in its generated
body. One hop requires every direct target to have a catalog entry.
Transitive closure also excludes roots that can reach an unbound
target or an indirect call through any statically reachable path.

| Guest | Sampled body cycles with a catalog entry | Direct-only roots | One-hop coverage | Transitive closure |
| --- | ---: | ---: | ---: | ---: |
| OptionsPlugin | 87.4% | 69.7% | 33.0% | 15.8% |
| AsyncPeerPlugin | 86.8% | 70.8% | 33.6% | 16.8% |

Both highest-sampled bodies on each guest match the same two catalog
entries. Both fall outside the static closure because they have
unbound direct targets. A separate exact-guest diagnostic counted
calls at every site in the twelve highest-sampled bound bodies and
reproduced the complete expansion reply. It subtracted one expansion
from a 51-expansion process with the same 50 warmups.

| Guest | Catalog entry | Body entries per expansion | Direct calls to bound targets | Direct calls to unbound targets |
| --- | --- | ---: | ---: | ---: |
| OptionsPlugin | `wk_catalog_2_33128` | 53,517 | 2,759 | 0 |
| OptionsPlugin | `wk_catalog_2_33136` | 44,534 | 0 | 0 |
| AsyncPeerPlugin | `wk_catalog_2_33128` | 17,574 | 1,398 | 0 |
| AsyncPeerPlugin | `wk_catalog_2_33136` | 14,187 | 0 | 0 |

Neither body performed an indirect call. The same two bodies account
for 15.3% and 13.2% of the whole-module body samples respectively.
The sampled paths mostly finish without calling onward. An offline
optimization that requires statically closed bodies would exclude
these paths. A reusable path specialization needs to keep a valid
continuation for each cold call when another request reaches it.

#### Prebinding small frame initialization on internal calls

In matched replays, the ordinary internal-call, one-copy call, and
two-copy call handlers accounted for 4.3% of sampled user cycles on
OptionsPlugin and 4.7% on AsyncPeerPlugin. They accounted for 6.0%
and 6.4% of the sampled indirect branch misses respectively. The
exact whole-module AOT counterparts enter functions without these
VM handlers.

The prototype selects precompiled x86-64 handlers when a lazy,
non-debuggable catalog instance resolves a direct Wasm call. It
verifies the callee's installed sequence and frame fields before
selecting a handler. The control keeps the ordinary variable-size
copy. The exact-copy variant uses a handler for the resolved frame
image size from zero through 128 bytes. The zero-fill variant can
also select a handler that writes zeros when every image cell is
zero. The frame-bound check, guest header, and continuation slot
are shared. A failed bound still enters the ordinary slow handler
with the copied arguments and the original caller frame.

In the 24-byte one-copy handler, Clang emits a 16-byte move and
an 8-byte move after the stack check. The zero-fill handler emits
the same-width stores without loading the image. The C fixture
matched 408 cases across all three operand layouts, including
overlapping arguments and frame exhaustion at the exact stack
limit. Lean checks that a zero fill of the verified image range
has the same effect as the existing frame copy.

The runner uses the same frozen donor library and manifest in all
catalog arms. The selected runner is a separate deployment
reference. The paired performance comparison uses the prototype
runner for its generic, exact-copy, and zero-fill modes so all
three share the same engine build.

The isolated translated loop exercised the two-copy handler with a
40-byte nonzero image. In the six quiet rotating rounds, the median
was 12.34 ns per iteration with the generic handler,
11.57 ns with exact copy, and 11.57 ns with zero
fill enabled. The median paired exact-copy change was -6.4%.
The zero-fill mode also selected exact copy for this image. The
loop retains its guest arithmetic and callee body.

All nine macro replies matched VM-only and JSC. The ten alternate
requests included three trapping requests with matching trap kinds
and guest frames. Both independent guests matched their diagnostic
reply and subsequent valid expansion in the same instance. The loop
fixture preserved the write before a nested trap and the full
stack-exhaustion trace. The traced macro replays invoked only
WasmKit, and the artifact hashes and installed entry counts matched
throughout the candidate comparisons.

Each timing process used 180 warmups and 61 timed expansions.
Foundation, Stringify, and the independent guests used four
rotating rounds. The other guests used three. The paired changes
are medians of within-round ratios against the generic arm.
Expansion times are in milliseconds.

Five holdouts.

| Guest | Selected | Generic | Exact copy | Zero fill | VM | JSC | Exact vs generic | Zero vs generic | Zero / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.549 | 1.588 | 1.591 | 1.502 | 3.285 | 0.366 | -2.3% | -7.4% | 4.10× |
| Stringify | 1.532 | 1.541 | 1.554 | 1.553 | 2.490 | 0.321 | -0.6% | -0.5% | 5.15× |
| CaseDetection | 15.000 | 14.465 | 15.210 | 14.980 | 38.872 | 2.677 | +3.0% | +4.1% | 5.74× |
| AddBlocker | 1.352 | 1.350 | 1.331 | 1.393 | 3.161 | 0.278 | +0.4% | +2.7% | 5.00× |
| KeyNames | 2.003 | 2.067 | 2.080 | 2.015 | 4.732 | 0.415 | +0.6% | -0.2% | 5.07× |

Independent plugins.

| Guest | Selected | Generic | Exact copy | Zero fill | VM | JSC | Exact vs generic | Zero vs generic | Zero / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 12.084 | 12.050 | 12.122 | 12.068 | 26.676 | 2.040 | +1.1% | -0.5% | 5.92× |
| AsyncPeerPlugin | 3.952 | 4.003 | 4.065 | 4.032 | 9.103 | 0.799 | +2.1% | +1.9% | 5.11× |

Donor controls.

| Guest | Selected | Generic | Exact copy | Zero fill | VM | JSC | Exact vs generic | Zero vs generic | Zero / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.700 | 2.846 | 2.914 | 2.899 | 6.267 | 0.726 | +2.4% | +1.6% | 3.99× |
| MMIO | 4.511 | 4.636 | 4.712 | 4.732 | 11.736 | 1.469 | +0.3% | +0.2% | 3.22× |

Independent plugins with the other benchmark jobs stopped.

| Guest | Selected | Generic | Exact copy | Zero fill | VM | JSC | Exact vs generic | Zero vs generic | Zero / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 10.273 | 10.441 | 10.592 | 10.288 | 24.116 | 1.711 | +2.3% | -1.0% | 5.96× |
| AsyncPeerPlugin | 3.662 | 3.654 | 3.681 | 3.640 | 8.455 | 0.722 | +0.5% | -0.7% | 5.04× |

The runner contains 99 specialized handler symbols totaling 11,729
machine-code bytes. Separate profiles reached the new handlers on
both independent plugins. The exact-copy handlers accounted for
4.8% of sampled cycles on OptionsPlugin and 5.9% on AsyncPeerPlugin.
Those profiles keep the frame checks and final indirect dispatch.

Hardware-counter replays subtract a one-expansion process from a
201-expansion process after identical 150-expansion warmups. These
are median user-mode events per expansion over three pairs. The
exact-guest AOT libraries are diagnostic controls.

| Guest | Engine | Retired instructions | Indirect branch misses |
| --- | --- | ---: | ---: |
| OptionsPlugin | Generic | 53.57 M | 397,399 |
| OptionsPlugin | Exact copy | 52.68 M | 402,082 |
| OptionsPlugin | Zero fill | 52.65 M | 392,999 |
| OptionsPlugin | Exact whole-module AOT | 27.46 M | 5,311 |
| AsyncPeerPlugin | Generic | 19.24 M | 151,352 |
| AsyncPeerPlugin | Exact copy | 18.90 M | 151,294 |
| AsyncPeerPlugin | Zero fill | 18.88 M | 150,930 |
| AsyncPeerPlugin | Exact whole-module AOT | 9.77 M | 2,379 |

The zero-fill variant retires about 1.7% fewer instructions on
OptionsPlugin and 1.9% fewer on AsyncPeerPlugin. Indirect branch
misses remain about 74× and 63× those of the respective
whole-module diagnostics.

In the quiet independent replay, zero fill improved paired expansion
times by 1.0% on OptionsPlugin and 0.7% on AsyncPeerPlugin. The same
arm took 5.96× and 5.04× JSC respectively. The variants remain
experimental.

#### Fusing common retain and release returns into catalog callers

This experiment removes the round trip through a separate callee and
resume on three frequently executed catalog bodies. The selected
targets are the validated retain and two release shapes already
exercised by the reference-count fixtures. A caller keeps its
ordinary guest stack bound check, then checks the actual linked
native entry. The successful kernel applies the original memory
and global effects and continues at the caller's existing resume.
The retain result already occupies its original argument slot.
Each kernel declines before any effects when a range check fails
or execution needs the callee's slow path. An unmatched target and
a declined kernel both use the original call and frame dispatch.

For shared continuation bodies the generated caller jumps to its
existing resume label. For standalone resumes it checks the linked
resume slot and tail-calls the exported wrapper. Clang inlined that
wrapper into one sampled retain caller. The lowered success path
continues with the caller's own memory operations and eventual
return. The callee's frame, entry dispatch, and return dispatch are
absent from that path. Lean checks that omitting the scratch frame
preserves the locations visible at the resume.

The donor-only selection uses counted return sites from Testing,
MMIO, and NodeInventory in two Swift versions. A selected direct
site needs a compatible signature and at least 320 counted returns
to the corresponding target across the donor replays. The initial
matcher could specialize 139 of those 360 sites. Adding the
separately emitted resume fragments reaches all 360 sites at 547
placements. The matched donor control relinks only the fragments
selected by donor data. Its index and exports match the selected
catalog.

A separate diagnostic also selects sites from the independent
plugins and CaseDetection. It covers 609 sites at 919 placements
and uses its own matched relink. All C code still comes from the
frozen donor archive. The holdout site selection is used to
measure the opportunity and does not enter the donor-only
artifact or its relink control.

The differential C fixture compared 95,040 cases against the
original callee entries, including 19,443 successful kernels and
75,597 effect-free declines. It varies input ranges, counter
values, and all assignments of the three release globals to
three storage slots. A separate fixture runs one of the rebuilt
callers with real linked entries. It matched 9,408 cases,
including stack exhaustion, memory traps, alternate entries and
resumes, results, and guest memory effects.

The donor-only relink adds 168,368 bytes to its matched control.
The wider diagnostic adds 240,224 bytes to its own control. Both
keep the original frozen catalog index and exported entry names.
The nine regular donor-only replays matched full VM-only and JSC
replies. The alternate requests matched all successful replies
and all three trap kinds and guest frame sequences. Both
independent plugins reproduced the VM diagnostic and recovered
on the next valid expansion in the same instance. Traced runs
invoked only WasmKit. Artifact checksums and the matched installed
entry counts agreed through the replays.

Timing processes use 180 warmups and 61 timed expansions. The two
independent plugins, Foundation, and Stringify ran four rotating
rounds. The remaining guests ran three. Expansion times are in
milliseconds. The paired columns use medians of within-round
ratios. The isolated rerun rotates both layouts and their own
controls on CPU 4.

Five holdouts.

| Guest | Selected | Matched control | Donor fusion | VM | JSC | Donor fusion vs Matched control | Donor fusion / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.410 | 1.464 | 1.487 | 3.221 | 0.354 | +0.9% | 4.16× |
| Stringify | 1.558 | 1.568 | 1.553 | 2.582 | 0.330 | -1.1% | 4.70× |
| CaseDetection | 14.462 | 14.798 | 15.087 | 38.215 | 2.565 | +2.5% | 5.72× |
| AddBlocker | 1.285 | 1.281 | 1.286 | 3.063 | 0.258 | +0.3% | 4.99× |
| KeyNames | 2.023 | 1.998 | 1.987 | 4.739 | 0.416 | -1.3% | 4.75× |

Independent plugins.

| Guest | Selected | Matched control | Donor fusion | VM | JSC | Donor fusion vs Matched control | Donor fusion / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 11.677 | 11.530 | 11.673 | 27.260 | 2.015 | -0.2% | 5.81× |
| AsyncPeerPlugin | 3.947 | 3.835 | 3.886 | 8.973 | 0.752 | +0.2% | 5.14× |

Testing and MMIO donor controls.

| Guest | Selected | Matched control | Donor fusion | VM | JSC | Donor fusion vs Matched control | Donor fusion / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.652 | 2.779 | 2.703 | 6.419 | 0.592 | -2.9% | 4.56× |
| MMIO | 4.151 | 4.475 | 4.262 | 11.530 | 1.186 | -3.0% | 3.85× |

Wider diagnostic.

| Guest | Matched control | Diagnostic | VM | JSC | Diagnostic vs Matched control | Diagnostic / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 12.215 | 11.866 | 29.024 | 2.039 | -5.0% | 5.75× |
| AsyncPeerPlugin | 3.738 | 3.748 | 9.100 | 0.759 | -3.5% | 4.94× |
| CaseDetection | 15.821 | 15.575 | 41.314 | 2.842 | -5.7% | 5.42× |

Independent plugins with the other benchmark jobs stopped.

| Guest | Selected | Matched control | Donor fusion | Diagnostic control | Diagnostic | VM | JSC | Donor fusion vs Matched control | Diagnostic vs Diagnostic control | Donor fusion / JSC | Diagnostic / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 10.469 | 10.172 | 10.321 | 10.355 | 9.895 | 24.063 | 1.716 | +1.5% | -5.1% | 5.93× | 5.72× |
| AsyncPeerPlugin | 3.631 | 3.633 | 3.599 | 3.642 | 3.504 | 8.595 | 0.724 | -0.5% | -4.2% | 5.03× | 4.82× |

The instrumentation subtracts a one-expansion process from a
51-expansion process after the same 50 warmups. The counts below are
rounded per expansion. A fallback includes both a different linked
target and a decline inside a matched kernel.

| Guest | Arm | Site executions | Retain fast returns | Release fast returns | Fallbacks |
| --- | --- | ---: | ---: | ---: | ---: |
| Foundation | donor | 517 | 517 | 0 | 0 |
| Stringify | donor | 1,038 | 1,038 | 0 | 0 |
| CaseDetection | donor | 17,921 | 17,921 | 0 | 0 |
| AddBlocker | donor | 488 | 0 | 0 | 488 |
| KeyNames | donor | 4,410 | 2,796 | 1,350 | 264 |
| Testing | donor | 2,414 | 2,414 | 0 | 0 |
| MMIO | donor | 16,658 | 16,425 | 0 | 233 |
| OptionsPlugin | donor | 19,248 | 12,512 | 5,430 | 1,306 |
| AsyncPeerPlugin | donor | 7,206 | 4,256 | 2,134 | 816 |
| CaseDetection | diagnostic | 113,855 | 43,774 | 42,053 | 28,028 |
| OptionsPlugin | diagnostic | 83,364 | 31,720 | 42,405 | 9,239 |
| AsyncPeerPlugin | diagnostic | 26,505 | 10,059 | 13,076 | 3,370 |

The OptionsPlugin PMU sweep subtracts a one-sample replay from a
201-sample replay after 150 identical warmups. Each row reports
three user-mode counter pairs. The whole-module library is an
exact-guest diagnostic.

| Layout | Arm | Retired instructions | Indirect branch misses |
| --- | --- | ---: | ---: |
| Donor-only | control | 53.56 M | 384,715 |
| Donor-only | donor | 53.03 M | 379,272 |
| Wider diagnostic | control | 53.54 M | 407,730 |
| Wider diagnostic | diagnostic | 51.28 M | 339,233 |
| Wider diagnostic | whole | 27.46 M | 5,385 |

The donor-only arm fused about 18,000 calls per OptionsPlugin
expansion and 6,400 per AsyncPeerPlugin expansion. Its isolated
latencies remained at 5.93× and 5.03× JSC. The wider diagnostic
fused about 74,000 and 23,000 calls, respectively. It ran 5.1%
and 4.2% faster than its matched control in the quiet sweep,
with median latencies 5.72× and 4.82× JSC.

Of the 609 wider diagnostic sites, 117 appear only in standalone
fragments with a single direct call in the emitted C function.
The earlier return census attributes 39,215 OptionsPlugin returns,
11,802 AsyncPeerPlugin returns, and 54,221 CaseDetection returns
per expansion to those sites. This measures sites where the
linker could choose a precompiled fragment at target resolution.
The measured prototype still checks the target on each invocation.

#### Binding fused caller entries at link time

The previous donor-only build used a list of hot retain and release
sites and checked the linked callee's code head on each execution.
This experiment generates precompiled caller variants from the
existing donor archive using the emitted caller layout and callee
signature. It found 12,690 standalone caller slots and 1,844 slots
in shared continuations. The generator used no holdout bodies or
profiles. The experiment preserved the selected v11 manifest
byte for byte. The library grew from 128.4 MB to 145.5 MB and
added one export for the optional recipe lookup.

A recipe identifies the generic segment head and supplies guarded
and bound heads for each supported retain or release target.
The eager linker publishes the variant after resolving the call
target and its frame operands. The lazy linker does the same when
it completes a pending call or finds an already compiled callee.
Publication requires the generic head and an exact match to the
installed callee code head. The bound variant can skip the repeated
identity check. The guarded and bound variants both retain stack
checks, retain and release conditions, and the generic call at
cold exits. ARC targets keep their original entry heads so the
identity checked by the linker stays valid.

The replays compare the previously selected artifact, the expanded
library with recipes disabled, the guarded variant, the bound variant,
VM-only, and JSC. The three experimental arms share the same engine,
manifest, and installed bodies. Each round uses 180 warmups and 61
samples on the same request. Times are in milliseconds. Relative
changes and JSC ratios are medians of the per-round paired ratios.

Five holdouts.

| Guest | Selected | Generic | Guarded | Bound | VM | JSC | Guarded vs generic | Bound vs generic | Bound vs guarded | Bound / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.736 | 1.551 | 1.534 | 1.575 | 3.422 | 0.429 | +0.1% | +1.8% | +3.0% | 3.56× |
| Stringify | 1.657 | 1.580 | 1.592 | 1.597 | 2.637 | 0.302 | +2.1% | +1.2% | +0.1% | 5.31× |
| CaseDetection | 14.925 | 15.693 | 15.990 | 15.538 | 39.876 | 2.593 | +2.6% | +2.4% | -3.4% | 6.12× |
| AddBlocker | 1.272 | 1.280 | 1.256 | 1.263 | 3.035 | 0.267 | -1.7% | -2.0% | +0.6% | 4.70× |
| KeyNames | 2.038 | 2.000 | 1.953 | 2.001 | 4.687 | 0.415 | -2.2% | +0.1% | +1.1% | 4.83× |

Independent plugins.

| Guest | Selected | Generic | Guarded | Bound | VM | JSC | Guarded vs generic | Bound vs generic | Bound vs guarded | Bound / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 12.274 | 11.964 | 11.983 | 11.818 | 28.004 | 2.035 | +0.2% | -0.3% | +1.0% | 5.95× |
| AsyncPeerPlugin | 3.943 | 3.872 | 3.881 | 3.850 | 8.974 | 0.765 | -1.1% | -0.6% | -1.2% | 4.99× |

Donor controls.

| Guest | Selected | Generic | Guarded | Bound | VM | JSC | Guarded vs generic | Bound vs generic | Bound vs guarded | Bound / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.842 | 2.840 | 2.955 | 2.990 | 6.652 | 0.704 | +3.8% | +4.2% | +3.2% | 4.24× |
| MMIO | 4.606 | 4.712 | 4.643 | 4.569 | 11.784 | 1.062 | -1.5% | -3.0% | -1.6% | 4.25× |


The assembly for a standalone retain body loads the linked head
and branches on identity in the guarded variant. The bound
variant omits those loads and comparison on the hot path. Both
bodies retain the stack check and tail-jump to the same native
resume on success.

The eager and lazy loaders produced identical replies for Foundation
and OptionsPlugin. Eager linking exercised 647 fused returns on
the OptionsPlugin verification request sequence, while Foundation
retained generic entries on the exercised eager path. With lazy
linking, both guests exercised bound and guarded entries. The
previous engine loaded the expanded artifact with zero fused
returns. Each timed experimental arm installed the same number
of bodies as its matched generic control. Process tracing of
reply replays recorded only the WasmKit executable. The
release artifact checksum held across the replays.

Two differential fixtures exercised one real standalone caller and
one real shared caller with ASan and UBSan. Across 37,632 cases
they checked matched and mismatched target heads, stack exhaustion,
a memory trap, and post-call state. All nine plugins returned the
same full expansion replies. The varied holdout requests yielded
seven matching replies and three matching traps. The two memory
traps and one unreachable trap retained every observed guest
frame. On both independent plugins the diagnostic and subsequent
valid expansion matched within the same instance. The CoreMark
VM replay completed and validated its CRC in each arm.

The instrumented copy of the library uses the same manifest.
Subtracting a one-expansion run from a 51-expansion run after the
same 50 warmups estimates successful and cold entries per expansion.
Each successful fusion avoids the original call and return
dispatches. The guarded and bound arms showed the same counts
within run-to-run variation.

| Guest | Retain fast returns | Release fast returns | Cold exits |
| --- | ---: | ---: | ---: |
| Foundation | 789 | 0 | 0 |
| Stringify | 1,526 | 0 | 0 |
| CaseDetection | 35,780 | 15,620 | 2,970 |
| AddBlocker | 0 | 0 | 0 |
| KeyNames | 5,205 | 3,625 | 607 |
| Testing | 2,007 | 0 | 0 |
| MMIO | 13,587 | 0 | 0 |
| OptionsPlugin | 25,462 | 19,246 | 2,942 |
| AsyncPeerPlugin | 8,185 | 6,269 | 1,127 |

OptionsPlugin PMU counters use the difference between one and
201 samples after 150 warmups. Each row is the median of
three pairs. Whole AOT loads the exact-guest diagnostic build.

| Arm | Retired instructions | Indirect branch misses |
| --- | ---: | ---: |
| Generic | 53.56 M | 390,042 |
| Guarded | 51.99 M | 374,008 |
| Bound | 51.73 M | 363,842 |
| Whole AOT | 27.47 M | 5,582 |

Compared with the guarded variant, publishing the bound entry
saved about 265,000 instructions and 10,200 indirect branch
misses per OptionsPlugin expansion. The bound variant still
retired 1.88× as many instructions and incurred 65× as many
indirect branch misses as exact-guest whole AOT.

The frozen donor build improved on VM-only latency in the five
holdouts and both independent plugins. The holdouts ranged from
3.56× to 6.12× JSC, and the independent plugins reached 5.95× and
4.99×. Despite the lower per-entry instruction count, the bound
variant's paired latency changes relative to the generic arm
were small and varied by workload. AddBlocker installed native
bodies but exercised no fused calls, so its measured variance
does not establish a fusion improvement. The experiment missed
the under-2× gate. Its runtime and library remain experimental.

Independent plugins with the other benchmark jobs stopped.

| Guest | Selected | Generic | Guarded | Bound | VM | JSC | Guarded vs generic | Bound vs generic | Bound vs guarded | Bound / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 10.340 | 10.328 | 10.073 | 10.101 | 24.272 | 1.698 | -2.4% | -1.7% | +0.5% | 5.93× |
| AsyncPeerPlugin | 3.727 | 3.654 | 3.603 | 3.588 | 8.498 | 0.720 | -1.4% | -1.1% | +0.2% | 5.00× |

CaseDetection with the other benchmark jobs stopped.

| Guest | Selected | Generic | Guarded | Bound | VM | JSC | Guarded vs generic | Bound vs generic | Bound vs guarded | Bound / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| CaseDetection | 12.557 | 12.999 | 12.771 | 12.722 | 33.836 | 2.322 | -1.0% | -1.9% | -0.3% | 5.47× |

The isolated reruns put the bound variant 1.1–1.9% ahead of
the generic control. Bound and guarded were within 0.5% of
each other. The 34.7 ms bound median from the first concurrent
CaseDetection round did not recur in the five isolated rounds.
CaseDetection's isolated 5.47× JSC ratio uses the JSC timings
from the same rerun.

#### Link-bound direct calls and returns

This experiment uses the existing v11 recipe lookup to replace a
caller segment after its local call has resolved. The first variant
makes the linked call a direct native tail jump. The second variant
jumps to a copy of the callee's original C entry and body. A
same-instance return from that copy jumps directly to the caller's
original resume entry. Both variants keep the Wasm arguments and
results in the original slots, construct the original callee frame,
and pass the existing operand pointers. No runtime branch chooses
between the variants.

The linker publishes a variant only when the loaded callee head
matches the recipe. Unresolved or incompatible calls use the
original path. Stack exhaustion, the frame image helper, and
cross-instance returns also use the original paths. If the
copied callee itself dispatches to a guest call, that call uses
the original callee resume and any subsequent return dispatches
normally. A direct return still uses the saved operand cursor
and caller stack, and can enter the original resume when
another optimization has installed an equivalent resume entry.

The candidate reuses donor sources for the three retain and
release entries from the previous experiment. It generates
22,959 pairs of variants across 14,534 candidate caller slots.
The generation uses the selected donor sources and manifest
operands. Holdout code and profile data do not contribute to the
artifact. The canonical manifest is byte-identical and both
variants share the same runtime, artifact, matching, frame
layout, and installed function count as the generic arm. The
older selected artifact is included as a separate reference.

Disassembly of a standalone pair shows a direct jump from the
caller into the copied callee body and a direct jump from that
body into the caller resume. The direct-call-only arm jumps
to the original callee, whose same-instance return still
dispatches indirectly.

The timed replays use identical requests with 180 warmups and 61
samples per process. Foundation, Stringify, and both independent
plugins use four rotating rounds, and the other workloads use
three. Times are in milliseconds. Percentage changes and JSC
ratios are medians of the per-round paired ratios.

Five holdouts.

| Guest | Selected | Generic | Direct call | Direct call and return | VM | JSC | Direct call vs generic | Direct call and return vs generic | Direct call and return vs direct call | Direct call and return / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.535 | 1.499 | 1.527 | 1.537 | 3.364 | 0.394 | +0.5% | +3.3% | +1.6% | 3.92× |
| Stringify | 1.634 | 1.631 | 1.658 | 1.680 | 2.645 | 0.306 | +2.9% | +3.2% | +1.3% | 5.57× |
| CaseDetection | 14.882 | 15.657 | 16.155 | 16.140 | 40.986 | 2.648 | +3.2% | +3.1% | -1.0% | 6.10× |
| AddBlocker | 1.242 | 1.239 | 1.231 | 1.238 | 3.021 | 0.261 | -0.7% | -0.1% | +0.3% | 4.72× |
| KeyNames | 2.087 | 2.014 | 2.470 | 2.351 | 5.143 | 0.440 | +22.6% | +16.7% | +3.2% | 5.11× |

Independent plugins.

| Guest | Selected | Generic | Direct call | Direct call and return | VM | JSC | Direct call vs generic | Direct call and return vs generic | Direct call and return vs direct call | Direct call and return / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 12.171 | 11.922 | 13.018 | 12.448 | 28.260 | 2.142 | +3.1% | +1.9% | -2.4% | 5.84× |
| AsyncPeerPlugin | 4.228 | 3.808 | 4.058 | 4.040 | 8.984 | 0.875 | +4.0% | +3.6% | -2.0% | 4.82× |

Donor controls.

| Guest | Selected | Generic | Direct call | Direct call and return | VM | JSC | Direct call vs generic | Direct call and return vs generic | Direct call and return vs direct call | Direct call and return / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.803 | 2.892 | 2.812 | 2.918 | 6.444 | 0.666 | -2.0% | +1.7% | +3.8% | 4.38× |
| MMIO | 4.566 | 4.886 | 4.660 | 4.571 | 12.062 | 1.305 | +1.6% | -0.2% | -1.9% | 3.50× |

Independent plugins with the other benchmark jobs stopped.

| Guest | Selected | Generic | Direct call | Direct call and return | VM | JSC | Direct call vs generic | Direct call and return vs generic | Direct call and return vs direct call | Direct call and return / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 10.385 | 10.852 | 11.027 | 10.696 | 24.198 | 1.730 | +2.2% | -0.7% | -2.2% | 6.22× |
| AsyncPeerPlugin | 3.655 | 3.718 | 3.755 | 3.739 | 8.540 | 0.710 | +0.9% | +0.7% | -0.5% | 5.27× |

OptionsPlugin PMU counts are per expansion, from three pairs
subtracting a one-sample process from a 201-sample process after
150 identical warmups. Whole AOT is an exact-guest diagnostic.

| Arm | Retired instructions | Indirect branch misses | Instruction-cache misses |
| --- | ---: | ---: | ---: |
| Generic | 53.58 M | 396,757 | 3.24 M |
| Direct call | 53.38 M | 400,052 | 3.46 M |
| Direct call and return | 53.11 M | 388,005 | 3.78 M |
| Whole AOT | 27.45 M | 5,579 | 0.70 M |

The paired direct jumps save 0.47 million retired instructions and
about 8,750 indirect branch misses per OptionsPlugin expansion,
while instruction-cache misses increase by 16.7%. In a separate
profile, the new caller and callee bodies account for 5.3% of
sampled cycles on the full direct variant. The library grows from
128.4 MB to 171.7 MB with the full set of copies.

Two differential fixtures cover one real standalone caller and one
real shared caller. Across 37,632 cases they agree on results,
memory effects, traps, and original dispatch on mismatches or
stack exhaustion. All nine macro workloads match the full VM
and JSC replies, with only WasmKit executing during the traced
replays. The ten alternate holdout requests agree, including two
memory traps and one unreachable trap with matching guest
backtraces. Both independent plugins match the diagnostic and
subsequent valid response in the same instance. The artifact
checksums match before and after every timed cohort.

**Donor-ranked direct pairs**

The broad dispatch variant lowers the dynamic instruction count,
but the extra copies increase instruction-cache misses. A second
relink limits publication to the 24 busiest eligible return pairs
per donor family, using only archived Testing, MMIO, and Swift
6.0 and 6.2 NodeInventory return counts. These selections overlap
and produce 84 distinct pairs. Calls outside the shortlist keep
the original instructions. This comparison retains the unused
compiled copies in the selective library to keep the native code
layout comparable with the broad build.

A separate audit applies the frozen shortlist to the earlier
return census. The 84 pairs cover 17,506 of OptionsPlugin's
98,051 counted ARC returns per expansion, 6,566 of
AsyncPeerPlugin's 31,761, and 17,003 of CaseDetection's 135,419.
These are eligible returns before checking frame initialization
and whether a callee leaves via a cold call. The audit does
not select or alter the shortlist.

Three rotating rounds use identical requests with 180 warmups
and 61 measured expansions per process. Times are in milliseconds.
Percentage changes and JSC ratios are medians of the paired ratios.

Holdouts.

| Guest | Generic | Wide pairs | Selective calls | Selective pairs | VM | JSC | Selective pairs vs generic | Selective pairs / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.380 | 1.342 | 1.339 | 1.333 | 2.980 | 0.313 | -2.2% | 4.23× |
| Stringify | 1.540 | 1.525 | 1.502 | 1.569 | 2.476 | 0.266 | +1.6% | 5.95× |
| CaseDetection | 14.204 | 14.633 | 13.816 | 14.061 | 37.218 | 2.561 | +1.6% | 5.49× |
| AddBlocker | 1.244 | 1.247 | 1.266 | 1.263 | 2.971 | 0.258 | +3.2% | 4.90× |
| KeyNames | 1.997 | 2.016 | 1.929 | 1.943 | 4.671 | 0.395 | -1.5% | 4.97× |

Independent plugins.

| Guest | Generic | Wide pairs | Selective calls | Selective pairs | VM | JSC | Selective pairs vs generic | Selective pairs / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 11.594 | 11.670 | 11.536 | 11.550 | 26.151 | 1.902 | -0.7% | 6.22× |
| AsyncPeerPlugin | 3.895 | 4.048 | 3.904 | 3.817 | 8.798 | 0.749 | -1.9% | 5.11× |

Donor controls.

| Guest | Generic | Wide pairs | Selective calls | Selective pairs | VM | JSC | Selective pairs vs generic | Selective pairs / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.668 | 2.564 | 2.505 | 2.458 | 5.893 | 0.610 | -8.1% | 4.50× |
| MMIO | 4.550 | 4.350 | 4.098 | 4.049 | 11.217 | 1.116 | -11.2% | 3.62× |

The separately repeated OptionsPlugin counter sweep yielded
3.29 million instruction-cache misses per expansion in the
generic arm, 3.69 million with the wide pairs, and 3.33 million
with the shortlist. Indirect branch misses were 410,162,
371,248, and 378,744, respectively. The shortlist loses
part of the broad branch reduction and brings instruction-cache
misses closer to the generic path.

The selective artifact kept all nine full replies and installed
body counts. The traced replays executed only WasmKit and the
artifact checksums held. The ten alternate requests again
matched, including all three trap kinds and observed guest
backtraces, and both independent instances handled a diagnostic
and the next valid expansion consistently with the VM.

The largest gains are on the Testing and MMIO donor controls.
The independent plugins are within 2% of the generic relink and
the five holdouts vary across both directions. Both variants
remain benchmark prototypes above the under-2× JSC release gate.

#### Matching VM regions across register layouts

The whole-function catalog still installs its original native
bodies. On a catalog miss, the region matcher can also use a
sequence of lowered VM opcodes without requiring the donor's
register-alias pattern. The template reads each operand in the
guest's original instruction stream and commits each write in
instruction order. It does not forward a cached register value
past a potentially aliasing write. On a taken branch or a
trapping memory access it resumes through the original VM
target or trap handler.

The frozen library contains the same v11 continuation manifest,
4,096 exact-binding regions, and 6,011 alias-independent regions
from the archived Testing, MMIO, and two NodeInventory donor
profiles. An additional arm extends the generic region set
with 3,769 two-op combinations of the 64 highest-frequency
opcodes in those profiles. This step does not require the two
opcodes to be adjacent in a donor. Every template still requires
the exact opcode sequence in the loaded guest. Only donor
profiles rank the opcodes. A sizing audit of Foundation and
AddBlocker sampled prefixes informed the budget of 64 opcodes.
The independent plugins replayed after the selection closed.

The v3 descriptor accepts both named bindings and sequences
with independent operands. The loader prefers exact bindings
when both templates match at the same length. It keeps the
existing private memory gate for templates with memory access.
Every timed mixed arm loads the same library. A load-time
switch selects no regions, exact bindings, exact plus
alias-independent regions, or all regions with the extra pairs.
The pure VM and JSC arms use the same expansion requests.

Archived samples estimate how many prefixes the loader can
match. They do not account for which regions the loader
installs on a complete instruction stream or how early a
branch exits an installed region.

| Archived profile | Starts with a supported first opcode | Exact bindings | Hybrid | With extra pairs |
| --- | ---: | ---: | ---: | ---: |
| Testing | 1,176 | 787 | 904 | 994 |
| MMIO | 622 | 427 | 471 | 515 |
| Foundation | 4,890 | 2,777 | 3,539 | 4,059 |
| AddBlocker | 4,691 | 2,511 | 3,267 | 3,748 |

The live counters subtract a one-expansion run from a
41-expansion run after 80 warmups. The table subtracts each
region entry from the number of original operations the
region actually executes, including the trapping operation
when a memory check exits early.

| Guest | VM dispatches avoided with exact regions | Hybrid | With extra pairs |
| --- | ---: | ---: | ---: |
| Foundation | 18,845 | 22,267 | 22,663 |
| Stringify | 84,123 | 95,547 | 98,818 |
| OptionsPlugin | 310,059 | 346,028 | 381,995 |
| AsyncPeerPlugin | 114,089 | 130,090 | 143,109 |
| CaseDetection | 86,704 | 122,688 | 135,689 |
| AddBlocker | 44,725 | 54,875 | 53,228 |
| KeyNames | 57,874 | 64,188 | 69,444 |
| Testing | 57,422 | 67,583 | 69,514 |
| MMIO | 75,399 | 120,884 | 126,261 |

The PMU comparisons subtract a one-sample run from a
201-sample run after 150 warmups and use the median of three
user-mode counter pairs. Whole AOT uses the existing exact-guest
diagnostic library.

| Guest | Mode | Cycles | Retired instructions | Indirect branch misses |
| --- | --- | ---: | ---: | ---: |
| Stringify | No regions | 5.75 M | 6.11 M | 85,114 |
| Stringify | Exact bindings | 5.86 M | 5.59 M | 51,623 |
| Stringify | Hybrid | 5.95 M | 5.56 M | 45,106 |
| Stringify | With extra pairs | 5.49 M | 5.54 M | 42,328 |
| Stringify | Whole AOT | 0.97 M | 2.29 M | 1,126 |
| OptionsPlugin | No regions | 43.68 M | 53.56 M | 410,272 |
| OptionsPlugin | Exact bindings | 43.01 M | 51.52 M | 320,866 |
| OptionsPlugin | Hybrid | 43.25 M | 51.36 M | 298,239 |
| OptionsPlugin | With extra pairs | 43.34 M | 51.13 M | 285,563 |
| OptionsPlugin | Whole AOT | 8.63 M | 27.47 M | 5,257 |

Each timing round uses 180 warmups and 61 measurements per process
on one pinned CPU. Foundation, Stringify, and the independent
plugins use four rotating rounds. The other workloads use three.
Timings are in milliseconds. The paired change and relative-to-JSC
columns are medians of the individual round ratios.

Five holdouts.

| Guest | Selected | No regions | Exact bindings | Hybrid regions | With extra pairs | VM | JSC | Exact vs no regions | Hybrid vs no regions | Hybrid vs exact | With extra pairs vs hybrid | With extra pairs / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.549 | 1.527 | 1.590 | 1.628 | 1.637 | 3.384 | 0.389 | +1.6% | +8.3% | +6.1% | -1.6% | 4.32× |
| Stringify | 1.667 | 1.672 | 1.555 | 1.656 | 1.695 | 2.706 | 0.305 | -6.3% | -1.0% | +5.7% | +4.9% | 5.62× |
| CaseDetection | 16.078 | 16.282 | 16.150 | 16.086 | 16.387 | 40.760 | 2.742 | -0.8% | -1.9% | +1.7% | +0.8% | 5.94× |
| AddBlocker | 1.424 | 1.411 | 1.381 | 1.376 | 1.407 | 3.335 | 0.294 | -1.7% | -1.7% | -1.3% | +2.8% | 4.73× |
| KeyNames | 2.193 | 2.217 | 2.144 | 2.171 | 2.169 | 5.183 | 0.442 | -3.3% | -2.1% | +1.3% | -0.3% | 4.78× |

Independent plugins.

| Guest | Selected | No regions | Exact bindings | Hybrid regions | With extra pairs | VM | JSC | Exact vs no regions | Hybrid vs no regions | Hybrid vs exact | With extra pairs vs hybrid | With extra pairs / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 12.885 | 12.666 | 12.511 | 12.413 | 12.612 | 28.786 | 2.196 | -2.0% | -3.0% | -0.9% | +1.0% | 5.75× |
| AsyncPeerPlugin | 4.182 | 4.219 | 4.117 | 4.133 | 4.223 | 9.745 | 0.822 | -1.7% | -1.3% | +0.1% | +0.4% | 5.15× |

Donor controls.

| Guest | Selected | No regions | Exact bindings | Hybrid regions | With extra pairs | VM | JSC | Exact vs no regions | Hybrid vs no regions | Hybrid vs exact | With extra pairs vs hybrid | With extra pairs / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 3.315 | 2.948 | 2.959 | 2.956 | 2.792 | 6.630 | 0.608 | -5.0% | -1.0% | +2.7% | -5.6% | 4.48× |
| MMIO | 4.794 | 4.784 | 4.774 | 4.570 | 4.854 | 12.838 | 1.173 | -0.4% | -3.3% | -4.7% | +5.1% | 4.17× |

Independent plugins with the other benchmark jobs stopped.

| Guest | Selected | No regions | Exact bindings | Hybrid regions | With extra pairs | VM | JSC | Exact vs no regions | Hybrid vs no regions | Hybrid vs exact | With extra pairs vs hybrid | With extra pairs / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 11.229 | 11.356 | 11.102 | 11.016 | 11.027 | 26.096 | 1.843 | -1.6% | -2.8% | -1.2% | +0.1% | 5.99× |
| AsyncPeerPlugin | 3.922 | 3.966 | 3.869 | 3.847 | 3.862 | 9.097 | 0.764 | -1.9% | -2.5% | -0.6% | +0.3% | 5.08× |

The loader fixture accepts arbitrary guest aliases for an independent
template, prefers an exact binding when it also matches, and rejects
mixed wildcard and named operands. The C differential run covered
222,016 cases, including 86,661 traps. Its independent reference
checked registers, memory, globals, exit cursors, and accumulator
state. The Lean model proves that resolving operands at each
operation preserves sequential writes with arbitrary slot aliasing.

The frozen checksum gate covered all nine full replies and installed
body counts. The timed mixed arms shared the same manifest and
native library. The process traces showed only WasmKit. The ten
alternate holdout requests matched VM-only, including the backtraces
of the two bounds traps and one unreachable trap. The independent
diagnostics and the following valid responses also matched in the
same instances.

The extended pack retired 4.5% fewer instructions and incurred 30%
fewer indirect branch misses on OptionsPlugin than the no-region
arm in the counter sweep. It avoided about 72,000 more VM dispatches
per expansion than the exact-binding pack. The extra pairs made
little difference to the independent plugins' serial medians relative
to the hybrid pack. Exact bindings were fastest among the region
variants on Stringify. The most extensive pack reached 4.32–5.94×
JSC on the five holdouts and 5.99× and 5.08× on the serial
independent replays. It remains a benchmark prototype above the
under-2× release gate.

The region-loader test worktree passed all 163 WasmKit tests in
28 suites. The selected and experimental runners each validated
both pinned direct-threaded CoreMark runs with external regions
disabled. The two-run medians were 2,441 and 2,365 iterations
per second, respectively.

#### Returning from resolved VM misses without unwinding typed callers

The prebound typed catalog normally materializes guest slots and
unwinds the native call chain when a call has to take the generic
path. This probe invokes an already linked local target from the
typed caller and uses a temporary return continuation to refresh
the memory view and read the existing result slots. The typed
caller then continues with its live C values. A trap keeps its
existing guest frame chain and propagates the pending VM error
to the outer dispatcher. The temporary return slot is restored
before the helper exits.

The linker publishes one capability word per installed function
in catalog format 13. It leaves the existing instruction stream
and typed call words at the same relative interfaces after
shifting the typed lookup displacements. The capability requires
software bounds checks, parsing and execution with Wasm exceptions
disabled, at most one private wasm32 memory, and only host
function imports. The fast-frame arm enters only resolved targets that fit the
linked frame. The all-frame arm delegates other direct calls to
the existing VM call handler using a temporary operand record.
Lazy compilation may update that temporary record. The original
linked stream remains available to the generic path. On a thread
already inside a synchronous fallback, the helper declines so a
guest cannot extend the native stack through repeated re-entry. No machine return crosses a
WasmKit API boundary with a C stack local still in use.

The new catalog uses the same donor entries as the 3,638-body
typed prebound library. It adds the fallback on 14,013 direct
sites, reads the relocated typed words, and refreshes the
memory view after a nested typed call. Guest native code
does not contribute to the benchmark artifact. The V13 unwind
control disables the capability and uses the exact same
library as the synchronous arm. V12 typed and the selected
continuation catalog use the same experimental runner, guest
inputs, and software bounds checks.

For the timing sweeps, each process uses 180 warmups and 61 timed
expansions. Foundation, Stringify, and the two independent
plugins use four rotating rounds. The other guests use three.
Times are in milliseconds. Paired changes and JSC ratios are
medians of the per-round ratios.

Five holdouts.

| Guest | Selected | V13 unwind | V12 typed | Sync fast frame | Sync all frames | VM | JSC | V12 vs V13 unwind | Sync vs V13 unwind | Sync vs V12 | All vs fast frames | Sync / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.722 | 1.717 | 1.820 | 1.815 | 1.778 | 3.494 | 0.428 | +5.4% | +3.7% | -1.6% | -0.7% | 4.21× |
| Stringify | 1.693 | 1.835 | 1.819 | 1.838 | 1.860 | 2.682 | 0.319 | -0.9% | +2.2% | +2.7% | -0.1% | 5.79× |
| CaseDetection | 15.606 | 17.156 | 17.027 | 17.966 | 17.734 | 42.000 | 2.821 | -0.5% | +0.9% | +3.9% | -0.4% | 6.27× |
| AddBlocker | 1.388 | 1.486 | 1.445 | 1.513 | 1.514 | 3.315 | 0.291 | -2.8% | +2.0% | +4.8% | -0.2% | 5.20× |
| KeyNames | 2.256 | 2.390 | 2.338 | 2.418 | 2.473 | 5.090 | 0.444 | -2.1% | +3.2% | +5.5% | -2.2% | 5.56× |

Independent plugins.

| Guest | Selected | V13 unwind | V12 typed | Sync fast frame | Sync all frames | VM | JSC | V12 vs V13 unwind | Sync vs V13 unwind | Sync vs V12 | All vs fast frames | Sync / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 12.735 | 13.409 | 13.492 | 14.007 | 14.203 | 29.772 | 2.160 | -1.8% | +2.0% | +4.5% | +1.4% | 6.39× |
| AsyncPeerPlugin | 4.284 | 4.450 | 4.513 | 4.645 | 4.656 | 9.896 | 0.845 | +1.8% | +3.9% | +1.5% | -0.5% | 5.51× |

Donor controls.

| Guest | Selected | V13 unwind | V12 typed | Sync fast frame | Sync all frames | VM | JSC | V12 vs V13 unwind | Sync vs V13 unwind | Sync vs V12 | All vs fast frames | Sync / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 3.085 | 3.079 | 3.141 | 3.214 | 3.184 | 6.832 | 0.717 | +2.1% | +3.4% | +1.9% | -3.2% | 4.34× |
| MMIO | 4.965 | 5.146 | 5.264 | 5.139 | 5.064 | 12.917 | 1.139 | -1.9% | +0.1% | -4.7% | -1.3% | 4.37× |


A separate instrumented library subtracts a one-expansion replay
from 41 expansions after 80 warmups. Declined calls use the
original unwind path. Counts include direct fallback attempts
only.

| Guest | Declined | Returned to the typed caller | Traps |
| --- | ---: | ---: | ---: |
| Foundation | 1,491 | 274 | 0 |
| Stringify | 2,891 | 73 | 0 |
| CaseDetection | 31,482 | 566 | 0 |
| AddBlocker | 3,553 | 1,133 | 0 |
| KeyNames | 6,340 | 77 | 0 |
| OptionsPlugin | 29,735 | 84 | 0 |
| AsyncPeerPlugin | 11,471 | 84 | 0 |
| Testing | 4,300 | 159 | 0 |
| MMIO | 12,695 | 188 | 0 |

The PMU comparison uses the median of three user-mode counter
pairs. It subtracts a one-expansion process from 201 expansions
after 150 identical warmups. The whole AOT library is an
exact-guest diagnostic.

| Guest | Mode | Cycles | Retired instructions | Indirect branch misses | Store dispatches |
| --- | --- | ---: | ---: | ---: | ---: |
| OptionsPlugin | V13 unwind | 43.37 M | 63.62 M | 369,843 | 16.75 M |
| OptionsPlugin | V12 typed | 46.83 M | 63.22 M | 366,373 | 16.40 M |
| OptionsPlugin | Sync fast frame | 46.64 M | 65.23 M | 366,055 | 17.19 M |
| OptionsPlugin | Sync all frames | 47.32 M | 65.22 M | 370,071 | 17.05 M |
| OptionsPlugin | Whole AOT | 9.54 M | 27.45 M | 5,726 | 4.41 M |
| AsyncPeerPlugin | V13 unwind | 16.15 M | 22.68 M | 138,253 | 5.91 M |
| AsyncPeerPlugin | V12 typed | 16.35 M | 22.53 M | 135,090 | 5.66 M |
| AsyncPeerPlugin | Sync fast frame | 17.20 M | 23.31 M | 137,328 | 6.09 M |
| AsyncPeerPlugin | Sync all frames | 16.81 M | 23.30 M | 140,385 | 6.10 M |
| AsyncPeerPlugin | Whole AOT | 3.27 M | 9.77 M | 2,398 | 1.57 M |

The one-level cap completes about 84 calls in place per expansion
on each independent plugin. That is below 1% of the measured
misses. The all-frame arm retired 1.60 million more instructions
than the V13 unwind control on OptionsPlugin and 0.63 million
more on AsyncPeerPlugin. In the focused guest loop, the V13
unwind arm took 147 ns per iteration and the synchronous arm
274 ns. Both modes share the fixture's typed-entry counters.
The loop uses eight alternating process pairs with three
warmups and nine measurements of 150,000 iterations per process.

Both lazy and eager fixtures matched VM-only for unchanged and
rebound calls, nested re-entry, memory growth, stores before traps,
named backtraces, and successful post-trap calls. Keeping Wasm
exceptions enabled produced zero synchronous calls in either binding
mode. The separate C fixtures passed 1,024 ASan and UBSan cases
covering both VM ingress paths, a temporary call record rewrite,
stack exhaustion, and nesting. An older V12 runner installed zero
V13 entries and reproduced the Foundation reply.

All nine full expansion replies and installed body counts matched
across the V13 timing arms. Candidate process traces showed only
WasmKit. The ten alternate holdout requests agreed with the VM
on replies and all three observed guest backtraces. Both independent
diagnostic replies and subsequent expansions matched within the
same instances. The runner and catalog checksums held across the
timing sweeps.
Independent plugins with the other benchmark jobs stopped.

| Guest | Selected | V13 unwind | V12 typed | Sync fast frame | Sync all frames | VM | JSC | V12 vs V13 unwind | Sync vs V13 unwind | Sync vs V12 | All vs fast frames | Sync / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 11.317 | 12.096 | 11.932 | 12.218 | 12.312 | 25.823 | 1.825 | -1.3% | +0.3% | +2.4% | +0.1% | 6.68× |
| AsyncPeerPlugin | 3.959 | 4.210 | 4.106 | 4.295 | 4.256 | 9.207 | 0.758 | -2.4% | +2.0% | +3.5% | -0.4% | 5.61× |

**Limiting nested synchronous calls to two levels**

The second relink keeps the native body objects and V13 manifest
and changes the helper's thread-local Boolean to a bounded depth.
Its constructor selects a limit of one or two. The internal
typed-call limit and the guest stack checks still apply. All
three mixed timing arms share this relink, including the pure
unwind arm. Three rotating rounds used 180 warmups and 61 timed
expansions. The two-level setting was tested after the first
independent replay revealed that the bridge usually declined.

The nested fixture returned through two live VM boundaries and
declined a further attempt, then reproduced the VM's trap frames
and successful recovery. The standard requests, alternate traps,
and subsequent valid expansions after diagnostics matched with
the two-level setting. The frozen checksums held and trace
checks recorded only WasmKit for the candidate.

Holdouts.

| Guest | Unwind | Cap 1 | Cap 2 | VM | JSC | Cap 2 vs unwind | Cap 2 vs cap 1 | Cap 2 / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.597 | 1.577 | 1.679 | 3.389 | 0.351 | +5.8% | +7.1% | 4.77× |
| Stringify | 1.738 | 1.729 | 1.804 | 2.723 | 0.321 | -0.2% | +5.5% | 5.61× |
| CaseDetection | 16.152 | 16.843 | 17.051 | 39.731 | 2.667 | +4.1% | +1.2% | 6.39× |
| AddBlocker | 1.413 | 1.463 | 1.457 | 3.129 | 0.280 | +3.0% | +0.9% | 5.20× |
| KeyNames | 2.241 | 2.299 | 2.366 | 4.940 | 0.426 | +5.6% | +2.9% | 5.59× |

Independent plugins.

| Guest | Unwind | Cap 1 | Cap 2 | VM | JSC | Cap 2 vs unwind | Cap 2 vs cap 1 | Cap 2 / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 13.007 | 13.783 | 13.427 | 27.845 | 2.002 | +3.5% | +2.2% | 6.70× |
| AsyncPeerPlugin | 4.445 | 4.383 | 4.419 | 9.431 | 0.787 | +0.5% | +0.6% | 5.63× |

Donor controls.

| Guest | Unwind | Cap 1 | Cap 2 | VM | JSC | Cap 2 vs unwind | Cap 2 vs cap 1 | Cap 2 / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 3.059 | 3.130 | 2.946 | 6.587 | 0.673 | -5.1% | -1.7% | 4.38× |
| MMIO | 4.737 | 4.779 | 4.742 | 12.121 | 1.130 | +0.1% | -0.8% | 4.22× |

The bound of two returned 2,993 and 1,708 times per expansion on
OptionsPlugin and AsyncPeerPlugin, up from approximately 84 per
guest at the first cap. CaseDetection rose from 566 to 3,243
in-place returns. The relative-to-unwind changes for the two
independent guests were 3.5% and 0.5% slower. Testing improved
5.1% and MMIO moved by 0.1%. The serial independent comparisons
also left the bridge above the V13 unwind baseline and the
under-2× JSC release gate.

The typed-fallback test worktree passed all 163 WasmKit tests
in 28 suites. Both selected and experimental runners validated
the direct-threaded CoreMark checksums in two pinned runs with
external catalogs disabled. Their medians were 2,475 and
2,398 iterations per second, respectively.

#### Size optimization across the frozen typed archive

Link-bound direct jumps reduced indirect branch misses on OptionsPlugin
while increasing instruction-cache misses. This experiment changes the
density of the existing native code without adding copies or call sites.
It rebuilds the 87 C translation units that supply the 3,638 typed entries
with Clang 21.1.5 `-Os` or `-Oz`. The control keeps the original `-O2`
objects. All three keep the same version-13 manifest, export set,
continuation objects, object order, installed entries, and WasmKit
executable. Synchronous VM fallback is disabled. Each candidate library
is built once from the archived donors.

| Clang option | Rebuilt object text | Linked library text | Catalog library on disk |
| --- | ---: | ---: | ---: |
| `-O2` | 10,681,152 B | 88,113,745 B | 141,858,920 B |
| `-Os` | 10,255,722 B | 87,687,617 B | 141,457,000 B |
| `-Oz` | 10,050,143 B | 87,482,049 B | 141,288,680 B |

The rebuilt object text shrank by 4.0% and 5.9%. For example,
`typed_33128` fell from 2,428 bytes and 568 static instructions to
2,275 bytes and 532 instructions at `-Os`. It still has 46
conditional branches and eight call instructions. At `-Oz` it is
2,309 bytes with 539 instructions and one more conditional branch.
The untouched continuation code accounts for most of the linked text.

The single-CPU replay uses 180 warmups and 61 timed expansions per
process. The two independent plugins, Foundation, and Stringify use
four rotating rounds. The remaining holdouts and donors use three.
All rows are in milliseconds. Percentage changes against `-O2` and
ratios against JSC are medians of the same-round ratios. The selected
continuation catalog is a separate reference.

Five holdouts.

| Guest | Selected | `-O2` | `-Os` | `-Oz` | VM | JSC | `-Os` vs `-O2` | `-Os` / JSC | `-Oz` vs `-O2` | `-Oz` / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.112 | 1.171 | 1.200 | 1.202 | 2.572 | 0.261 | +1.9% | 4.59× | +2.0% | 4.62× |
| Stringify | 1.251 | 1.307 | 1.341 | 1.353 | 2.073 | 0.222 | +2.9% | 6.07× | +2.8% | 6.05× |
| CaseDetection | 11.848 | 12.807 | 13.182 | 13.202 | 32.505 | 2.168 | +3.4% | 6.04× | +3.2% | 6.09× |
| AddBlocker | 1.106 | 1.182 | 1.187 | 1.193 | 2.682 | 0.228 | +0.5% | 5.25× | +0.1% | 5.32× |
| KeyNames | 1.788 | 1.887 | 1.965 | 2.004 | 4.242 | 0.363 | +4.2% | 5.42× | +6.2% | 5.54× |

Independent plugins.

| Guest | Selected | `-O2` | `-Os` | `-Oz` | VM | JSC | `-Os` vs `-O2` | `-Os` / JSC | `-Oz` vs `-O2` | `-Oz` / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 9.570 | 10.323 | 10.394 | 10.565 | 22.665 | 1.591 | +0.9% | 6.53× | +1.8% | 6.64× |
| AsyncPeerPlugin | 3.412 | 3.676 | 3.756 | 3.806 | 8.071 | 0.666 | +1.8% | 5.66× | +3.1% | 5.68× |

Donor controls.

| Guest | Selected | `-O2` | `-Os` | `-Oz` | VM | JSC | `-Os` vs `-O2` | `-Os` / JSC | `-Oz` vs `-O2` | `-Oz` / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.046 | 2.159 | 2.155 | 2.166 | 5.045 | 0.463 | 0.0% | 4.64× | +0.3% | 4.70× |
| MMIO | 3.470 | 3.667 | 3.927 | 3.848 | 9.807 | 0.748 | +8.4% | 5.19× | +6.3% | 5.14× |

The nine workloads matched the full expansion replies and all three
typed variants installed the same number of entries per guest.
The 22 candidate request traces each recorded only WasmKit with
executable lookup disabled. Checksums matched before and after all
four replay groups. Ten alternate requests matched the VM result or
trap, including both bounds traps and the unreachable trap with
their guest frames. Both independent plugins matched diagnostics and
the next expansion within the same instance. The unchanged, rebound,
and nested call fixtures matched eager and lazy results, prior
stores, memory growth, trap frames, and recovery at both size settings.

Both size builds were slower than the matched typed control on all
seven holdouts and independent plugins. The selected continuation
catalog was faster still on those seven workloads. The size variants
remain above the under-2× JSC gate, and the selected catalog stays
in use.

Three OptionsPlugin hardware-counter pairs subtract a one-sample
process from a 201-sample process after 150 identical warmups.
The table reports the median user-mode counts per additional
expansion. The exact-guest whole AOT library is a diagnostic.
All four modes reproduced the same expansion reply.

| Mode | Cycles | Retired instructions | Indirect branch misses | Instruction-cache misses |
| --- | ---: | ---: | ---: | ---: |
| `-O2` | 44.85 M | 63.61 M | 380,905 | 3.94 M |
| `-Os` | 45.42 M | 66.17 M | 378,628 | 3.94 M |
| `-Oz` | 46.59 M | 66.42 M | 370,531 | 4.08 M |
| Whole AOT | 8.52 M | 27.46 M | 5,183 | 0.70 M |

The smaller objects increased retired instructions by 4.0% at
`-Os` and 4.4% at `-Oz`. Instruction-cache misses stayed within
0.1% of the control at `-Os` and increased by 3.7% at `-Oz`.
The experiment shows that reducing the static code footprint at
these compiler settings does not reduce the executed instruction
or instruction-cache cost on this replay.

#### Inlining the private typed call at VM entry

The VM-facing version-13 wrapper initializes a C context, calls the
private typed function, and dispatches the result to the saved guest
continuation or to the original VM fallback. This experiment requests
inlining at that one call site. It exposes depth zero and the wrapper's
existing local context to Clang. The separately callable typed definition
remains available for the same resolved typed edges. The underlying
guest body, function registry, original trap helpers, and lazy bindings
stay fixed.

Clang 21.1.5 builds both arms with `-O2`. The candidate adds a
statement-scoped `clang::always_inline` attribute at 2,860 of
3,638 wrapper calls. The sole selection rule is that the archived
C definition is at most 24 KiB, including its closing syntax.
Neither independent plugin nor any holdout profile contributes to
selection. The two libraries have byte-identical manifests and
matching dynamic exports. Synchronous VM fallback is disabled
in both arms. The candidate library grows from 141,858,920 to
144,545,864 bytes.

In the focused fixture, the public entry for `run` grows from 210 to
516 bytes and loses the direct call to its private `typed_3` function.
It retains the inner typed call and the existing fallback continuations.
In the catalog, `wk_catalog_2_33128_entry` grows from 213 to 2,959
bytes, while `wk_catalog_2_33136_entry` grows from 210 to 607 bytes.
Both lose the call to their own private typed implementation.
This trades a wrapper call for more code at the public entry.

The focused loop invokes the same linked guest `run` on each iteration.
In the zero-fallback arm, the input takes its early return before any
outgoing guest call. The fallback arm enters interpreted code before
returning. The table uses eight alternating process pairs, with nine
samples of 150,000 iterations after three warmups per process.
Times are nanoseconds per iteration.

| Binding and path | Control | Inlined entry | Paired change |
| --- | ---: | ---: | ---: |
| Lazy, zero fallback | 9.28 | 7.75 | -16.6% |
| Eager, zero fallback | 9.31 | 7.63 | -18.4% |
| Lazy, VM fallback | 63.39 | 55.96 | -11.3% |
| Eager, VM fallback | 62.59 | 56.05 | -10.2% |

Each matched macro replay uses one pinned CPU, 180 warmups and 61
timed expansions per process. Foundation, Stringify, and the two
independent guests use four rotating rounds. The other guests use
three. Times are in milliseconds. The percentage and JSC ratio
are medians of the paired round ratios. The selected continuation
catalog is a separate reference.

Five holdouts.

| Guest | Selected | Typed control | Inlined | VM | JSC | Paired change | Inlined / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.127 | 1.183 | 1.169 | 2.560 | 0.268 | -0.5% | 4.37× |
| Stringify | 1.244 | 1.310 | 1.288 | 2.039 | 0.219 | -1.4% | 5.92× |
| CaseDetection | 11.671 | 12.838 | 12.998 | 32.114 | 2.194 | +0.9% | 5.75× |
| AddBlocker | 1.095 | 1.168 | 1.145 | 2.671 | 0.236 | -2.0% | 4.84× |
| KeyNames | 1.819 | 1.933 | 1.834 | 4.216 | 0.361 | -5.3% | 5.09× |

Independent plugins.

| Guest | Selected | Typed control | Inlined | VM | JSC | Paired change | Inlined / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 9.615 | 10.217 | 10.111 | 22.787 | 1.616 | -2.7% | 6.09× |
| AsyncPeerPlugin | 3.394 | 3.669 | 3.546 | 8.089 | 0.667 | -2.9% | 5.30× |

Donor controls.

| Guest | Selected | Typed control | Inlined | VM | JSC | Paired change | Inlined / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.048 | 2.140 | 2.114 | 4.973 | 0.436 | -1.7% | 4.84× |
| MMIO | 3.416 | 3.610 | 3.640 | 9.628 | 0.741 | +1.0% | 4.91× |

All nine workloads matched the full VM and JSC replies. The
installed body count agreed between the typed control and candidate.
The eleven candidate traces each launched only WasmKit with
executable lookup disabled. Both artifacts and the runner matched
their original checksums throughout the timing gate.

All ten alternate holdout requests matched VM replies or traps.
The two bounds traps and one unreachable trap retained their guest
frames. Both independent diagnostic requests and their subsequent
valid expansions matched within the same instance. Eager and lazy
fixtures covered unchanged and rebound callees, nested re-entry,
memory growth, prior guest stores, trap frames, and recovery.

Inlining improved six of the seven holdouts and independent plugins
relative to the matched typed control. CaseDetection was 0.9% slower.
The selected continuation catalog still had a lower process median
on all seven. The candidate remained at 4.37–6.09× JSC across those
workloads, leaving the shipping threshold unmet.

Three OptionsPlugin counter pairs subtract a one-expansion process
from a 201-expansion process after 150 identical warmups. Each
counter run reproduces the same full reply. Whole AOT uses the
prebuilt exact-guest diagnostic.

| Mode | Cycles | Retired instructions | Indirect branch misses | Instruction-cache misses |
| --- | ---: | ---: | ---: | ---: |
| Typed control | 45.55 M | 63.62 M | 369,297 | 3.88 M |
| Inlined entry | 42.98 M | 59.12 M | 391,720 | 3.74 M |
| Whole AOT diagnostic | 8.48 M | 27.47 M | 5,135 | 0.70 M |

Inlining cut retired instructions by 7.1% and instruction-cache
misses by 3.6% in the counter replay. Indirect branch misses
increased by 6.1%. The resulting 59.12 million instructions
and 391,720 indirect misses remain well above the whole-module
diagnostic on the same request.

#### Donor-trained cold placement in the typed catalog

The prior entry-inlining trial reduced retired instructions on
OptionsPlugin, while the inlined wrappers kept their fallback code
within the same native functions. This experiment uses the same
inlined version-13 sources across 87 translation units and changes
where Clang and the linker place profiled code. The existing inlined
library is the control. The profile-use build consumes the donor
counters and groups compiler-marked hot text. The split build uses
the same profile and linker script, with `-fsplit-machine-functions`.
The linker puts split fragments in a separate executable section.
The runner, catalog manifest, export set, and installed entries
stay fixed, with synchronous fallback disabled.

Clang 21.1.5 instrumentation trained from TestingOpt119, MMIOOpt119,
and the control, declarations, and expressions requests on
NodeInventoryLinkOnly62. Each training process used 100 warmups and
100 measured expansions. Every training reply matched the existing
inlined library. The merged profile had at least one nonzero block
counter at 300 of the 3,638 VM-facing wrappers, including 292 of the
2,860 wrappers with forced inlining. The training DSO is separate
from the two frozen libraries used for timing.

A focused early-return loop trained the test entry for `run`.
Its profile-use entry spans 503 bytes. With block splitting, the
entry's hot fragment spans 96 bytes and its cold fragment spans
416 bytes in the separate section. The lazy zero-fallback loop
measured 8.28 ns with the existing inline build, 8.20 ns with
profile use, and 8.32 ns with splitting. These are medians of
eight alternating process rounds of 150,000 iterations per sample.
Each process uses nine samples after three warmups. The lazy
fixture taking the untrained VM fallback was 10.2% slower with
profile use and 7.6% slower with splitting, by paired ratios.

Each pinned macro process uses 180 warmups and 61 timed expansions.
Foundation, Stringify, and the independent guests use four rotating
rounds. The other guests use three. Times are milliseconds. The
percentages and ratios are medians of the same-round ratios. The
selected continuation library is a separate reference.

Five holdouts.

| Guest | Selected | Inlined control | PGO | Cold split | VM | JSC | PGO vs control | PGO / JSC | Split vs control | Split / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.113 | 1.160 | 1.156 | 1.162 | 2.602 | 0.265 | -0.5% | 4.38× | -0.2% | 4.46× |
| Stringify | 1.256 | 1.297 | 1.291 | 1.297 | 2.060 | 0.223 | -0.5% | 5.85× | -0.8% | 5.85× |
| CaseDetection | 11.835 | 12.458 | 12.698 | 12.491 | 32.116 | 2.177 | +2.6% | 5.80× | +0.3% | 5.69× |
| AddBlocker | 1.118 | 1.146 | 1.163 | 1.140 | 2.730 | 0.227 | +1.4% | 5.13× | -0.6% | 5.03× |
| KeyNames | 1.790 | 1.863 | 1.870 | 1.852 | 4.275 | 0.370 | +0.7% | 5.04× | -0.7% | 4.95× |

Independent plugins.

| Guest | Selected | Inlined control | PGO | Cold split | VM | JSC | PGO vs control | PGO / JSC | Split vs control | Split / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 9.715 | 10.811 | 10.933 | 10.782 | 23.128 | 1.615 | +1.0% | 6.51× | -0.7% | 6.44× |
| AsyncPeerPlugin | 3.444 | 3.597 | 3.565 | 3.513 | 8.197 | 0.680 | -0.9% | 5.20× | -1.9% | 5.20× |

Donor controls.

| Guest | Selected | Inlined control | PGO | Cold split | VM | JSC | PGO vs control | PGO / JSC | Split vs control | Split / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.029 | 2.122 | 2.060 | 2.095 | 5.055 | 0.444 | -2.8% | 4.71× | -1.3% | 4.69× |
| MMIO | 3.459 | 3.637 | 3.465 | 3.469 | 9.734 | 0.754 | -4.7% | 4.60× | -4.3% | 4.67× |


The split library has 306 cold fragments totaling 138,592 bytes in
its separate text section. Of those, 286 are from VM-facing wrappers.
The existing inline library is 144,545,864 bytes, the profile-use
library is 144,465,496 bytes, and the split library is 144,494,760
bytes.

A separate diagnostic ran only after both candidate libraries were
frozen. It compared block counters from a one-expansion process
and a 51-expansion process, each after 50 warmups. A wrapper counts
as observed in steady state when at least one of its counters
increases. Coverage counts observed wrappers for which at least one
counter was nonzero during donor training. These are wrapper counts,
not dynamic call counts or fractions of execution time. The
held-out profiles were written separately and never merged into
the training profile.

| Guest | Observed wrappers | With donor counts | Coverage |
| --- | ---: | ---: | ---: |
| Foundation | 175 | 105 | 60.0% |
| Stringify | 268 | 129 | 48.1% |
| CaseDetection | 304 | 79 | 26.0% |
| AddBlocker | 150 | 119 | 79.3% |
| KeyNames | 353 | 79 | 22.4% |
| OptionsPlugin | 366 | 80 | 21.9% |
| AsyncPeerPlugin | 382 | 89 | 23.3% |

Both candidates reproduced all nine full expansion replies and matched
the inlined control's installed entries. The 22 traced candidate
requests each invoked only WasmKit with executable lookup disabled.
Both artifact hashes and the runner hash held across the timing gate.
Ten alternate requests matched the VM, including both bounds traps and
one unreachable trap with guest frames intact. Both independent plugins
matched the diagnostic reply and the next expansion in the same
instance. Eager and lazy fixtures reproduced the original and rebound
calls, nested re-entry, prior stores, memory growth, trap frames, and
recovery.

Cold splitting changed median latency by at most 1.9% on the seven
unseen workloads relative to the inlined control. The independent
guests remained at 6.44× and 5.20× JSC. The selected continuation
catalog retained the lowest process median among the catalog arms on
all seven unseen workloads.

Three OptionsPlugin counter pairs subtract a one-expansion process
from a 201-expansion process with the same 150 warmups. Each mode
reproduces the same reply. The whole-module library is an exact-guest
diagnostic.

| Mode | Cycles | Retired instructions | Indirect branch misses | Instruction-cache misses |
| --- | ---: | ---: | ---: | ---: |
| Inlined control | 43.48 M | 59.15 M | 389,153 | 3.71 M |
| PGO | 42.97 M | 59.43 M | 378,984 | 3.72 M |
| Cold split | 43.04 M | 59.43 M | 377,462 | 3.62 M |
| Whole AOT diagnostic | 8.39 M | 27.45 M | 5,070 | 0.69 M |

Splitting reduced instruction-cache misses by 2.8% relative to the
matched PGO build. Retired instructions and cycles both changed by
less than 0.2% in that comparison. The counter run gives evidence of
a front-end effect at this placement, with median expansion latency
still above the shipping gate.

#### Omitting unobserved records from the donor profile

The cold-placement experiment had donor counts for only 22–23% of
the wrappers exercised by the two independent plugins. The full
instrumentation profile records zero counts for unobserved functions.
This experiment tests what happens when those functions receive
the compiler's default heuristics. It rebuilds the same 87 C
translation units with Clang 21.1.5 `-O2`,
`-fsplit-machine-functions`, and the same linker script. The full
profile arm is the existing cold-split build. The sparse arm uses
`llvm-profdata-21 merge --sparse` on the exact same donor profile.
The earlier inlined library has no profile. The machine code still
comes from the same donor sources and the runner binds the same
manifest and exported entries.

Filtering leaves 412 of the 7,363 instrumentation records, including
all 300 observed VM-facing wrappers. Every retained record keeps its
original hash and counters. The profile total remains 88,706,520
counts. No held-out information affects filtering or code generation.

In optimized IR, the full profile marks both
`wk_catalog_2_33128_entry` and its private typed body cold with a
zero entry count. Neither annotation is present with the sparse
profile. The wrapper is 2,905 bytes in the full-profile build and
2,959 bytes in both the sparse and unprofiled builds. The latter two
have the same 643 instruction mnemonics in wrapper disassembly.
The trained `wk_catalog_2_33136_entry` retains its 4,664,541
entry count and the same 197-byte hot fragment in both profile
builds. Among 3,338 wrappers with no training counts, 2,917 have
the same public entry size as the unprofiled control in the
sparse build, compared with 258 in the full-profile build.
Both profiled libraries retain 138,592 bytes in the split
text section. The sparse library is 79,968 bytes larger on disk
than the full-profile one.

The focused fixture trains only the early-return entry path. The
two trained builds are within 0.02 ns of each other on the
zero-fallback path. When the request takes the untrained VM
fallback, the lazy medians are 56.44 ns for the unprofiled
control, 59.32 ns for the full profile, and 58.31 ns for the
sparse profile. These use eight alternating rounds of nine
150,000-iteration samples with three warmups per process.

Each matched macro process uses 180 warmups and 61 timed expansions
on one pinned CPU. Foundation, Stringify, and both independent guests
use four rotating rounds. The rest use three. Times are milliseconds.
Percentage changes and ratios are medians of within-round ratios.
The selected continuation catalog remains a separate reference.

Five holdouts.

| Guest | Selected | Inlined control | Full | Sparse | VM | JSC | Sparse vs inlined | Sparse vs full | Sparse / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.123 | 1.157 | 1.173 | 1.155 | 2.584 | 0.263 | +0.1% | -1.0% | 4.39× |
| Stringify | 1.253 | 1.303 | 1.300 | 1.292 | 2.065 | 0.226 | -0.3% | +0.4% | 5.66× |
| CaseDetection | 11.749 | 12.658 | 12.430 | 12.333 | 32.351 | 2.173 | -2.5% | -0.4% | 5.68× |
| AddBlocker | 1.116 | 1.160 | 1.154 | 1.146 | 2.654 | 0.231 | -0.7% | -0.7% | 4.97× |
| KeyNames | 1.795 | 1.859 | 1.829 | 1.831 | 4.241 | 0.356 | -1.4% | 0.0% | 5.13× |

Independent plugins.

| Guest | Selected | Inlined control | Full | Sparse | VM | JSC | Sparse vs inlined | Sparse vs full | Sparse / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 9.605 | 9.938 | 10.050 | 10.612 | 22.490 | 1.590 | +3.1% | +4.5% | 6.67× |
| AsyncPeerPlugin | 3.423 | 3.559 | 3.541 | 3.524 | 8.089 | 0.673 | -1.2% | -0.5% | 5.21× |

Donor controls.

| Guest | Selected | Inlined control | Full | Sparse | VM | JSC | Sparse vs inlined | Sparse vs full | Sparse / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.031 | 2.102 | 2.100 | 2.073 | 5.083 | 0.450 | -0.9% | -0.9% | 4.63× |
| MMIO | 3.400 | 3.627 | 3.504 | 3.601 | 9.685 | 0.765 | +0.8% | +2.8% | 4.64× |

The sparse library matched full VM and JSC replies on all nine
workloads and kept the same installed counts as the full profile
and inlined arms. All eleven traced candidate requests launched
only WasmKit with executable lookup disabled. The runner and
catalog hashes held across all replay groups.

The ten alternate requests reproduced replies, two bounds traps,
and one unreachable trap with matching guest frames. The two
independent instances reproduced diagnostics and their subsequent
successful expansions. The eager and lazy fixtures also matched
rebound calls, memory growth, effects before traps, and recovery.

Treating unobserved functions as unprofiled restored their usual
code size in most cases. It did not produce a consistent latency
gain. OptionsPlugin was 4.5% slower than the full-profile build,
while AsyncPeerPlugin was 0.5% faster. The sparse build remained
between 4.39× and 6.67× JSC on the seven unseen guests. The selected
continuation catalog had the lowest process median among the
catalog arms on all seven.

Three OptionsPlugin hardware-counter pairs subtract a one-expansion
process from a 201-expansion process after the same 150 warmups.
Every mode reproduced the same reply. Whole AOT is an exact-guest
diagnostic.

| Mode | Cycles | Retired instructions | Indirect branch misses | Instruction-cache misses |
| --- | ---: | ---: | ---: | ---: |
| Inlined control | 43.19 M | 59.13 M | 390,997 | 3.81 M |
| Full profile | 42.79 M | 59.43 M | 386,824 | 3.67 M |
| Sparse profile | 43.36 M | 59.12 M | 367,426 | 3.74 M |
| Whole AOT diagnostic | 8.40 M | 27.46 M | 5,316 | 0.70 M |

The sparse build recorded 5.0% fewer indirect branch misses and
0.5% fewer retired instructions than the full-profile build.
Instruction-cache misses rose by 2.0% and cycles by 1.3%. This
replay shows no reduction in total execution cost from dropping
the zero-count records.

#### Broader donor training and exact-request profile diagnostics

The previous sparse profile left most typed entries from the two
independent guests unobserved during training. This experiment
adds 14 requests from the existing donor families to the original
profile. They cover size-optimized Testing and MMIO and the control,
declarations, and expressions requests on four more NodeInventory
builds: raw Swift 6.0 and 6.2, and Swift 6.0 postprocessed with
Binaryen 109 and 119. Each added replay used 100 warmups and 100
measured expansions. The instrumented replies matched the unprofiled control.
The expanded profile excludes zero-count records.

The expanded donor profile trains one frozen library. Two separate
diagnostic libraries use exact OptionsPlugin or AsyncPeerPlugin
request profiles recorded earlier with 50 warmups and 51 measured
expansions. No holdout counters enter the expanded donor profile.
All three builds compile the same generated C translation units with
the same Clang 21.1.5 `-O2`, sparse profile use, cold block splitting,
and linker section mapping. They share the original manifest,
exports, runner, and installed body counts. The diagnostic libraries
recompile the same donor catalog with workload-specific counts.
The whole AOT controls instead compile the exact guest modules.

The expanded profile has 1,372 nonzero records, including 974
VM-facing wrappers. The earlier sparse profile has 412 records
and 300 such wrappers. The steady-state audit uses the previous
one-versus-51 expansion block-counter difference. The table counts distinct public entries whose counters increased.

| Guest | Wrappers exercised | Previous donor coverage | Expanded donor coverage |
| --- | ---: | ---: | ---: |
| Foundation | 175 | 105 | 138 (78.9%) |
| Stringify | 268 | 129 | 185 (69.0%) |
| CaseDetection | 304 | 79 | 231 (76.0%) |
| AddBlocker | 150 | 119 | 119 (79.3%) |
| KeyNames | 353 | 79 | 181 (51.3%) |
| OptionsPlugin | 366 | 80 | 193 (52.7%) |
| AsyncPeerPlugin | 382 | 89 | 201 (52.6%) |

Both exact-request profiles cover every wrapper seen in the
corresponding steady-state audit. This isolates profile coverage
from code coverage: the profiles can tune already-installed bodies
and the linker still selects the same bodies and edges.

Even the expanded donor profile never observes
`wk_catalog_2_33128_entry`, a hot wrapper in both independent
guests. The donor build keeps its 2,959-byte entry intact. Both
exact-request profiles drive the compiler to place 563 bytes in
the hot entry and about 2.1 KiB in a separate cold fragment.
The expanded catalog library is 145,194,104 bytes, with 1,168
split fragments including 938 public entry fragments.

The pinned replays use 180 warmups and 61 timed expansions per
process. Foundation, Stringify, and both independent workloads
use four rotating rounds. The rest use three. Times are milliseconds
and the percentage changes and JSC ratios use within-round ratios.

Five holdouts.

| Guest | Selected | Inlined | Prior donor | Expanded donor | VM | JSC | Expanded vs prior | Expanded / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1.146 | 1.149 | 1.154 | 1.137 | 2.601 | 0.271 | -0.9% | 4.19× |
| Stringify | 1.251 | 1.303 | 1.290 | 1.288 | 2.056 | 0.220 | 0.0% | 5.84× |
| CaseDetection | 11.791 | 12.516 | 12.497 | 12.155 | 32.096 | 2.164 | -1.9% | 5.62× |
| AddBlocker | 1.106 | 1.166 | 1.153 | 1.138 | 2.669 | 0.231 | -1.2% | 4.97× |
| KeyNames | 1.773 | 1.858 | 1.833 | 1.836 | 4.320 | 0.371 | +0.1% | 4.86× |

Independent plugins and exact-request diagnostics.

| Guest | Selected | Inlined | Prior donor | Expanded donor | Exact-request profile | Whole AOT | VM | JSC | Expanded vs prior | Exact vs expanded | Expanded / JSC | Exact / JSC | Whole / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 9.779 | 10.140 | 10.978 | 9.885 | 9.388 | 2.070 | 23.381 | 1.605 | -4.9% | -5.6% | 6.17× | 5.81× | 1.28× |
| AsyncPeerPlugin | 3.422 | 3.586 | 3.538 | 3.483 | 3.378 | 0.776 | 8.194 | 0.663 | -1.6% | -2.8% | 5.23× | 5.09× | 1.17× |

Donor controls.

| Guest | Selected | Inlined | Prior donor | Expanded donor | VM | JSC | Expanded vs prior | Expanded / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 2.029 | 2.079 | 2.057 | 2.079 | 4.997 | 0.434 | +0.6% | 4.78× |
| MMIO | 3.441 | 3.638 | 3.544 | 3.497 | 9.634 | 0.756 | -0.6% | 4.66× |

The expanded library matched the full VM and JSC replies and
used the same installed body counts as the earlier catalog arms
with the typed ABI. Eleven traced expanded-profile requests each
launched only WasmKit with executable lookup disabled. Each
independent guest also matched both diagnostic builds. Library,
manifest, profile, and runner hashes held during the gate.

The ten alternate holdout requests reproduced replies and trap
kinds. All three trapping requests retained their guest frames.
Both independent plugins matched the diagnostic reply and the
following valid expansion within the same instance, including
when using their own profile diagnostic.

Broader training improved the independent replays by 4.9% and
1.6% against the prior sparse profile. Exact-request profiles
improved them another 5.6% and 2.8%, leaving median latency at
5.81× and 5.09× JSC. Whole-module AOT on the same inputs reached
1.28× and 1.17× JSC. This exact-profile comparison bounds the
improvement observed from this compiler and layout treatment
on an unchanged mixed call graph. It leaves the larger
whole-module performance gap to be explained by other work.

Three OptionsPlugin counter pairs subtract a one-expansion process
from a 201-expansion process after 150 matching warmups. Every mode
reproduced the same full reply.

| Mode | Cycles | Retired instructions | Indirect branch misses | Instruction-cache misses |
| --- | ---: | ---: | ---: | ---: |
| Prior donor | 41.83 M | 59.11 M | 372,953 | 3.66 M |
| Expanded donor | 42.79 M | 58.51 M | 388,892 | 3.65 M |
| Exact-request profile | 39.92 M | 56.85 M | 369,431 | 3.15 M |
| Whole AOT diagnostic | 8.36 M | 27.46 M | 5,106 | 0.69 M |

In this separate counter sweep, the expanded donor library retired
1.0% fewer instructions than the prior library while cycles rose
2.3%. Exact-request training reduced cycles by 6.7% and instruction-cache
misses by 13.6% against expanded donor training. Whole AOT still
took roughly one fifth as many cycles as the exact-profile mixed
library.

## Release audit after 30 goal turns

This gate uses the current checkout's unmodified SwiftPM release CLI
built with `swift build -c release --jobs 6 --product wasmkit-cli`
and the selected version-11 continuation catalog from the 48-body
expansion. The same 15,352-entry manifest and 128,430,928-byte native
library serve every request. Their SHA-256 digests match the original
frozen digests.

- `catalog.wkcat` SHA-256 `22cd0a6901136fa45c5b512e69dba8d5714c0a4dcb3cca5bb2476e7fa677b79a`
- `catalog.so` SHA-256 `e31b46ba07c3a1375243c600f73d624ef1c47365b684eb43061038278c68df65`

The five tuning workloads informed the catalog's selection while
using donor code. OptionsPlugin and AsyncPeerPlugin are the
independent transfer tests. Testing and MMIO are donor controls.
The gate pins all runs to CPU 2. It uses the checked-in
`compare-continuation.py --held-out --check-replies --lazy-catalog
--max-jsc-ratio 2` for each guest. The independent plugins use
five alternating rounds of 240 warmups and 101 samples. The other
workloads use three alternating rounds of 180 warmups and 61
samples. Latencies are medians of the per-process medians, and
the gate divides those medians by the corresponding JSC median.

**Independent transfer**

| Guest | Native entries | Frozen (ms) | VM (ms) | JSC (ms) | VM / frozen | Frozen / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| OptionsPlugin | 1287 | 12.762 | 25.102 | 1.681 | 1.97× | 7.59× |
| AsyncPeerPlugin | 1291 | 4.540 | 9.021 | 0.730 | 1.99× | 6.22× |

**Tuning workloads**

| Guest | Native entries | Frozen (ms) | VM (ms) | JSC (ms) | VM / frozen | Frozen / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Foundation | 1071 | 1.582 | 2.618 | 0.298 | 1.66× | 5.31× |
| Stringify | 1049 | 1.321 | 2.062 | 0.223 | 1.56× | 5.93× |
| CaseDetection | 1190 | 14.353 | 32.338 | 2.122 | 2.25× | 6.76× |
| AddBlocker | 1476 | 1.330 | 2.676 | 0.229 | 2.01× | 5.81× |
| KeyNames | 1142 | 2.132 | 4.308 | 0.356 | 2.02× | 5.98× |

**Donor controls**

| Guest | Native entries | Frozen (ms) | VM (ms) | JSC (ms) | VM / frozen | Frozen / JSC |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Testing | 1377 | 2.399 | 5.075 | 0.446 | 2.12× | 5.38× |
| MMIO | 1478 | 4.414 | 9.805 | 0.765 | 2.22× | 5.77× |

The strict under-2× gate failed on all nine workloads. The frozen
catalog accelerated both independently built plugins by about
2× compared with the same release engine's VM. It still took
7.59× and 6.22× JSC's median expansion time. The earlier exact
whole-module AOT diagnostics reached 1.28× and 1.17× JSC on these
requests, with separate artifacts compiled from each exact guest.

The full replies matched across the frozen catalog, VM, and JSC
for all nine standard requests. Each traced catalog replay
recorded only the release CLI with executable lookup disabled.
The timed and reply gate processes used a search path containing
only the affinity and size utilities. The catalog, runner,
JSC shell, and replay inputs retained their digests.

Ten alternate requests reproduced replies or trap kinds on the
release CLI. Both bounds traps and the unreachable trap kept
the same ordered guest frames. The release CLI also reproduced
the independent diagnostics. The separate recovery harness
verified the matching valid response after each diagnostic in
the same instance using that same frozen catalog. Presenting
the experimental v13 catalog to the release CLI produced zero
native entries and the full VM reply on OptionsPlugin.

The current checkout passed all 19 `MixedAOTCallTests` in a
fresh `swift test --jobs 6 --filter MixedAOTCallTests` build.
That suite exercises full-key matching, renumbered dependencies,
instance-local globals, memory accesses, trap paths, and
continuation calls. Lean 4.19.0 also checked
[the mixed-tier model](../../Documentation/Proofs/MixedTierCalls.lean).

The fresh debug test build overlapped the start of the timed
gate on separate cores. The goal's 30-turn stopping condition
ends the work with the portable performance target unmet. No
release artifact was published.

The same release CLI and catalog repeated the independent gate
with the compiler idle, using three rounds of 180 warmups and
61 measurements. OptionsPlugin took 11.470 ms versus 23.128 ms
in the VM and 1.559 ms in JSC. AsyncPeerPlugin took 4.053 ms
versus 8.195 ms in the VM and 0.661 ms in JSC. The catalog was
2.02× as fast as the VM on each. Both still failed the strict
gate at 7.35× and 6.13× JSC, respectively. The repeat checked
the same full replies, positive native entry counts, and
unchanged input and binary digests.

## One accelerator for unseen plugins

One library took all 20 measured plugins below 2× JSC's median expansion
time, at 1.23× to 1.87×. It is the typed, linked-record design described
in the README, not the continuation catalog above. Its SHA-256 is
`65fcdc85397b63c827f4b4fdeacfeecce6107c1dbffbdd5cdd99ebe30c0fd00b`. All its
code comes from the two donor plugins in `Fixtures/AcceleratorDonor`,
built with Swift 6.1, 6.2.0 and 6.2.3 and the 2024-07-08 and 2024-09-25
snapshots, and with swift-syntax 601.0.1 to 604.0.0 and two 2024 commits.

Each median is over three rounds of 400 warmups and 61 expansions, with
the engine order rotated and the process pinned to one x86-64 core. VM,
JSC and accelerator gave the same reply for every plugin.

**Built after the library was frozen**

| Plugin | Swift | swift-syntax | Accelerator (ms) | VM (ms) | JSC (ms) | Accelerator / JSC |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| DependencyClient | 6.1 | 601.0.1 | 1.572 | 17.056 | 1.172 | 1.34× |
| DependencyClient | 6.2.3 | 603.0.2 | 1.580 | 16.914 | 1.245 | 1.27× |
| Perceptible | 6.2.3 | 604.0.0 | 1.966 | 22.933 | 1.582 | 1.24× |
| Perceptible | 6.1 | 601.0.1 | 2.445 | 27.444 | 1.889 | 1.29× |
| NewType | 6.2.0 | 602.0.0 | 0.355 | 3.507 | 0.271 | 1.31× |
| DictionaryStorage | 6.1 | 601.0.1 | 0.125 | 0.786 | 0.067 | 1.87× |
| DictionaryStorage | 6.2.3 | 602.0.0 | 0.200 | 1.750 | 0.146 | 1.37× |

`DependencyClient`, `Perceptible` and `CasePathable` are the published
macros of swift-dependencies, swift-perception and swift-case-paths. The
rest are swift-syntax examples.

**Seen during development, never used as donors**

| Plugin | Swift | swift-syntax | Accelerator (ms) | VM (ms) | JSC (ms) | Accelerator / JSC |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| MetaEnum | 6.2.3 | 602.0.0 | 1.031 | 10.804 | 0.731 | 1.41× |
| Observable | 6.2.0 | 602.0.0 | 1.460 | 16.929 | 1.184 | 1.23× |
| CustomCodable | 6.1 | 601.0.1 | 0.374 | 3.587 | 0.274 | 1.37× |
| CustomCodable | 6.2.0 | 602.0.0 | 0.325 | 3.095 | 0.245 | 1.33× |
| CasePathable | 6.2.3 | 602.0.0 | 5.076 | 58.975 | 3.966 | 1.28× |
| CasePathable | 6.2.3 | 603.0.2 | 5.160 | 59.054 | 4.050 | 1.27× |

| Plugin | Accelerator (ms) | VM (ms) | JSC (ms) | Accelerator / JSC |
| --- | ---: | ---: | ---: | ---: |
| Foundation | 0.326 | 2.535 | 0.199 | 1.64× |
| Stringify | 0.250 | 1.991 | 0.165 | 1.52× |
| Options | 1.871 | 22.183 | 1.490 | 1.26× |
| AsyncPeer | 0.749 | 7.910 | 0.580 | 1.29× |
| CaseDetection | 2.603 | 31.364 | 2.089 | 1.25× |
| KeyNames | 0.415 | 4.149 | 0.318 | 1.30× |
| AddBlocker | 0.292 | 2.672 | 0.191 | 1.53× |

Foundation and Stringify steered the choice of donors, and CustomCodable
exposed the two problems below, so these two tables are weaker evidence
than the first one.

- A function's address is a table index. Below 256 it looked like any
  other constant and became part of the function's identity, so library
  functions such as `BasicFormat.visit` missed. CustomCodable on Swift 6.1
  was at 2.04×. The library now records where its functions hold addresses,
  and the engine retries with that.
- Generated code reloaded the memory's base and size after each store,
  because `ctx` escapes through calls. Keeping them in variables made
  a fully covered plugin about 5% faster and the code 14% smaller.

CasePathable on swift-syntax 603.0.2 was at 3.67× before the library had
donors for that version. Expect a similar loss with other versions that are
not in the donor set.

The first expansion in a new process took about 42 ms for DependencyClient,
and 183 to 205 ms in the VM. Loading the 297 MB library added 23 MB to the peak
resident size.

The WebAssembly specification suite gave the same results through an
accelerator as in the interpreter, with 2,578 functions running natively.
arm64 has not been tested.

CustomCodable on Swift 6.1 and CasePathable overflowed the linker's default
stack, in the VM and in JSC too. They and the seven plugins of the first table were
linked with `-z stack-size=8388608`. The others use the default.

## A 50 MB accelerator

The library above has every function of its donors. One built with
`--size-limit 50` from the 60 donors that are not 2024 snapshots has 11,760
functions in 51.6 MB, or 12.5 MB after `zstd -19`, against 297 MB and 74 MB.

| | Full | 50 MB |
| --- | ---: | ---: |
| Median of 20 cases, relative to JSC | 1.24× | 1.29× |
| Worst case | 1.44× | 1.46× |
| First expansion of DependencyClient on 603.0.2 | 43 ms | 56 ms |
| Type checking 1,000 uses of swift-mmio's `@RegisterBlock` (JSC 3.18 s) | 3.67 s | 3.63 s |

The cases are the plugins above without Stringify and Foundation, plus two
requests to swift-mmio. None is a donor. Every request carries
the compiler's build configuration, and all engines gave the same replies.
The vendored plugins are from 2024 toolchains, which this library leaves out.
They run at about the speed of the interpreter: Testing took 5.14 ms, and 5.37 ms
in the VM.
The rules below were corrected after looking at some of these plugins, so a new
set of plugins would be stronger evidence.

| Code | Size | Share of size | Share of native time |
| --- | ---: | ---: | ---: |
| SwiftParser | 31.8 MB | 64% | 7% |
| SwiftSyntax | 5.6 MB | 11% | 26% |
| Swift runtime and C library | 4.6 MB | 9% | 31% |
| Plugin messages and JSON | 2.4 MB | 5% | 5% |
| Standard library | 2.4 MB | 5% | 24% |
| The rest of swift-syntax | 2.3 MB | 5% | 7% |
| The donors' own macros | 0.7 MB | 1% | 0% |

These are 3,869 distinct functions, and one copy of each would take 8 MB. The
rest is the same functions as other toolchains, swift-syntax versions,
optimization levels and `wasm-opt` runs compile them. Code that only plugins
optimized twice by `wasm-opt` have takes 15.6 MB.

What runs in training decides how well the library fits. Three mistakes there
showed up as slow plugins or missing coverage:

- The interpreter translates a function before it first runs, so a first
  expansion needs code that takes no measurable time later. Lazy initializers
  and type demangling run once per process. They only show up when each
  request gets a new instance.
- Compilers send 5 KB of build configuration with every request. A library
  trained without it was at 2.71× on swift-mmio.
- Donors linked with the default 64 KiB stack overflowed it. Some requests
  trapped and others never finished, in JSC as well. `build-donors.py` now
  asks for 8 MiB, which leaves the functions' keys unchanged.
