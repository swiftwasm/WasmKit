# Generating host bindings

Call the exports of a WebAssembly module from Swift through types generated from WIT.

## Overview

A host overlay wraps a WasmKit `Instance` in a Swift type with one method per exported function. Each method converts its Swift arguments to the Canonical ABI, writes them into the module's memory when needed, calls the export, and converts the result back to Swift.

The module must follow the Canonical ABI for the world, as a Swift guest built with a guest overlay does (see <doc:GeneratingGuestBindings>). In particular, it must export its linear memory as `memory`, and an allocator as `cabi_realloc` if any argument is passed through memory, such as a string or a list.

### Generate the overlay

No build tool plugin generates host overlays yet. Run the `generate-overlay` subcommand of `WITTool` from a WasmKit checkout and add the output to the target:

```sh
swift run WITTool generate-overlay --target host path/to/wit -o Sources/GreeterHost/GreeterOverlay.swift
```

Regenerate the file whenever the WIT package changes.

### Call the exports

For a world named `greeter`, the overlay declares a struct named `Greeter`:

```swift
struct Greeter {
    let instance: WasmKit.Instance

    static func link(to imports: inout WasmKit.Imports, store: WasmKit.Store)

    struct Person { ... }
    enum Mood: UInt8 { ... }

    func greet(who: Person, mood: Mood) throws -> String
    func oldest(people: [Person]) throws -> Person?
}
```

Instantiate the module, wrap the instance, and call the methods. A guest built with the WASI Swift SDK imports WASI functions, so link them first:

```swift
import WasmKit
import WasmKitWASI

let engine = Engine()
let store = Store(engine: engine)
let module = try parseWasm(filePath: "Greeter.wasm")

let wasi = try WASIBridgeToHost(args: ["Greeter.wasm"])
var imports = Imports()
wasi.link(to: &imports, store: store)
Greeter.link(to: &imports, store: store)

let instance = try module.instantiate(store: store, imports: imports)
let greeter = Greeter(instance: instance)

let alice = Greeter.Person(name: "Alice", age: 30)
print(try greeter.greet(who: alice, mood: .cheerful))
```

Don't call the module's `_initialize` export: a Swift guest overlay runs the module's static constructors itself on the first call to any export.

A method throws if the module traps, lacks the export, or lacks `cabi_realloc` when the call needs it. A module without a `memory` export stops the host process with a fatal error instead.

The world's struct and the types nested in it are `internal`, so the overlay should be in the same module as the code that uses it. Types defined in the world are nested in the world's struct, such as `Greeter.Person`. Types defined in an interface are nested in an enum named after the package and the interface, such as `ExampleGreeterTools.Point`.

### Call exported interfaces

When the world exports an interface, the world's struct contains a nested struct for it, which you create from the same instance:

```wit
package example:greeter

interface tools {
    count-vowels: func(text: string) -> u32
}

world greeter {
    export tools
}
```

```swift
let tools = Greeter.Tools(instance: instance)
let count = try tools.countVowels(text: "WebAssembly")
```

### Imports

`link(to:store:)` is where the overlay will register the functions that the world imports. Imports are not supported yet, so it adds nothing for now, but calling it keeps your code working once they are.
