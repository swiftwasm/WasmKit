# Generating guest bindings

Implement the exports of a WIT world in Swift and compile it to WebAssembly.

## Overview

A guest overlay lets a Swift module compiled to WebAssembly export the functions that a WIT world declares. You write the function bodies with ordinary Swift types, and the overlay defines the actual WebAssembly exports that convert their arguments and results using the Canonical ABI.

The whole overlay is wrapped in `#if arch(wasm32)`, so a target that includes it still builds for other platforms.

### Set up the package

Put the WIT files in a directory named `wit` inside the target, and apply `WITOverlayPlugin` to the target. The plugin generates the overlay from that directory on every build.

```
Guest
├── Package.swift
└── Sources
    └── Greeter
        ├── Greeter.swift
        └── wit
            └── world.wit
```

```swift
// swift-tools-version:6.0

import PackageDescription

let package = Package(
    name: "Guest",
    dependencies: [
        .package(url: "https://github.com/swiftwasm/WasmKit", branch: "main")
    ],
    targets: [
        .executableTarget(
            name: "Greeter",
            dependencies: [
                .product(name: "_CabiShims", package: "WasmKit")
            ],
            exclude: ["wit"],
            swiftSettings: [
                .enableExperimentalFeature("Extern")
            ],
            linkerSettings: [
                .unsafeFlags(["-Xclang-linker", "-mexec-model=reactor"]),
                .unsafeFlags(["-Xlinker", "--export-all"]),
            ],
            plugins: [
                .plugin(name: "WITOverlayPlugin", package: "WasmKit")
            ]
        )
    ],
    swiftLanguageModes: [.v5]
)
```

Each setting is needed for the following reason:

- The overlay imports `_CabiShims`, and the plugin reports an error if the target doesn't depend on it.
- The overlay uses `@_extern`, which needs the `Extern` experimental feature.
- `-mexec-model=reactor` builds a reactor module, which has no `main` and whose exports the host calls directly.
- The overlay defines its exports with `@_cdecl`, and the linker doesn't export those symbols unless `--export-all` is passed.
- The overlay doesn't build under the Swift 6 language mode yet.

### Implement the exports

For a world named `greeter`, the overlay declares a protocol named `GreeterExports` with a static requirement for each exported function. Each WebAssembly export calls into a type with the fixed name `GreeterExportsImpl`, so declare a type with exactly that name that conforms to the protocol:

```wit
package example:greeter

world greeter {
    record person {
        name: string,
        age: u32,
    }

    enum mood {
        cheerful,
        grumpy,
    }

    export greet: func(who: person, mood: mood) -> string
    export oldest: func(people: list<person>) -> option<person>
}
```

```swift
struct GreeterExportsImpl: GreeterExports {
    static func greet(who: Person, mood: Mood) -> String {
        switch mood {
        case .cheerful: return "Hello, \(who.name)!"
        case .grumpy: return "Oh. It's you, \(who.name)."
        }
    }

    static func oldest(people: [Person]) -> Person? {
        people.max { $0.age < $1.age }
    }
}
```

WIT names are converted to Swift conventions: types become `UpperCamelCase`, and functions, parameters, fields and cases become `lowerCamelCase`. Types defined in the world are declared at the top level of the module, and types defined in an interface are nested in an enum named after the package and the interface, such as `ExampleGreeterTools.Point`. <doc:TypeMapping> lists how each WIT type is represented.

An interface exported by a world gets its own protocol and implementation type, named after the package and the interface. For example, `export tools` in a world in the package `example:greeter` declares `ExampleGreeterToolsExports`, which you implement as `ExampleGreeterToolsExportsImpl`.

### Build the module

Build the package with a WebAssembly Swift SDK:

```sh
swift build --swift-sdk swift-6.3.2-RELEASE_wasm
```

The overlay also builds with Embedded Swift. Without WASI libc, it doesn't define `cabi_realloc`, so the module must provide one with the signature `void *cabi_realloc(void *old, size_t old_size, size_t align, size_t new_size)`.

The module exports each function under its WIT name, such as `greet`, and functions of an exported interface under the fully qualified name, such as `example:greeter/tools#count`. It also exports `cabi_realloc`, which the host uses to allocate memory for the arguments it passes, and a `cabi_post_<name>` function for each export that returns heap-allocated data, which the host calls to free the result after reading it.

To call the module from Swift, generate a host overlay from the same WIT package. See <doc:GeneratingHostBindings>.
