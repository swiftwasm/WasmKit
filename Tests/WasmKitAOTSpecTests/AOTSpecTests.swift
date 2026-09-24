import Foundation
import Synchronization
import Testing
import WASTRunner

@_spi(AOT) import WasmKit

/// Runs spec scripts with their modules' functions compiled ahead of time by `wasmkit aot`, and
/// expects the same results as the interpreter gives. The compiled code is generated at build
/// time by the `GenerateAOTSpecTests` plugin; see there for which scripts.
@Suite
struct AOTSpecTests {
    @Test(arguments: AOTSpecRegistry.scripts.indices)
    func run(script index: Int) throws {
        let script = AOTSpecRegistry.scripts[index]
        if let only = ProcessInfo.processInfo.environment["WASMKIT_AOT_SPEC_ONLY"], !script.wastPath.hasSuffix(only) {
            return
        }
        // Code that leaves its bounds checks to guard pages only loads into an engine that
        // reserves them, which this platform or build may not do.
        if script.guardsMemory, Engine(configuration: EngineConfiguration()).configuration.memoryBoundsChecking != .mprotect {
            return
        }
        let modules = Dictionary(script.modules.map { ($0.hash, $0) }, uniquingKeysWith: { a, _ in a })
        let lookup = PrecompiledLookup(modules: modules)
        var runner = try SpectestRunner(configuration: EngineConfiguration())
        runner.precompiledLookup = { lookup.find($0) }
        let directory = URL(fileURLWithPath: script.wastPath).deletingLastPathComponent().path
        let name = URL(fileURLWithPath: script.wastPath).lastPathComponent
        let tests = try SpectestDiscovery(path: [directory], include: [name], exclude: []).discover()
        // A script the ordinary spec test run skips is skipped here too.
        guard let test = tests.first(where: { $0.path == script.wastPath }) else { return }
        if ProcessInfo.processInfo.environment["WASMKIT_AOT_SPEC_TRACE"] != nil {
            FileHandle.standardError.write(Data("AOT spec: \(script.wastPath)\n".utf8))
        }
        try runner.run(test: test, reporter: NullSpectestProgressReporter())
        // The run must actually have gone through compiled code.
        #expect(lookup.hits.withLock { $0 } > 0 || script.modules.isEmpty)
        #expect(lookup.mismatches.withLock { $0 } == [])
    }
}

/// The compiled modules of one script, by the hash of the original module bytes.
final class PrecompiledLookup: @unchecked Sendable {
    let modules: [UInt64: AOTSpecModule]
    let hits = Mutex(0)
    /// Modules where other functions than expected ran natively.
    let mismatches = Mutex<[String]>([])

    init(modules: [UInt64: AOTSpecModule]) {
        self.modules = modules
    }

    func find(_ bytes: [UInt8]) -> (bytes: [UInt8], code: any PrecompiledCode.Type)? {
        let hash = bytes.withUnsafeBytes { wasmKitAOTModuleHash($0) }
        guard let entry = modules[hash] else { return nil }
        hits.withLock { $0 += 1 }
        let module = [UInt8](Data(base64Encoded: entry.bytes)!)
        if let expected = entry.native {
            let native = (try? parseWasm(bytes: module, precompiled: entry.code))?.precompiledFunctions
            if native != expected {
                mismatches.withLock {
                    $0.append("module 0x\(String(hash, radix: 16)): expected \(expected) to run natively, got \(native.map { "\($0)" } ?? "an error")")
                }
            }
        }
        return (module, entry.code)
    }
}
