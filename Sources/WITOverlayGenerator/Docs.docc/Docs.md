# ``WITOverlayGenerator``

Generate Swift bindings from WIT packages.

## Overview

WITOverlayGenerator reads a [WIT](https://component-model.bytecodealliance.org/design/wit.html) package and generates Swift source code, called an *overlay*, that lets Swift code exchange values with a WebAssembly module using the types the WIT package describes. The overlay converts between Swift values and the [Canonical ABI](https://github.com/WebAssembly/component-model/blob/main/design/mvp/CanonicalABI.md) representation, so neither side needs to deal with pointers, lengths and discriminants by hand.

It generates two kinds of overlays:

- **Guest overlays** for Swift code compiled to WebAssembly. The overlay declares a protocol for each exported interface, and you implement it to provide the exports. See <doc:GeneratingGuestBindings>.
- **Host overlays** for Swift code that runs a WebAssembly module with WasmKit. The overlay wraps an `Instance` in a type whose methods call the module's exports. See <doc:GeneratingHostBindings>.

For example, the following world:

```wit
package example:greeter

world greeter {
    record person {
        name: string,
        age: u32,
    }

    export greet: func(who: person) -> string
}
```

is implemented by a Swift guest like this:

```swift
struct GreeterExportsImpl: GreeterExports {
    static func greet(who: Person) -> String {
        "Hello, \(who.name)!"
    }
}
```

and called by a Swift host like this:

```swift
let greeter = Greeter(instance: instance)
let message = try greeter.greet(who: Greeter.Person(name: "Alice", age: 30))
```

[`Examples/wit-overlay`](https://github.com/swiftwasm/WasmKit/tree/main/Examples/wit-overlay) has a complete guest and host built from the same WIT package.

### Using the generator

Most projects don't call this library directly. Use one of these tools instead:

- `WITOverlayPlugin`, a SwiftPM build tool plugin that generates a guest overlay from a target's `wit` directory on every build.
- The `generate-overlay` subcommand of `WITTool`, which generates a guest or host overlay from a `wit` directory or a single `.wit` file:

  ```sh
  swift run WITTool generate-overlay --target guest path/to/wit -o GuestOverlay.swift
  swift run WITTool generate-overlay --target host path/to/wit -o HostOverlay.swift
  ```

To generate overlays from your own tool, load the WIT package into a `SemanticsContext` from the `WIT` module and pass it to ``generateGuest(context:)`` or ``generateHost(context:)``:

```swift
import WIT
import WITOverlayGenerator

let (mainPackage, packageResolver) = try PackageResolver.parse(
    directory: "path/to/wit", loader: LocalFileLoader()
)
let context = SemanticsContext(rootPackage: mainPackage, packageResolver: packageResolver)
let hostOverlay = try generateHost(context: context)
```

### Current limitations

The Component Model support in WasmKit is still in progress, and the overlays cover only part of WIT:

- Only exports are generated. Functions and interfaces that a world imports are skipped, so a guest can't call the host through an overlay yet.
- Resources aren't supported.
- Write floating-point types as `float32` and `float64`. The newer `f32` and `f64` spellings are not recognized yet.

## Topics

### Articles

- <doc:GeneratingGuestBindings>
- <doc:GeneratingHostBindings>
- <doc:TypeMapping>

### Generating overlays

- ``generateGuest(context:)``
- ``generateHost(context:)``

### Generating export shims for extracted WIT

- ``generateGuestExportInterface(context:sourceFile:interface:sourceSummaryProvider:)``
- ``SourceSummaryProvider``
