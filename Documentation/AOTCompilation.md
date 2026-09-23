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
is reported: SIMD, exception handling instructions, tail calls, atomics, typed function
references, memory64, and memories other than a non-shared memory 0. Compiled and interpreted
functions call each other freely; traps, Wasm exceptions, memory growth and fuel behave the same
whichever tier runs a function.

The plugin reads its options from an optional `Foo.aot.json` next to the module:

```json
{"name": "Foo", "profile": "Foo.aotprofile", "all": false, "fuel": false, "functions": [3, 7], "namePrefix": "hot_"}
```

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
7,771-byte original) and ran 9.8 times faster.

## How it works

The generator validates the module with WasmKit's own validator, compiles each selected body to
a Swift function with typed parameters, and replaces the body in the module with a placeholder
that traps. Everything else in the module, data segments included, is copied byte for byte, and a
`wasmkit.aot` custom section marks it as stripped. The Swift type carries a hash of the stripped
bytes, which `parseWasm(bytes:precompiled:)` checks, so the code never runs against a module it
was not generated from.

Wasm locals and operands become Swift locals, which the Swift compiler keeps in registers.
Structured control flow maps onto labeled Swift statements. Arithmetic uses the wrapping
operators, and every operation with Wasm-specific rules goes through the helpers the interpreter
uses, so that no Swift runtime check can terminate the host where Wasm would trap. The address of
a global is read once per function rather than at every access. A compiled function checks the
machine stack on entry, so runaway recursion traps instead of overflowing it; one that calls
nothing cannot recurse, and the functions that can reserve room for it instead.

At instantiation each compiled function gets a two-instruction body, `callNative` then
`_return`, so every way the interpreter calls a function reaches the native code through an
ordinary frame. Compiled functions call each other directly as Swift functions. Anything else
they call runs through `AOTContext`, which starts a nested interpreter activation on the same
stack. On the x86-64 Linux container a call from compiled into interpreted code costs about
88 ns, a call the other way about 40 ns, and a call between compiled functions nothing more than
a Swift call.

## Not included

- Backtraces do not show calls between compiled functions; a trap in compiled code is reported at
  the compiled function the interpreter entered.
- The debugger cannot step through compiled functions, and `EngineInterceptor` does not see them.
