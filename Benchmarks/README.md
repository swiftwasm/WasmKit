# Benchmarks

This directory contains a set of benchmarks that can be used to compare the performance of the WasmKit runtime with other WebAssembly runtimes.

The benchmarks are divided in three types:

* Bencmarking WasmKit library via [`ordo-one/benchmark`](https://github.com/ordo-one/benchmark) harness;
* Benchmarking Wasm runtime executables end-to-end, implemented with a `bench.py` script;
* Replaying the [wasmi-benchmarks](https://github.com/wasmi-labs/wasmi-benchmarks) suite against the WasmKit library, so WasmKit can be compared with wasmi, wasm3 and stitch on the same inputs.

Setup and running instructions depend on the type of benchmarking you're interested.

## WasmKit Library Benchmarks

### Prerequisites

Check out benchmark dependencies with this terminal invocation in the root of WasmKit repository clone:

```sh
./Vendor/checkout-dependency --category benchmark
```

### Running Libary Benchmarks

After `Vendor/checkout-dependency` invocation listed above completed successfully, navigate back to the `Benchmarks` directory and start benchmarks:

```sh
swift package benchmark
```

## Executable Benchmarks

### Prerequisites

To build executable benchmarks, you need to install [wasi-sdk](https://github.com/WebAssembly/wasi-sdk) and set the `WASI_SDK_PATH` environment variable to the installation directory.

### Running the Benchmarks

Run all benchmarks:

```console
$ ./bench.py
```

Filtering examples:

```console
$ ./bench.py --benchmark CoreMark
$ ./bench.py --engine WasmKit
```

See `./bench.py --help` for more options.

## wasmi-benchmarks Replay

`WasmiBenchmarks` replays the `execute/*` cases, CoreMark and the `startup/*` cases
from the [wasmi-benchmarks](https://github.com/wasmi-labs/wasmi-benchmarks) suite
through the WasmKit library, using the same modules, the same inputs and the same
result assertions as the suite's own `benches/criterion/execute.rs` and
`benches/criterion/startup.rs`. That makes its numbers directly comparable with a run
of wasmi's criterion harness on the same machine.

### Prerequisites

The suite is vendored (together with its `res/rust` submodule, which carries the
prebuilt `cases/*/out.wasm` modules) by the `benchmark` category:

```console
$ ./Vendor/checkout-dependency --category benchmark
```

This checks the suite out into `Vendor/wasmi-benchmarks`. No wasi-sdk and no Rust
toolchain are needed to run the WasmKit side.

### Running

Through `bench.py`, which writes `wasmi-benchmarks.csv` into the results directory:

```console
$ ./bench.py --benchmark WasmiBenchmarks
```

Or directly, which is more convenient while iterating because it takes a filter
and engine-configuration flags:

```console
$ swift build -c release --package-path . --product WasmiBenchmarks
$ ./.build/release/WasmiBenchmarks                    # everything
$ ./.build/release/WasmiBenchmarks counter            # only cases matching "counter"
$ ./.build/release/WasmiBenchmarks coremark
$ ./.build/release/WasmiBenchmarks --token            # token-threaded dispatch
$ ./.build/release/WasmiBenchmarks --eager            # eager compilation
$ ./.build/release/WasmiBenchmarks --software-bounds  # software memory bounds checks
$ ./.build/release/WasmiBenchmarks --startup          # startup/* instead of execute/*
$ ./.build/release/WasmiBenchmarks --startup --iseq-size   # translated code size per module
```

### Linux

On Linux x86_64, build both the harness and `wasmkit-cli` with
`swift build -c release --omit-frame-pointers ...`. SwiftPM appends
`-fno-omit-frame-pointer` to Linux release builds, which puts a
`push %rbp; mov %rsp,%rbp; ...; pop %rbp` prologue/epilogue in every
`wasmkit_tc_*` interpreter handler; arm64 builds don't have this prologue.
`--omit-frame-pointers` removes it and restores the arm64 handler shape.
Measured effect on the `execute/*` geomean vs wasmi v2: 0.887 -> 0.804
(-9.3%), worst case 1.326 -> 1.120, and CoreMark 2868 -> 3081 (+7%, 1.26x
wasmi v2 instead of 1.17x). See `.track/issues/047-x86_64-handler-frame-pointers.md`.

Pass `--root <path>` to point at a wasmi-benchmarks checkout other than
`Vendor/wasmi-benchmarks`. The harness exits non-zero if any result assertion
fails, and prints CSV on stdout:

```
execute/counter-local,2.708,2.516,739
execute/counter-param,6.476,3.115,310
execute/counter-global,1.762,1.664,1136
coremark,3215.69
```

The `execute/*` columns are `name,mean_ms,min_ms,iterations`: each case is warmed
up for ~1 s and then measured for ~2 s (at least 10 iterations), which mirrors
what criterion does. For CoreMark the single column is the score reported by the
guest, where higher is better.

### Startup

`--startup` replays `benches/criterion/startup.rs` instead: the seven modules
`bz2`, `pulldown-cmark`, `spidermonkey`, `ffmpeg`, `coremark`, `argon2` and `erc20`
are parsed and instantiated, with every import linked as an inert host stub, exactly
as that harness does. Output uses the same columns under a `startup/` prefix:

```
startup/bz2,0.089,0.082,18510
startup/spidermonkey,2.740,2.637,691
startup/coremark,0.016,0.013,86835
```

The `Store` and the stub functions are rebuilt untimed before every iteration, so
the measurement covers `parseWasm` plus `instantiate` and nothing else -- the same
span wasmi times, since its `rt.instantiate(&wasm[..])` also takes the raw bytes and
its `link_func` calls happen outside `b.iter`. The engine's compilation mode picks
which wasmi configuration the run corresponds to:

| WasmKit | wasmi |
|---|---|
| `--startup` (default lazy) | `wasmi-v2.lazy.checked` |
| `--startup --eager` | `wasmi-v2.eager.checked` |

`--startup --iseq-size` compiles every function eagerly and prints, per module, the
total size of the translated instruction sequences instead of a time:

```
iseq/<name>,<bytes>,<compiled_functions>
```

That is the number to watch when the instruction set or the translator's peepholes
change; see `.track/issues/036-startup-cost.md`.

### Comparing against wasmi, wasm3 and stitch

Only numbers taken from the same machine in the same session are comparable. Run
the other engines from the vendored checkout itself, which needs a Rust
toolchain:

```console
$ cd ../Vendor/wasmi-benchmarks
$ cargo run --profile bench          # CoreMark scores for every engine
$ cargo bench --bench criterion --no-default-features --features wasmi-v2,wasm3,stitch -- execute/
```

Criterion reports the per-case time as a range; compare its estimate against the
`mean_ms` column above, and compare the CoreMark scores directly.
