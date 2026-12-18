# WasmKit call setup in Testing and MMIO

The release WasmKit build with native regions enabled was sampled while
replaying the existing macro requests. The diagnostic used Linux x86-64
`ptrace` interrupts at randomized 1–2 ms intervals on the benchmark worker.
For samples inside the warmed internal call handlers, the callee pointer came
from the original call operand before its native register load and from the
callee register thereafter. The frame initializer size came from that callee's
compiled instruction sequence. Function indices were resolved against the
shipped guest modules.

These samples describe where execution spends time inside the call handlers.
They are not dynamic call counts. The diagnostic run's timings include
sampling overhead.

| Expense sampled in call handlers | Testing | MMIO |
| --- | ---: | ---: |
| Attributed samples | 679 | 983 |
| Empty frame initialization image | 21% | 32% |
| Frame initialization image of at most 32 bytes | 68% | 75% |
| Callee is `swift_release` | 5% | 10% |
| Callee is `swift_retain` | 4% | 8% |

The most sampled callee in both modules is `swift_release`. Its ten-byte
guest body forwards its argument to `swift_nonatomic_release` and returns.
The existing call-site native region covers calls into the latter function.
A call into the forwarding wrapper still sets up a WasmKit frame. The wrapper
is the next candidate for applying the existing native region from the
original caller. Both original stack limits and the slow-path call frames
matter for this shape.

The size distribution also supports testing fixed frame-initialization paths
across all compiled callees. At most 32 bytes covers about two thirds of the
Testing call-handler samples and three quarters of MMIO's.

## Guest body coverage

A second diagnostic ranked guest bodies using the same randomized worker
sampling. It attributed samples in direct-threaded handlers that keep the VM
frame pointer in its original register and make no native calls. A separate
run checked the ranking. The holdout attributed 2,843 of 3,779 samples in
Testing and 5,891 of 8,303 in MMIO. Call setup, native helpers, and other
handlers are outside the attributed set.

| Top WasmKit guest functions from the first run | Testing share of attributed holdout | MMIO share of attributed holdout |
| --- | ---: | ---: |
| 8 | 21% | 24% |
| 32 | 40% | 51% |
| 128 | 70% | 83% |
| 256 | 83% | 92% |
| All ranked functions (511 Testing, 504 MMIO) | 92% | 97% |

Testing's top three bodies were `dlmalloc`, `dlfree`, and
`Lexer.Cursor.nextToken`. MMIO's were `swift_nonatomic_release`,
`swift_retain`, and `String.init(unsafeUninitializedCapacity:initializingUTF8With:)`.
The 128 highest-ranked function bodies total roughly 196 kB of guest bytecode
in Testing and 207 kB in MMIO. The coverage numbers include every eligible
sample inside each function, so they are upper bounds for optimizing a subset
of a function's paths.

At the measured roughly 11–14× gap to JSC, reaching 2× requires eliminating
roughly 82–86% of baseline end-to-end latency. Even removing all work in the
attributed samples would leave a substantial gap. Use the profile to choose
initial regions, and measure the surrounding calls, dispatch, and runtime
work as throughput improves. A small catalog of handwritten hot paths cannot
cover enough of the execution on these workloads.

## Repeated memory operations

A separate replay inspected the lowered instruction stream around sampled
memory handlers. It kept samples whose live program counter still identified
the active opcode, then read the adjacent operands. These are sample counts
for candidate entries, including overlapping windows.

| Adjacent operations | Testing, usable common base / total | MMIO, usable common base / total |
| --- | ---: | ---: |
| Two 32-bit stores | 76 / 84 | 147 / 169 |
| Two 32-bit loads | 36 / 41 | 84 / 95 |

A usable common base means both accesses use the same input slot. For loads,
the first result must also leave that slot intact. The original motif sweep
found adjacent stores in 49 Testing and 52 MMIO guest functions, making this
shape a candidate for a reusable memory region. A region can check the larger
offset once on success. If that check fails, execution needs to attempt the
first access in order, since it may succeed before the second traps.

In the first paired release sweep, the shared-bounds implementation reduced
median Testing expansion from 6.994 to 6.509 ms and MMIO from 14.506 to
13.552 ms. Each median combines two processes with 1,200 warmups and 101
timed expansions. Other builds were active, and MMIO's two baseline
processes differed by 8%. Treat these gains as preliminary.

`rank-regions.py` ranks candidate opcode sequences from diagnostic CSV rows
of `space-separated motif,function_index,count`. Input must count every
prefix of length two or greater at each observed start. The script removes
prefix nesting and credits a longer template only for dispatches that an
already selected shorter one would leave. Each workload has equal weight.
The score applies only to sampled starts with eligible sequences. It does
not predict suite latency or resolve overlaps between different entry sites.

On the Testing and MMIO samples, the highest marginal candidates were
store/store, load/load, load/copyStack2, copyStack2/copyStack2, and a third
adjacent store. This favors measuring the shared-bounds pairs together with
longer generated sequences, then checking how often each actually executes.

A separate replay checked the expanded 25-pattern catalog before adding
branch patterns. It matched 312 of 379 eligible Testing entries (82%) and
1,364 of 1,609 MMIO entries (85%). The six-pattern catalog matched 153
(40%) and 618 (38%) respectively. This measures match coverage at sampled
entries, before removing overlaps, and does not imply a latency reduction.

A branch-aware pass also found that the lowered load, immediate add, and
signed greater-than branch recurred in `swift_retain` in both guests.
A generated region can end at that branch and use the original branch
instruction's relative offset. The same region must still dispatch a
memory trap before executing either subsequent instruction.

The six-template generated catalog passed all 141 WasmKit tests on its
isolated baseline. In the paired release comparison, Testing moved from
6.723 to 6.310 ms (6.2%) and MMIO from 12.990 to 12.352 ms (4.9%).
Each median combines two warm processes. The comparison excludes the
newer forwarding and shared-bounds changes in both builds, so these
reductions cannot be added to the shared-bounds result.

## Combined baseline against JSC

The release build with forwarding and shared-bounds pairs passed 141 WasmKit
tests. Two separate sweeps alternated WasmKit and JSC, with five fresh
processes per engine and case in each sweep.

| Case | Sweep | WasmKit (ms) | JSC (ms) | Ratio |
| --- | ---: | ---: | ---: | ---: |
| Testing | 1 | 7.643 | 0.511 | 14.96× |
| Testing | 2 | 7.788 | 0.533 | 14.61× |
| MMIO | 1 | 14.751 | 1.017 | 14.51× |
| MMIO | 2 | 13.451 | 0.956 | 14.08× |

Concurrent compiler activity can explain some run-to-run variability.
The matched ratios give the baseline for evaluating the additional
generated catalog, which this build does not contain.

The same combined release binary was also run with the native region catalog
toggled. Two off/on pairs moved Testing from 6.753 to 6.939 ms and MMIO
from 12.841 to 13.019 ms. In a separate `perf stat` replay, enabling regions
increased retired user instructions by 3.5% in Testing and 3.9% in MMIO.
User cycles changed by less than 0.4% in both cases. The counter window
includes startup, 1,200 warm expansions, and 101 timed expansions, so it
does not isolate hot handlers or identify the responsible region.

CoreMark validated in all four runs. Median throughput was 2,042 with
regions off and 2,019 with them on (1.1% lower).

A separate on/off cycle profile attributed stripped sample PCs against a
relinked binary with byte-identical native text. These are shares of all
sampled user cycles per replay.

| Handlers | Testing off → on | MMIO off → on |
| --- | ---: | ---: |
| Plain i32 loads and stores plus shared-bounds pairs | 10.06% → 8.52% | 11.44% → 9.96% |
| Internal one-copy call | 5.67% → 4.19% | 7.28% → 5.07% |
| Native masked-update call | 0% → 0.83% | 0% → 1.87% |
| Slow internal call | 0.03% → 0.48% | 0.03% → 1.67% |

The memory-handler group shrank in both cases, while MMIO spent more
cycles in call handlers when the native call and slow fallback are
included. The measurements are sampled shares, not dynamic invocation
counts. The large increase in slow internal call samples motivates
returning to the existing small-frame entry when a native guard fails.

An isolated exact-copy experiment handled frame images of up to four
slots with fixed-size copies. In a paired release sweep against the same
source baseline, Testing moved from 7.248 to 7.215 ms and MMIO from 13.092
to 13.619 ms. Each median combines two warm processes. The experiment
did not improve both cases and remains outside the main branch.

Adding the six generated templates to the forwarding and shared-bounds
build passed all 142 WasmKit tests. Across four warm process runs per
variant, Testing moved from 6.938 to 6.926 ms and MMIO from 12.969 to
12.830 ms. This is about 0.2% and 1.1%, respectively, much smaller than
the isolated comparison against the earlier baseline. Keep the integrated
experiment available as `b68a608e`; it does not establish a repeatable
suite-wide gain.

Routing failed native guards to the existing small-frame entry passed all
141 WasmKit tests. In a two-pair release sweep, Testing moved from 6.879
to 6.776 ms and MMIO from 13.801 to 13.747 ms. These small differences are
within the variation between process runs.

A separate release build passed `-fomit-frame-pointer` through Swift's
Clang importer. Although the flag changed a standalone C importer probe,
the release binary's `wasmkit_tc_i32LoadMemory32` still executed the same
frame-pointer setup and teardown. The release comparison therefore did
not isolate frame-pointer omission in the hot handler.

The expanded catalog, including conditional-branch endings, passed 141
tests on the isolated baseline. Against the six-template build it moved
Testing from 5.179 to 4.914 ms and MMIO from 9.661 to 9.168 ms, about
5.1% in each case. Each median combines two warm processes. This isolates
catalog breadth in those builds. The comparison does not include the
newer shared-bounds and native fallback changes.

## Longer lowered sequences

Two randomized sampling runs decoded successors using VM opcode layout widths
and stopped at the first control instruction or at eight instructions.
The replay used the earlier symbolized WasmKit release with native regions
enabled. The results count decoded entry samples, including entries that
already execute a native region. They describe sequence availability at
sampled sites and omit handlers whose program counter could not be recovered.

| Case | Decoded starts, first / holdout | At least 4 instructions, first / holdout | At least 8 instructions, first / holdout |
| --- | ---: | ---: | ---: |
| Testing | 1,944 / 1,951 | 43.3% / 42.6% | 19.0% / 18.2% |
| MMIO | 4,147 / 4,113 | 34.3% / 33.9% | 10.9% / 11.0% |

A replay against the holdout matched 304 Testing starts and 645 MMIO starts
with the 31 generated templates. Adding the 32 most frequently sampled
four-instruction prefixes from the first run increased those counts to 345
and 789. The ranking gives each workload equal weight. These counts give
one credit per sampled start and precede overlap removal and operand checks.

Both profiles contain longer runs, including a mixed-width store sequence
in Testing and accumulator sequences in MMIO. The replay suggests that
adding more exact four-opcode patterns yields limited additional coverage.
A useful next experiment is to match instruction families or operand
relationships across a longer region and measure dispatches and slot
traffic inside that region.

## Indirect branch prediction

On AMD Ryzen 9 5900HX, I collected two user-mode counter replays per engine
and case. WasmKit used the expanded catalog enabled in the isolated release
build. JSC used default tiering with 3,000 timed requests to leave a longer
steady-state window. Both warmed up with 1,200 expansions. The table covers
the last five complete 100 ms intervals in each process, dropping the final
partial interval. The branch counters include all user code in the process.

| Case | Engine | Retired branches that were indirect | Retired branches that missed | Misses attributed to indirect branches |
| --- | --- | ---: | ---: | ---: |
| Testing | WasmKit | 38.0% | 14.2–14.3% | 98.3–98.7% |
| Testing | JSC | 1.6% | 2.4–2.5% | 13.6–13.7% |
| MMIO | WasmKit | 36.6–36.7% | 9.5% | 98.7% |
| MMIO | JSC | 1.2% | 1.3–1.4% | 21.1% |

The AMD events were `ex_ret_ind_brch_instr` and `ex_ret_brn_ind_misp`,
alongside the generic branch and branch-miss counters. The counters cannot
identify individual dispatch sites or assign cycles to each miss. They show
why reducing unpredictably targeted dispatches is worth testing separately
from memory checks and VM-slot forwarding.

## Expanded catalog with shared bounds

The combined release build with 31 generated templates and shared-bounds
pairs passed 142 WasmKit tests. Two independent sweeps used the same
five-process-per-engine schedule as the earlier baseline.

| Case | Sweep | WasmKit (ms) | JSC (ms) | Ratio |
| --- | ---: | ---: | ---: | ---: |
| Testing | 1 | 7.250 | 0.493 | 14.71× |
| Testing | 2 | 6.947 | 0.505 | 13.75× |
| MMIO | 1 | 13.379 | 0.976 | 13.71× |
| MMIO | 2 | 12.931 | 0.947 | 13.66× |

CoreMark validated all four runs. The smaller and expanded catalogs had
median throughputs of 2,109 and 2,095 respectively. The macro sweeps ran
while other release builds were active on separate CPU affinities.

A separate alternating comparison with the six-template build measured
6.969 → 6.814 ms in Testing (2.2% lower) and 13.242 → 12.825 ms in MMIO
(3.2% lower). Each value combines two warm processes pinned to CPU 2.

## Mixed-width store run experiment

One experimental handler decoded a compact descriptor for consecutive
same-base 8-, 16-, and 32-bit stores. It checked the largest end offset once
and looped through the writes in guest order. The release smoke test passed
with the handler enabled and disabled, including unaligned stores, a trap
on the first store, and a trap after three successful stores.

In four alternating process runs per variant, Testing moved from 6.885 to
6.997 ms and MMIO from 12.922 to 13.183 ms. The descriptor loop increased
the medians by 1.6% and 2.0% respectively. The source remains in the
experimental worktree.

## Longer common-base i32 store regions

A separate experiment extended the two-store shared bounds check to
three- and four-store runs of the same width. Unlike the mixed-width
descriptor, these handlers used fixed-size native straight-line bodies.
All 142 WasmKit tests passed, including a fourth-store trap that leaves
the first three writes visible.

Across four alternating process runs per variant, the Testing median rose
from 7.529 to 7.692 ms and the MMIO median moved from 13.170 to 13.196 ms.
This experiment remains outside the main branch.

## Partitioned dispatch sites

An experimental build emitted eight copies of each of 16 hot handlers.
At translation time, a hash of the next handler address picked the copy.
Each copy had its own indirect dispatch instruction. Object disassembly
confirmed distinct dispatch addresses for all eight copies of the i32
load. A release smoke test passed with partitioning enabled and disabled.

Two alternating processes per mode used the same binary and enabled the
same native region catalog. With partitioning enabled, Testing moved
from 6.770 to 6.970 ms and MMIO from 12.652 to 12.994 ms. Across whole
replays, retired instructions rose by less than 0.2% in both cases.
Indirect branch misses fell 0.7% in Testing and rose 1.1% in MMIO.

This successor-address partition did not improve throughput. The
counter window includes startup and 1,200 warmup expansions. The
measurement does not isolate the cost of predictor aliasing or the
instruction-cache footprint of the extra handler copies.

## Folding a callee prologue into its call

In a fresh attributed sample of fast internal calls, the original callee
entry was `i32GlobalSubSet` at 123 of 441 Testing samples and 243 of 1,308
MMIO samples. A specialization entered the original small frame, executed
that first global update, and dispatched to the subsequent instruction.
The release smoke test checked that linked and ordinary calls updated the
global once per invocation.

In four alternating process runs per variant, Testing moved from 7.064
to 7.010 ms and MMIO from 12.978 to 13.072 ms. The experiment remains
outside the main branch.

## Register forwarding and linked sequence access

For the checked load, immediate add, and signed branch region, assembly
inspection found 33 machine instructions on the taken path and 31 on the
fallthrough path in the generic generated handler. The operand-matched
handler used 27 and 25. It retained the load and sum in registers for the
add and compare while still writing both VM slots. A release smoke test
confirmed the handler was installed and exercised both branches and the
original load trap. Four alternating processes per variant moved median
Testing from 7.043 to 6.969 ms and MMIO from 12.978 to 13.045 ms.

A separate release build put the compiled sequence in a stored optional
so the linked call handler could read it without checking the code-state
tag. The emitted one-copy call handler omitted that compare and branch.
In four alternating processes per variant, Testing moved from 6.901 to
7.049 ms and MMIO from 13.191 to 13.278 ms. Both implementations remain
outside the main branch.
