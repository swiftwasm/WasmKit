# Ahead-of-time compilation to Swift

WasmKit runs WebAssembly with an interpreter, because the platforms it cares most about either
forbid generating machine code at run time (iOS) or cannot afford a JIT (microcontrollers). When
an application knows at build time which module it will run, the functions of that module can
instead be compiled to Swift source by `wasmkit aot`, compiled by the Swift compiler along with
the application, and linked into it. Nothing is generated at run time, and the compiled functions
run as native code.

## Quick start

Put the module in a target and apply the build plugin:

```swift
.executableTarget(
    name: "App",
    dependencies: [.product(name: "WasmKit", package: "WasmKit")],
    plugins: [.plugin(name: "WasmKitAOTPlugin", package: "WasmKit")]
)
```

For `Sources/App/Foo.wasm` the plugin generates a `Foo` type holding the compiled functions and
bundles the module stripped of their bodies as a resource. Load the two together; from there on
the module is used like any other:

```swift
let module = try Foo.module()
let instance = try module.instantiate(store: store, imports: imports)
try instance.exports[function: "_start"]!()
```

`Examples/AOT-Hello` does this for a WASI module.

Without the plugin, run the generator directly and add its two outputs to a target:

```console
$ wasmkit aot Foo.wasm --output-dir Sources/App/Generated
Compiled 64 functions to Foo.swift
```

and load the stripped module with `parseWasm(bytes: strippedBytes, precompiled: Foo.self)`.

## Running compiled code in other modules

The generated code is not tied to the exact module it was generated from. Pass another module
instead of the stripped one, and every function of it whose code is the same as a compiled
function runs natively:

```swift
// Foo.swift was generated from one build of a module; this is another one.
let module = try parseWasm(bytes: try Array(Data(contentsOf: otherURL)), precompiled: Foo.self)
```

The hot code of a guest is mostly the libraries it links -- the Swift standard library,
swift-syntax, libc, an allocator -- so the other module can be:

- a later build of the same guest, after you edited your own code and linked again, which saves
  regenerating and recompiling large amounts of Swift while you iterate;
- another guest linking the same libraries. Swift macro plugins are the case in point: plugins
  built with the same toolchain against the same swift-syntax share nearly all of their hot
  code, so an application that hosts several of them can ship the code generated for one.

Measured on macro plugins built with the same toolchain and swift-syntax, each profiled over 50
expansions of one of its macros:

| code generated from | loaded plugin | functions running it | share of that plugin's time |
| --- | --- | --- | --- |
| TestingMacros (738 functions, profile) | TestingMacros | 9,874 | 95.5% |
| TestingMacros | MMIOMacros | 13,032 | 94.6% |
| MMIOMacros (373 functions, profile) | MMIOMacros | 3,827 | 94.6% |
| MMIOMacros | TestingMacros | 3,324 | 75.2% |

What breaks this is building the plugins differently. FoundationMacros, built with `-Osize` and
rewritten after linking (its code carries none of the padded indices `wasm-ld` writes, and has no
name section), shares 22% of the shapes of TestingMacros' swift-syntax code and 44% even of its
libc, which comes out of the same SDK archive, and under 1% of its time runs the code generated
from TestingMacros. So build the plugins that should share code with the same toolchain and
flags, and do not post-process them with `wasm-opt`: it re-optimizes every function with the rest
of the module in view and writes every index minimally, which leaves nothing to tell a data
address from a constant. A module transformed that way still runs its own code, from its
stripped module or when it is loaded unchanged.

`wasmkit aot` reports what to expect before you compile anything:

```console
$ wasmkit aot TestingMacros.wasm --profile testing.aotprofile \
    --match MMIOMacros.wasm,mmio.aotprofile
Compiled 738 functions to TestingMacros.swift
MMIOMacros.wasm: 13032 functions would run the 738 compiled ones (parsed and matched in 218 ms), covering 94.6% of its profiled time
```

A function runs natively when its body is the same as that of a compiled function, apart from
what the linker fills in: function, global, type, table and segment indices, data addresses and
function-table slots. Generated code reads those from the function's own region of a table
filled in when the module is loaded, instead of having them as literals, so one compiled function
also serves any number of identical functions -- Swift code has many: outlined copies, value
witnesses, thunks. Data addresses are recognised by the way `wasm-ld` writes them, padded to
their full width, and only bodies of the size of a compiled one are looked at, which `wasm-ld`
also keeps; a module linked with `--compress-relocations`, or by a linker that writes relocated
values minimally, matches less. Compiled functions call each other directly, so a function also
stops running natively when one it calls directly is different: after an edit to `main`, its
callers `__main_void` and `_start` run in the interpreter too. Everything that does not match runs
in the interpreter, so the result is always the same, only more or less of it is fast.
`module.precompiledFunctions` (in the `AOT` SPI) lists the functions that matched.

In a C program built with wasi-sdk 34 (`qsort`, `snprintf`, `malloc`), with code generated from
one build:

| loaded build | native functions |
| --- | --- |
| the same build, or its stripped module | 71 of 71 |
| `main` edited | 68 of 71 (`main`, `__main_void`, `_start`) |
| `main` edited, a function and string data added | 68 of 72 (those, and the new function) |

Reading data addresses from the table costs speed in code that reaches much data at fixed
addresses: on Dhrystone, whose loop is mostly accesses to C globals, 55 million Dhrystones per
second against 63 with the addresses as literals; CoreMark does not notice. Generate with
`--fixed-data-addresses` (`"fixedDataAddresses": true`) to get the literals back: indices are
still read from the table, so a function that refers to no data still matches elsewhere, but one
that does only where its data is at the same address, which rules out other plugins.

Recognising functions costs time when the module is parsed, which the `--match` report shows:
about 1 ms for the 175 KB C program, and with the 738 functions compiled from TestingMacros, 138
ms to parse and match TestingMacros itself (48 MB) and 218 ms for MMIOMacros (99 MB). The
stripped module is not scanned, only checked against its listing.

## Which functions are compiled

Compiled code is a few times larger than the Wasm it comes from (2.6x for CoreMark on x86-64)
and slow to compile, so the generator does not compile everything by default:

- A module with up to 256 KiB of code is compiled entirely.
- A larger module is compiled not at all, with a warning, until you give it a profile or ask for
  everything with `--all` (`"all": true` in the options file).
- A profile selects the functions that account for 95% of the time a representative run spent,
  plus the callees they call often, so that a hot loop does not cross between compiled and
  interpreted code on every iteration:

  ```console
  $ wasmkit run --aot-profile Foo.aotprofile Foo.wasm
  $ wasmkit aot Foo.wasm --profile Foo.aotprofile
  ```

  On Dhrystone the profile selects 7 of 64 functions and loses nothing against compiling all of
  them.

A function that uses something the generator does not compile yet stays in the interpreter and
is reported: the relaxed SIMD instructions, exception handling instructions, tail calls, atomics,
typed function references, memory64, and memories other than a non-shared memory 0. Compiled and
interpreted functions call each other freely; traps, Wasm exceptions, memory growth and fuel
behave the same whichever tier runs a function.

## SIMD

A `v128` value becomes a Swift SIMD value, which the compiler keeps in a vector register, and a
lane-wise instruction becomes the Swift expression for it, so the machine's vector instructions
do the work. This is where compilation is worth the most, because the interpreter runs a SIMD
instruction by moving lanes through an array one at a time -- slower than the same computation
written scalar. On this x86-64 Linux machine, over 32 KiB buffers:

| | interpreted | compiled |
| --- | --- | --- |
| dot product (`i32x4.dot_i16x8_s`) | 64 MB/s | 7,457 MB/s |
| the same, one lane at a time | 370 MB/s | 5,857 MB/s |
| rounding average (`i8x16.avgr_u`) | 96 MB/s | 17,107 MB/s |

The plugin reads its options from an optional `Foo.aot.json` next to the module:

```json
{"name": "Foo", "profile": "Foo.aotprofile", "all": false, "fuel": false, "guardedMemory": false, "fixedDataAddresses": false, "functions": [3, 7], "namePrefix": "hot_"}
```

## Bounds checks

By default every memory access in the generated code compares its address against the size of
the memory, as the interpreter does. With `--guarded-memory` (`"guardedMemory": true`) it does
not: the engine reserves the whole 4 GiB an `i32` address can reach, plus a 64 KiB guard region
for static offsets, and leaves everything past the memory unmapped, so an out-of-bounds access
faults and WasmKit turns the fault into the same `out of bounds memory access` trap. The base of
such a memory never moves either, so the generated code reads it once per function instead of
after every call.

It is worth a lot -- on this x86-64 Linux machine, CoreMark went from 29,379 to about 34,900 and
Dhrystone from 34.9 to about 61 million Dhrystones per second -- and it costs generality: the code
only loads into an engine that reserves the address space, so `EngineConfiguration`
must end up with `memoryBoundsChecking == .mprotect`, which rules out a platform without
`mprotect`, a build under a sanitizer, and token threading. Instantiation fails with an
explanatory error instead of running unsafely, and an access whose static offset reaches past the
guard region keeps its software check.

## Fuel

Code generated with `--fuel` (`"fuel": true`) charges fuel exactly as the interpreter does, so the
fuel a run consumes does not depend on which functions were compiled. Code generated without it
refuses to load into an engine with `EngineConfiguration.fuelMetering`, and the other way around.

## Without the interpreter

Disable the `Interpreter` trait to build WasmKit without its instruction handlers and dispatch
loop. Only modules whose every function is compiled can then run. The build plugin's generator is
built with the same traits, so it then compiles every function and fails the build if one cannot
be compiled yet:

```swift
.package(url: "https://github.com/swiftwasm/WasmKit", from: "...", traits: ["FileSystem", "MultiThread"])
```

The translator stays: it is also the validator, and the generator run by the build plugin is
built with the same traits as the application. A package that disables WasmKit's default traits
and still wants the interpreter has to list `Interpreter`.

On x86-64 Linux, a release build of an application running CoreMark was 334 KB smaller
this way (1,425,136 bytes stripped against 1,758,720, plus a 547-byte stripped module against the
7,771-byte original) and ran 10 times faster, or 12 with `--guarded-memory`.

## How it works

The generator validates the module with WasmKit's own validator, compiles each selected body to
a Swift function with typed parameters, and replaces the body in the module with a placeholder
that traps. Everything else in the module, data segments included, is copied byte for byte, and a
`wasmkit.aot` custom section marks it as stripped, names the generated code by a hash, and lists
each compiled function's link-table values.

Each compiled function is described by its shape: a hash of its type, its locals and its body with
the values a linker fills in replaced by numbered holes, and a hash of what the code relies on
about those values (the type of a called function or global, a table's element type, whether an
offset is small enough for the guard pages). Loading any other module computes the same for each
of its functions and runs the compiled code wherever both agree, with the function's own values
in its region of the instance's link table, which every compiled function takes as a parameter
and passes on, for the callee's region, in a direct call.

Wasm locals and operands become Swift locals, which the Swift compiler keeps in registers.
Structured control flow maps onto labeled Swift statements. A guest's `switch` needs one more
step: it arrives as a chain of blocks that exist only to label the arms, with a `br_table`
innermost, and lowering that chain as it stands would nest a Swift statement per arm -- more than
the 256 levels Swift accepts, for a switch over a few hundred cases. The generator recognises the
shape and emits one Swift `switch`, with the arms in the order Wasm falls through them. A body
that still nests too deeply after that stays in the interpreter and is reported. Arithmetic uses the wrapping
operators, and every operation with Wasm-specific rules goes through the helpers the interpreter
uses, so that no Swift runtime check can terminate the host where Wasm would trap. The address of
a global, like every other link-table value, is read once per function rather than at every access. A function short enough that
inlining it is worth more than the call it saves, and that calls nothing itself, is marked
`@inline(__always)`. A compiled function checks the
machine stack on entry, so runaway recursion traps instead of overflowing it; one that calls
nothing cannot recurse, and the functions that can reserve room for it instead.

At instantiation each compiled function gets a two-instruction body, `callNative` then
`_return`, so every way the interpreter calls a function reaches the native code through an
ordinary frame. Compiled functions call each other directly as Swift functions. Anything else
they call runs through `AOTContext`, which starts a nested interpreter activation on the same
stack. On the x86-64 Linux container a call from compiled into interpreted code costs about
78 ns, a call the other way about 40 ns, and a call between compiled functions nothing more than
a Swift call.

## Not included

- Backtraces do not show calls between compiled functions; a trap in compiled code is reported at
  the compiled function the interpreter entered.
- The debugger cannot step through compiled functions, and `EngineInterceptor` does not see them.
