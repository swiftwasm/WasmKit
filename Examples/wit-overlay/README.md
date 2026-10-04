# WIT overlay example

This example implements a WIT world in Swift, compiles it to WebAssembly, and calls it from a Swift program running WasmKit. Both sides use Swift code generated from the same WIT file, [`Guest/Sources/Greeter/wit/world.wit`](Guest/Sources/Greeter/wit/world.wit).

- `Guest` is the WebAssembly module. `WITOverlayPlugin` generates a guest overlay from the `wit` directory on every build, which declares the `GreeterExports` protocol. `Greeter.swift` implements it.
- `Host` is a command-line program that runs the module. `Sources/GreeterHost/GreeterOverlay.swift` is a host overlay generated from the same WIT file, which wraps the module's exports in the `Greeter` struct.

## Running

Building the guest requires a [Swift SDK for WebAssembly](https://www.swift.org/documentation/articles/wasm-getting-started.html) that matches your Swift toolchain.

Build the guest:

```sh
cd Guest
swift build --swift-sdk swift-6.3.2-RELEASE_wasm
```

Then run the host with the built module:

```sh
cd ../Host
swift run GreeterHost ../Guest/.build/debug/Greeter.wasm
```

```
Hello, Alice! You are 30 years young.
Oh. It's you, Bob.
Vowels in "WebAssembly": 3
Oldest: Bob
```

## Updating the WIT file

The guest overlay is regenerated on every build. The host overlay is checked in, so regenerate it after changing the WIT file. From the root of the WasmKit repository:

```sh
swift run WITTool generate-overlay --target host \
    Examples/wit-overlay/Guest/Sources/Greeter/wit \
    -o Examples/wit-overlay/Host/Sources/GreeterHost/GreeterOverlay.swift
```
