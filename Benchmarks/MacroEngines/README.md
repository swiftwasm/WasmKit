# Swift macro plugins: native, JavaScriptCore and WasmKit

Compares six ways to run a Swift macro plugin:

| Name | Plugin runs in | swift-syntax |
|---|---|---|
| `native-unmodified` | its own process | unmodified |
| `wasmkit-main-unmodified` | WasmKit `main` | unmodified |
| `native` | its own process | optimized |
| `jsc` | JavaScriptCore | optimized |
| `wasmkit` | the interpreter on this branch | optimized |
| `wasmkit-aot` | the same, with a precompiled library for swift-syntax and the Swift standard library | optimized |

The optimized swift-syntax is the branch
[`perf/macro-expansion`](https://github.com/kateinoigakukun/swift-syntax/tree/perf/macro-expansion),
one commit on top of the unmodified revision. Its Wasm plugins are also run
through `wasm-opt -O3`.

## Requirements

These versions were used on Linux x86-64:

- Swift 6.2.3 and its Wasm SDK (`swift-6.2.3-RELEASE_wasm`) to build the plugins
- a Swift `main` development snapshot, 2026-12-11, to build WasmKit and the plugin server
- a Swift `main` development snapshot, 2026-04-01, to build the client in `swift-build.py`
- Binaryen 123 (`wasm-opt`), Clang, Python 3, `taskset`, and `zstd` for compressed recordings
- for `jsc`, a `libJavaScriptCore.so` that exports the JavaScriptCore C API

## Build

```sh
export PLUGIN_SWIFT=<6.2.3>/usr/bin/swift SERVER_SWIFT=<2026-12-11>/usr/bin/swift WASM_OPT=<binaryen>/bin/wasm-opt
./build.sh
```

Everything goes to `.work/`. This builds swift-syntax several times and takes
about an hour with the default `JOBS=4`. `./build.sh <step>...` runs only
some of the steps: `sources`, `server`, `server-main`, `plugins`, `optimize`, `aot`.

## Time `swift build`

```sh
export SERVER_LIBS=<2026-12-11>/usr/lib/swift/linux WASM_MACRO_JSC=<path>/libJavaScriptCore.so
CLIENT_SWIFT=<2026-04-01>/usr/bin/swift ./swift-build.py --uses 1,20,100,1000
```

Without JavaScriptCore, leave out `jsc`:
`--configs native-unmodified,wasmkit-main-unmodified,native,wasmkit,wasmkit-aot`.

## Replay recorded compiler messages

```sh
./replay.py <recordings> MMIO --cpus 15            # one CPU
./replay.py <recordings> MMIO --cpus 8-15 --configs jsc   # let JSC compile in the background
```

A recording is everything the compiler wrote to one plugin process: messages
of a little-endian 64-bit length followed by JSON. The recordings that the
published totals come from are not part of this repository.

## Notes

- The precompiled library is built from TestingMacros, FoundationMacros and
  ObservationMacros. MMIOMacros is left out to show how a plugin does that the
  library was not built from.
- The library only helps plugins built with the same swift-syntax, compiler and
  `wasm-opt` settings. Other functions run in the interpreter.
- `PluginServer` is `tools/swift-plugin-server` from
  [swiftlang/swift](https://github.com/swiftlang/swift) (Apache License 2.0 with
  Runtime Library Exception) with a choice of engine added.
