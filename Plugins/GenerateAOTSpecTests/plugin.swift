import Foundation
import PackagePlugin

/// Compiles the modules of a set of WAST scripts ahead of time, for `WasmKitAOTSpecTests`.
///
/// By default the set is the core spec scripts that exercise what the generator compiles, plus
/// `Tests/WasmKitTests/ExtraSuite/aot`, `ExtraSuite/aot-relink`, whose scripts load later builds
/// of a module with the code of the first, and `ExtraSuite/fuel`, whose scripts check the exact
/// fuel each run consumes. With `WASMKIT_AOT_SPEC_FULL=1` in the environment it is
/// every core spec script, which takes a few minutes to compile.
///
/// The scripts in `guardedScripts` are compiled with `--guarded-memory`, so that both ways of
/// bounding a memory access are exercised; `WASMKIT_AOT_SPEC_GUARDED=1` compiles every script
/// that way.
@main
struct GenerateAOTSpecTests: BuildToolPlugin {
    static let coreScripts = [
        "address", "block", "br", "br_if", "br_table", "bulk", "call", "call_indirect", "const",
        "conversions", "endianness", "f32", "f32_bitwise", "f32_cmp", "f64", "f64_bitwise", "f64_cmp",
        "fac", "float_exprs", "float_literals", "float_memory", "float_misc", "forward", "func",
        "global", "i32", "i64", "if", "int_exprs", "int_literals", "labels", "left-to-right", "load",
        "local_get", "local_set", "local_tee", "loop", "memory", "memory_copy", "memory_fill",
        "memory_grow", "memory_init", "memory_redundancy", "memory_size", "memory_trap", "nop",
        "ref_func", "ref_is_null", "ref_null", "return", "select", "stack", "store", "switch",
        "table", "table_copy", "table_fill", "table_get", "table_grow", "table_init", "table_set",
        "table_size", "elem", "traps", "unreachable", "unwind",
    ]

    /// The scripts compiled with `--guarded-memory`: the ones whose accesses go out of bounds,
    /// where the guard pages and the trap guard have to produce the trap the script expects.
    static let guardedScripts: Set<String> = [
        "address", "align", "bulk", "endianness", "float_memory", "load", "memory", "memory_copy",
        "memory_fill", "memory_grow", "memory_init", "memory_redundancy", "memory_size",
        "memory_trap", "store", "traps",
        // Where the offsets the linker filled in are left to the guard pages.
        "relink_constants",
    ]

    /// Whether `script` is compiled with the bounds of its accesses left to the guard pages.
    func guardsMemory(_ script: URL) -> Bool {
        if ProcessInfo.processInfo.environment["WASMKIT_AOT_SPEC_GUARDED"] == "1" { return true }
        let name = script.deletingPathExtension().lastPathComponent
        if name.hasPrefix("simd_") {
            // The SIMD scripts that go out of bounds, where the guard pages have to produce the
            // trap.
            return ["load", "store", "address", "align", "lane"].contains { name.contains($0) }
        }
        return Self.guardedScripts.contains(name)
    }

    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        let root = context.package.directoryURL
        let testsuite = root.appending(path: "Vendor/testsuite")
        let fileManager = FileManager.default
        var scripts: [URL] = []
        if ProcessInfo.processInfo.environment["WASMKIT_AOT_SPEC_FULL"] == "1" {
            let names = (try? fileManager.contentsOfDirectory(atPath: testsuite.path)) ?? []
            scripts += names.filter { $0.hasSuffix(".wast") }.sorted().map { testsuite.appending(path: $0) }
        } else {
            scripts += Self.coreScripts.map { testsuite.appending(path: "\($0).wast") }
            // Every SIMD script: they are what the generator's SIMD support has to get right, and
            // there is no smaller subset of them that would say so.
            let names = (try? fileManager.contentsOfDirectory(atPath: testsuite.path)) ?? []
            scripts += names.filter { $0.hasPrefix("simd_") && $0.hasSuffix(".wast") }.sorted()
                .map { testsuite.appending(path: $0) }
        }
        for directory in ["aot", "aot-relink", "fuel"] {
            let extra = root.appending(path: "Tests/WasmKitTests/ExtraSuite/\(directory)")
            let names = (try? fileManager.contentsOfDirectory(atPath: extra.path)) ?? []
            scripts += names.filter { $0.hasSuffix(".wast") }.sorted().map { extra.appending(path: $0) }
        }
        // The core spec scripts are fetched by `./Vendor/checkout-dependency testsuite`.
        scripts = scripts.filter { fileManager.fileExists(atPath: $0.path) }

        let tool = try context.tool(named: "AOTSpecGen")
        var commands: [Command] = []
        var prefixes: [String] = []
        for (index, script) in scripts.enumerated() {
            let prefix = "AOTSpec\(index)"
            let output = context.pluginWorkDirectoryURL.appending(path: "\(prefix).swift")
            prefixes.append(prefix)
            commands.append(
                .buildCommand(
                    displayName: "Compiling the modules of \(script.lastPathComponent) ahead of time",
                    executable: tool.url,
                    arguments: ["spec", script.path, "--output", output.path, "--prefix", prefix]
                        + (guardsMemory(script) ? ["--guarded-memory"] : []),
                    inputFiles: [script],
                    outputFiles: [output]
                ))
        }
        let registry = context.pluginWorkDirectoryURL.appending(path: "AOTSpecRegistry.swift")
        commands.append(
            .buildCommand(
                displayName: "Listing the ahead-of-time compiled spec modules",
                executable: tool.url,
                arguments: ["registry", "--output", registry.path] + prefixes,
                outputFiles: [registry]
            ))
        return commands
    }
}
