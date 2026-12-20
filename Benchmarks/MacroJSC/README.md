# Swift macro benchmarks in JavaScriptCore

Run these commands from the WasmKit repository root. The driver uses the four vendored Wasm binaries and the request literals in the Swift `MacroPlugin` benchmark. It needs the JavaScriptCore shell and the benchmark checkout.

```sh
./Vendor/checkout-dependency --category benchmark
JSC=/path/to/WebKitBuild/JSCOnly/Release/bin/jsc
"$JSC" Benchmarks/MacroJSC/run.js -- '' startup 15
"$JSC" Benchmarks/MacroJSC/run.js -- '' expand 15
"$JSC" Benchmarks/MacroJSC/run.js -- Testing hot 101 1200
```

The first argument filters case names by substring. The output is CSV with the case, mode, median and minimum wall time in milliseconds, and sample count.

| Mode | Timed work |
| --- | --- |
| `startup` | Compile preloaded Wasm bytes with `WebAssembly.Module`, instantiate, run `_start`, exchange the capability message, and expand once. |
| `cold` | Expand for the first time on a fresh plugin after the capability exchange. |
| `expand` | Expand on the same plugin after the capability exchange and two untimed expansions, matching the Swift setup and its default harness warmup. |
| `hot` | Expand on the same plugin after the requested number of untimed expansions. Use this mode to study sustained tiering. |

The shell supplies a small in-memory WASI adapter for the macro protocol. Each exchange uses one eight-byte little-endian frame length and one JSON payload. The driver checks response framing and checks the JSON message type outside the timed region. WasmKit's Swift benchmark uses OS pipes and includes bridge teardown in the timed body. The timings include those different host costs. JSC's startup clock starts after reading the file.

## Building a local Linux shell

From a WebKit checkout at the revision you want to measure, use a recent Clang and Ninja. The Swift WebKit features are unnecessary for the standalone JSC shell.

```sh
CC=clang-21 CXX=clang++-21 cmake -S /path/to/WebKit -B /path/to/jsc-build -G Ninja \
  -DPORT=JSCOnly -DCMAKE_BUILD_TYPE=Release \
  -DENABLE_BACK_FORWARD_LIST_SWIFT=OFF -DENABLE_IPC_TESTING_SWIFT=OFF
cmake --build /path/to/jsc-build --target jsc -j 12
```

## Isolating the Wasm tiers

Run the same case and timing mode with each set of flags. The IPInt run leaves the JavaScript host's JIT policy at its default. Short runs follow the engine's natural tiering schedule, while hot runs with thousands of calls expose the optimized tier. Record the WebKit revision with the measurements.

```sh
"$JSC" Benchmarks/MacroJSC/run.js -- Testing hot 101 1200
"$JSC" --useOMGJIT=false Benchmarks/MacroJSC/run.js -- Testing hot 101 1200
"$JSC" --useBBQJIT=false --useOMGJIT=false Benchmarks/MacroJSC/run.js -- Testing hot 101 40
```

For Linux CPU attribution, collect samples in a separate run. Use enough timed expansions that initialization and warmup account for a small part of the profile. The attribution helper uses the JITDump code addresses, load times, and symbols to resolve sampled PCs on the JSC main thread. It also works with versions of `perf inject` that skip WebKit's dump filename.

```sh
profile_dir=$(mktemp -d /tmp/macro-profile.XXXXXX)
perf record --clockid mono -e cycles:u -o "$profile_dir/raw.data" -- \
  "$JSC" --useJITDump=true --jitDumpDirectory="$profile_dir" \
  Benchmarks/MacroJSC/run.js -- Testing hot 6000 1200
perf script --ns -i "$profile_dir/raw.data" -F tid,time,period,ip,sym |
  python3 Benchmarks/MacroJSC/attribute.py "$profile_dir"/jit-*.dump --last-half
```

Use `--dumpBBQDisassembly=true` for baseline code and `--wasmOMGFunctionsToDump=<index>` for an individual function's optimized IR and native assembly. Redirect stderr to a file and use a short diagnostic run. `wasm-objdump -d` maps the emitted Wasm offsets back to the guest. Check the index space before passing indices between tools. The disassembly headings use module-wide indices, while the OMG tier-up allowlist uses defined-function indices, excluding imports. `--useConcurrentJIT=false` can make diagnostic output easier to follow and changes cold timing.

For a causal measurement, use `--omgAllowlist=<file>` with one defined-function index per line. Compare an all-eligible run, a group-only run and a run excluding that group with the same warmup and sample counts. Inlining can still incorporate a function's body into another function that is eligible for OMG.

See [Findings](Findings.md) for the measured tier differences, code attribution, and interpreter experiments.

The [matched native instruction trace](NativeTrace.md) compares one hot guest function across WasmKit, BBQ, and OMG.

### Precompiled regions in WasmKit

Set `WASMKIT_NATIVE_REGIONS=1` when running the WasmKit `MacroPlugin` executable
to enable the experimental region catalog. Compare with `WASMKIT_NATIVE_REGIONS=0`
using the same release binary. The catalog matches lowered direct-threaded
instructions after branches are resolved. The first region handles a masked
32-bit memory update with two conditional exits. A specialization can also
return directly from the matched void function's success path. Its side exits
resume the original interpreter sequence.

### Comparing warmed processes

Pass the release `MacroPlugin` executable and locally built JSC shell to
`compare.py`. It runs the same requests with 1,200 warmup expansions and 101
timed expansions per process. Engine order alternates between rounds. The CSV
includes each process's median and the ratio of the engines' medians across
rounds. To compare selected cases, repeat `--case`.

```sh
WASMKIT_NATIVE_REGIONS=1 python3 Benchmarks/MacroJSC/compare.py "$MACRO_PLUGIN" "$JSC" \
  --case Testing --case MMIO --rounds 5
```

The optional `--wasmkit-cpus` and `--jsc-cpus` arguments pass CPU lists to Linux
`taskset`. The WasmKit replay uses a pipe-backed WASI adapter and JSC uses its
in-memory adapter.

## WasmKit C AOT replay

On Linux, use a Clang toolchain and build the standalone WasmKit CLI. The AOT
command validates the module with WasmKit, lowers the Wasm instructions to C,
and builds a native shared library. It emits all defined functions, including
cold functions. The macro driver uses WasmKit's WASI bridge for the imports.
The native library is a trusted build artifact and must come from the same
Wasm file passed to the replay command.

```sh
swift build --product wasmkit-cli
WASMKIT="$(swift build --show-bin-path)/wasmkit-cli"
CASE=Testing
"$WASMKIT" aot "Vendor/swift-stringify-macro.wasm/Sources/${CASE}Macros.wasm" \
    --output "/tmp/wasmkit-aot-${CASE}" --jobs 8
python3 Benchmarks/MacroJSC/run-aot.py "$WASMKIT" "/tmp/wasmkit-aot-${CASE}/module.so" "$CASE"
```

Use `CASE=MMIO` for the second workload. The replay excludes source generation,
Clang, loading, instantiation, and warmup from the reported latency. Each
measured expansion verifies that the guest returns an expansion response.
`--emit-only` leaves the generated C and initial data available for inspection.
The current backend is experimental and targets the scalar, single-memory
wasm32 subset used by these guests.

## One accelerator for unseen plugins

Plugins are mostly the same code: the parser, the syntax tree and the
standard library. An accelerator is a native library with that code
compiled ahead of time. One library serves every plugin. Nothing is
compiled, trained or written per plugin, and no code is generated at run
time.

A function is matched by a hash of its whole body, in which only
linker-assigned addresses and indices are left open. A function that is
not in the library runs in the interpreter, and both kinds call each other
freely. So the library only changes speed, and how much depends on the
share of the plugin it covers. The library runs in this process: load only
one you trust. The plugin does not have to be trusted.

Build donors for each Swift release and swift-syntax version to support,
then build the library from them:

```sh
python3 Benchmarks/MacroJSC/build-donors.py donors/6.2.3 \
    --toolchain ~/.local/share/swiftly/toolchains/6.2.3/usr --sdk swift-6.2.3-RELEASE_wasm \
    --swift-syntax path/to/swift-syntax-602.0.0 --wasm-opt path/to/wasm-opt
wasmkit-cli build-accelerator donors/*/*.wasm -o accelerator.so
wasmkit-cli run --accelerator accelerator.so plugin.wasm
```

What a donor has to have in common with a plugin:

- The swift-syntax version and the Swift minor release. Patch releases
  share nearly everything.
- The optimization level, `-O` or `-Osize`.
- How often `wasm-opt` ran, and roughly its version. Clang runs the one on
  `PATH` after every optimized link, so a project that also runs it
  explicitly has optimized its plugin twice. `build-donors.py` covers no
  run, one and two.

`build-donors.py` builds two plugins for each combination. `DonorPlugin`
uses much of the swift-syntax API and `MinimalDonorPlugin` little of it,
because `wasm-opt` specializes functions for the callers a module has. A
plugin outside these combinations still runs correctly, but mostly in the
interpreter. The [measured library](Findings.md#one-accelerator-for-unseen-plugins)
was built from 92 donor modules in 26 minutes on 15 cores, and is 297 MB.

### Limit the size

Most of the code in a donor never runs. `profile-donors.py` runs the donors
in the interpreter on the snippets in `Fixtures/AcceleratorDonor/Requests`
and records what each macro role runs. `build-accelerator` then fills the
limit, first with the functions that take the most time for their size, then
with the ones that a plugin's first expansion most likely needs:

```sh
python3 Benchmarks/MacroJSC/profile-donors.py wasmkit-cli profiles donors/*/*.wasm
wasmkit-cli build-accelerator donors/*/*.wasm -o accelerator.so --size-limit 50 \
    $(printf -- '--profile %s ' profiles/*.json)
```

The size is estimated from the size of the Wasm code, and came out 3% over
at 50 MB. Without `--size-limit`, every function that ran is compiled. The
[measurements](Findings.md#a-50-mb-accelerator) compare this with the full library.

`accelerator-coverage` reports how much of a plugin a library covers, and
`compare-accelerator.py` compares replies and speed with the interpreter
and JavaScriptCore:

```sh
python3 Benchmarks/MacroJSC/compare-accelerator.py wasmkit-cli jsc accelerator.so --cpu 2 \
    --case Stringify --guest NAME plugin.wasm handshake.json request.json --max-jsc-ratio 2
```

Current compilers add their build configuration to every request, and
plugins spend time decoding it. Pass `--build-configuration
Benchmarks/MacroJSC/Fixtures/AcceleratorDonor/Requests/build-configuration.json`
to add it to requests that were recorded without it.

## Replay with a reusable continuation catalog

One catalog directory contains both the precompiled library and the records
WasmKit uses to bind compatible functions. Keep the directory unchanged when
evaluating another guest. On Linux x86-64, the regular core-module runner
also accepts `wasmkit run --continuation-catalog "$CATALOG" guest.wasm`.

On x86-64 Linux, build a catalog from Testing and MMIO. WasmKit compiles
eligible scalar functions through C and Clang. The catalog contains trusted
native code and descriptors for matching validated functions in other modules.
A matching caller can tail-enter the interpreter and resume in compiled code.
Function bodies outside the supported subset run in the VM. The catalog
compiler covers scalar operations, checked memory32 access, structured
control flow, and direct calls to compatible guest functions. The regular
runner uses on-demand binding with its lazy compilation mode. Binding happens
after VM translation has validated the guest function.
Pass `--compact-catalog` when building a catalog to encode its instruction
bytes as hexadecimal. Use a WasmKit build that supports this encoding to load
the resulting catalog. The loader also accepts catalogs with the original
numeric-array encoding.
Pass `--indexed-catalog` to build an indexed manifest instead. WasmKit
reads its index at startup and decodes entries only for matching body
hashes. It checks the complete function key and typed dependencies before
installing any native entry.
Use `--continuation-bind-literals` to include alternate entries whose
`i32.const` and `i64.const` values come from the validated guest at binding
time. These entries match opcode and type structure and use the target
function's parameter and result offsets. Exact entries take priority.
Pass `--continuation-inline-leaves` to add variants that inline small
integer callees. The linker checks the target callee's body and frame
layout. The generic continuation remains available if that check fails.

```sh
swift build -c release --product wasmkit-cli
WASMKIT="$(swift build -c release --show-bin-path)/wasmkit-cli"
GUESTS=Vendor/swift-stringify-macro.wasm/Sources
CATALOG="$(mktemp -d /tmp/wasmkit-catalog.XXXXXX)"
"$WASMKIT" aot --continuation \
    --continuation-module "$GUESTS/MMIOMacros.wasm" \
    --output "$CATALOG" "$GUESTS/TestingMacros.wasm"
python3 Benchmarks/MacroJSC/run-aot.py "$WASMKIT" "$CATALOG" Testing --mode continuation
python3 Benchmarks/MacroJSC/run-aot.py "$WASMKIT" "$CATALOG" MMIO --mode continuation
python3 Benchmarks/MacroJSC/run-aot.py "$WASMKIT" /dev/null Stringify --mode vm
```

The mixed replay reports installed native functions and rejected matches.
Pass `--lazy-catalog` to either replay script to measure on-demand binding.
In that mode the installed count includes only entries reached by the replay.
Pass `--native-regions` to `wasmkit aot-macro` to enable precompiled VM
regions in interpreted functions during a mixed replay.
Pass `--continuation-limit` to cap each training module. Pass
`--continuation-order order.json` to select functions in a profile-derived
order. The JSON maps training filenames to arrays of zero-based indices into
their defined functions, excluding imports.

For transition counts, build a separate catalog with
`--continuation-instrument` and pass `--continuation-counts counts.json` to
the replay. Counts per symbol are same-instance entries from the VM, transfers
to the VM, and entries from the host or a different instance. The diagnostic
counters cover timed requests only. Use a regular catalog for latency.

Run the matched sweep with `compare-continuation.py`. Supply the whole-module
native library for each training workload and one or more catalog directories.
The script alternates process order on one CPU and records catalog size and
native function counts. Run it again with `--held-out` and one frozen catalog
to compare Stringify with its own VM baseline.

```sh
python3 Benchmarks/MacroJSC/compare-continuation.py "$WASMKIT" "$JSC" --cpu 2 \
    --aot Testing=/path/to/testing/module.so --aot MMIO=/path/to/mmio/module.so \
    --catalog mixed="$CATALOG"
python3 Benchmarks/MacroJSC/compare-continuation.py "$WASMKIT" "$JSC" --cpu 2 \
    --held-out --catalog frozen="$CATALOG"
```

For an independent Wasm macro plugin, supply its protocol messages directly.
The held-out comparison verifies the catalog's manifest and library hashes
before and after the run and reports both hot request and total process time.
Add `--check-replies` to compare the full parsed VM and catalog replies in
separate processes before collecting timings.
Pass the JSC shell as the second positional argument to include it in the
held-out comparison and reply check. Add `--max-jsc-ratio 2` to fail the
run unless the catalog's median is strictly below twice JSC's on each
guest.

```sh
python3 Benchmarks/MacroJSC/compare-continuation.py "$WASMKIT" --cpu 2 \
    --held-out --check-replies --catalog frozen="$CATALOG" --guest "$PLUGIN_WASM" \
    --handshake "$HANDSHAKE_JSON" --request "$REQUEST_JSON"
```

### Train a catalog across Swift toolchains

The [NodeInventory fixture](Fixtures/NodeInventory) exercises parser, visitor,
and macro messaging code on a compound Swift expression. Copy the fixture to
a scratch directory with the SwiftSyntax checkout at `../swift-syntax`. The
training runs used Swift 6.0.2 with SwiftSyntax revision
`92ebf8e7b729dd583733bab3c98d4d4f75ead454` and Swift 6.2.3 with revision
`479928653`. Use the corresponding Wasm SDK for each build and set the
fixture's Swift tools version to 6.2 for the Swift 6.2.3 build.

Build the `NodeInventoryPlugin` executable product in release mode with
`-Xswiftc -Osize -Xlinker -z -Xlinker stack-size=8388608` and run
`wasm-opt -Os` on the resulting Wasm file. Name the optimized outputs
`NodeInventoryPlugin60.wasm` and `NodeInventoryPlugin.wasm`, respectively.
Replay each through the VM with the fixture's handshake and request and
`--vm-self-profile profile.json`. The expected expansion is `11006` with
no diagnostics. Build `order.json` from these profiles and the Testing and
MMIO VM profiles. For each module filename, list its observed function
indices in descending order of self CPU time, with index order breaking
ties.

```sh
"$WASMKIT" aot "$GUESTS/TestingMacros.wasm" --continuation --indexed-catalog \
    --continuation-module "$GUESTS/MMIOMacros.wasm" \
    --continuation-module "$TRAINING/NodeInventoryPlugin.wasm" \
    --continuation-module "$TRAINING/NodeInventoryPlugin60.wasm" \
    --continuation-order "$TRAINING/order.json" --output "$CATALOG"
```

Deploy the generated `catalog.wkcat` and `catalog.so` together. The runtime
binds compatible functions from the same catalog for each new plugin, with
the VM handling the rest. Clang and the training guests are needed only
when building the catalog.

The [KeyNames fixture](Fixtures/KeyNames) is a held-out macro. Build it with
Swift 6.2.0, its Wasm SDK, and the SwiftSyntax `602.0.0` tag at
`../swift-syntax`. Use the same release and `wasm-opt -Os` flags as
NodeInventory. Replay its included messages with `--held-out --check-replies`.
Keep KeyNames and its profile out of the catalog build.

## Shrink a whole-module artifact using VM self time

Collect the VM profile in a separate run. The profiler uses thread CPU time
and charges nested guest calls to their own bodies. Its callbacks perturb the
execution, so use the profile to rank functions and measure latency in the
uninstrumented replay.

```sh
GUESTS=Vendor/swift-stringify-macro.wasm/Sources
CASE=Testing
OUT="$(mktemp -d /tmp/wasmkit-topdown.XXXXXX)"
taskset -c 2 python3 Benchmarks/MacroJSC/run-aot.py "$WASMKIT" /dev/null "$CASE" \
    --mode vm --warmup 20 --samples 31 --vm-self-profile "$OUT/vm-self.json"
python3 Benchmarks/MacroJSC/select-speed-functions.py "$OUT/vm-self.json" \
    --percent 99 > "$OUT/speed-functions.json"

"$WASMKIT" aot "$GUESTS/${CASE}Macros.wasm" --output "$OUT/full"
"$WASMKIT" aot "$GUESTS/${CASE}Macros.wasm" --output "$OUT/reachable" --prune-unreachable
"$WASMKIT" aot "$GUESTS/${CASE}Macros.wasm" --output "$OUT/profiled" \
    --prune-unreachable --speed-functions "$OUT/speed-functions.json"

for variant in full reachable profiled; do
    size -A "$OUT/$variant/module.so"
    taskset -c 2 python3 Benchmarks/MacroJSC/run-aot.py "$WASMKIT" "$OUT/$variant/module.so" "$CASE"
done
```

The linker follows references from exports, startup and the indirect-call
table. `--speed-functions` takes zero-based defined-function indices, excluding
imports. Functions outside that list remain native and are compiled with
Clang's per-function size optimization. This lets the sweep establish a
smaller native starting point before measuring the cost of moving
reachable bodies to the VM.

To test profile transfer, make the speed allowlist using only the training
guest's VM profile. Map it into the other guest before looking at the target's
profile. The transfer helper uses WABT's `wasm-objdump` and accepts only exact
names that identify a unique defined function in both guests.

```sh
python3 Benchmarks/MacroJSC/transfer-speed-functions.py \
    "$GUESTS/TestingMacros.wasm" "$GUESTS/MMIOMacros.wasm" \
    "$OUT/speed-functions.json" > "$OUT/mmio-from-testing.json"
"$WASMKIT" aot "$GUESTS/MMIOMacros.wasm" --output "$OUT/mmio-transfer" \
    --prune-unreachable --speed-functions "$OUT/mmio-from-testing.json"
```

Repeat with the modules swapped and an independently collected MMIO training
profile. Compare with an empty speed list (all functions optimized for size)
and with a target-trained list of the same cardinality. Also report native
text size, since an equal function count can select differently sized bodies.

```sh
COUNT=$(python3 -c 'import json, sys; print(len(json.load(sys.stdin)))' < "$OUT/mmio-from-testing.json")
python3 Benchmarks/MacroJSC/select-speed-functions.py "$MMIO_VM_PROFILE" \
    --count "$COUNT" > "$OUT/mmio-equal-budget.json"
```

To inspect the profile-guided C without compiling a shared library, pass
the target Wasm and its mapped allowlist to `aot --emit-only`. For example,
these arguments emit the AddBlocker variant guided by Testing's profile.
`TESTING_TRANSFER` points to the JSON produced by mapping the frozen
Testing allowlist onto AddBlocker.

```sh
"$WASMKIT" aot "$ADDBLOCKER_WASM" --emit-only --prune-unreachable \
    --speed-functions "$TESTING_TRANSFER" --output "$OUT/addblocker-testing-c"
```

The generated guest bodies live in `functions_*.c`. Functions outside the
allowlist have `__attribute__((minsize))`; the rest use the build's ordinary
optimization flags. `module.c`, the generated header, and the data files
in the same directory supply the runtime and module state.
