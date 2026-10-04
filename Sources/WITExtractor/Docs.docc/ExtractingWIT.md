# Extracting WIT

Run the extractor on a Swift module and read its results.

## Overview

The extractor takes the Swift source files of one module and writes two files:

- A WIT file with a package named `swift:<package>` and one interface named after the module. The names are converted to WIT's kebab case, so the module `CrossModuleAPI` in the package `MyPackage` becomes the interface `cross-module-API` in the package `swift:my-package`.
- A Swift *export shim*, which defines a WebAssembly export for each extracted function by calling the Swift function, using the Canonical ABI for the extracted WIT. See <doc:ExtractingWIT#Export-shims>.

It also reports a warning for each declaration or member it skips. A skipped declaration doesn't fail the extraction.

### Use the command plugin

The `WITExtractorPlugin` command plugin runs the extractor on a target of the current package:

```sh
swift package extract-wit --target Geometry
```

Pass `--target` more than once to extract several targets. The plugin writes `<Target>.wit` and `<Target>_WITOverlay.swift` to `.build/plugins/WITExtractorPlugin/outputs`, and prints a JSON object with their paths and the warnings:

```json
{
  "witOutputPath" : "/path/to/Geometry/.build/plugins/WITExtractorPlugin/outputs/Geometry.wit",
  "swiftOutputPath" : "/path/to/Geometry/.build/plugins/WITExtractorPlugin/outputs/Geometry_WITOverlay.swift",
  "diagnostics" : "warning:Skipping class 'Canvas': only struct, enum, and top-level function declarations export to WIT\n"
}
```

Pass `--output-mapping <path>` to write the JSON object to a file instead, which is easier for scripts to consume.

The plugin also passes the source of every Swift target the target depends on, so a `@WIT` declaration can use types declared in those modules. See <doc:SwiftToWITMapping#Types-from-other-modules>.

### Use the command-line tool

To run the extractor outside SwiftPM, use the `extract-wit` subcommand of `WITTool` and pass the source files directly:

```sh
swift run WITTool extract-wit \
    --module-name Geometry \
    --package-name Geometry \
    --wit-output-path Geometry.wit \
    --swift-output-path Geometry_WITOverlay.swift \
    Sources/Geometry/*.swift
```

`--namespace` changes the WIT package namespace from `swift`. `--dependency-source <Module>=<path>` adds a source file of a dependency module, and can be passed more than once. Warnings are printed to standard error.

### Export shims

The export shim lets a module built for WebAssembly export the extracted functions. To use it, build it together with the module's source, with the same build settings as a guest overlay. See the WITOverlayGenerator documentation for those settings.

The shim is experimental, and doesn't compile for some declarations that the extractor accepts:

- A function whose argument labels differ from its parameter names, such as `func area(of shape: Shape)`.
- An enum case with more than one associated value.
- A function that takes an enum without associated values as a parameter.
- A parameter named after a WIT keyword, such as `from`.
- Any use of `Float` or `Double`.

The WIT file is correct in these cases, so you can still use it with other tools.
