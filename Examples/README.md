# Examples

This directory contains a number of examples that demonstrate how to use the `WasmKit` library.

## Running

From this directory:

```sh
swift run PrintAdd
swift run Factorial
swift run StringPassing
swift run WASI-Hello
swift run AOT-Hello
```

## StringPassing

`StringPassing` demonstrates a common UTF-8 string ABI for host <-> guest interop:

- WebAssembly passes a `(ptr: i32, len: i32)` pair into an imported host function (`printer.print_str`), and the host reads the bytes from the module's exported `memory`.
- The host allocates space in guest memory by calling an exported `alloc(size: i32) -> i32`, writes UTF-8 bytes into the returned region, then calls an exported `checksum(ptr: i32, len: i32) -> i32`.

## AOT-Hello

`AOT-Hello` runs the same WASI module as `WASI-Hello`, with its functions compiled to Swift at build time by the `WasmKitAOTPlugin` build plugin, which is how guest code can run natively where generating machine code at run time is not allowed (iOS, for one). Put a `.wasm` file in a target and apply the plugin; for `hello.wasm` it generates a `Hello` type and bundles the stripped module as a resource, and `Hello.module()` loads the two.
