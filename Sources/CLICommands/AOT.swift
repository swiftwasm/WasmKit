#if os(Linux) && !hasFeature(Embedded)
    import ArgumentParser
    import Foundation
    import WasmKit

    #if arch(x86_64)
        struct ContinuationManifest: Codable {
            let version: Int
            let entries: [ContinuationCatalogEntry]

            static func loadCatalog(at path: String) throws -> ContinuationCatalog {
                let directory = URL(filePath: path).standardizedFileURL
                let library = directory.appending(path: "catalog.so").path
                let index = directory.appending(path: IndexedContinuationManifest.filename)
                if FileManager.default.fileExists(atPath: index.path) {
                    let manifest = try IndexedContinuationManifest(bytes: Data(contentsOf: index, options: .mappedIfSafe))
                    return try ContinuationCatalog(
                        path: library, formatVersion: manifest.version,
                        possibleBodySizes: manifest.possibleBodySizes, loadEntries: manifest.entries(for:))
                }
                let manifest = try JSONDecoder().decode(
                    Self.self, from: Data(contentsOf: directory.appending(path: "catalog.json")))
                return try ContinuationCatalog(
                    path: library, formatVersion: manifest.version, entries: manifest.entries)
            }
        }
    #endif

    package struct AOT: ParsableCommand {
        package static let configuration = CommandConfiguration(
            commandName: "aot", abstract: "Compile a scalar wasm32 module to C and a native shared library")

        @Argument(help: "WebAssembly module to compile.")
        var input: String

        @Option(name: .shortAndLong, help: "New or empty directory for generated sources and native code.")
        var output: String

        @Option(help: "Number of parallel Clang invocations.")
        var jobs: Int = 4

        @Flag(help: "Keep generated source without invoking Clang.")
        var emitOnly = false

        @Flag(help: "Discard unreachable native sections when linking the whole-module artifact.")
        var pruneUnreachable = false

        @Option(help: "JSON array of defined-function indices to optimize for speed. Optimize other bodies for size.")
        var speedFunctions: String?

        #if arch(x86_64)
            @Flag(help: "Build a trusted mixed execution catalog for the direct-threaded engine.")
            var continuation = false

            @Option(help: "Maximum eligible functions selected per training module before deduplication.")
            var continuationLimit: Int?

            @Option(help: "Additional Wasm module to include in the continuation catalog. May be repeated.")
            var continuationModule: [String] = []

            @Option(help: "JSON map from training input filenames to ordered defined-function indices.")
            var continuationOrder: String?

            @Option(help: "JSON map from training input filenames to defined-function indices whose closed resumes should be emitted separately.")
            var continuationSplitResumes: String?

            @Flag(help: "Count transitions in a separate diagnostic catalog build.")
            var continuationInstrument = false

            @Flag(help: "Encode continuation bytecode as hexadecimal to reduce manifest decoding time.")
            var compactCatalog = false

            @Flag(help: "Write a continuation catalog with individually indexed entries.")
            var indexedCatalog = false

            @Flag(help: "Include reusable continuations whose integer literals are linked from the guest.")
            var continuationBindLiterals = false

            @Flag(help: "Include catalog variants that inline small integer leaves after checking the guest callee.")
            var continuationInlineLeaves = false

            @Option(help: "Path to the engine's Sources/_CWasmKit/include directory.")
            var handlerInclude: String?
        #endif

        package init() {}

        package func run() throws {
            guard (1...64).contains(jobs) else { throw ValidationError("--jobs must be between 1 and 64") }
            let module = try parseWasm(filePath: input)
            let emitter = try CEmitter(module: module)
            let directory = URL(filePath: output).standardizedFileURL
            let manager = FileManager.default
            if manager.fileExists(atPath: directory.path) {
                guard try manager.contentsOfDirectory(atPath: directory.path).isEmpty else {
                    throw ValidationError("output directory must be empty")
                }
            } else {
                try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            }

            func writeFile(_ name: String, _ emit: (FileHandle) throws -> Void) throws {
                let file = directory.appending(path: name)
                try Data().write(to: file, options: .withoutOverwriting)
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                try emit(handle)
            }

            #if arch(x86_64)
                if continuation {
                    guard !pruneUnreachable, speedFunctions == nil else {
                        throw ValidationError("--prune-unreachable and --speed-functions apply to whole-module AOT")
                    }
                    try buildCatalog(emitter, directory: directory)
                    return
                }
                guard !compactCatalog else { throw ValidationError("--compact-catalog requires --continuation") }
                guard !indexedCatalog else { throw ValidationError("--indexed-catalog requires --continuation") }
                guard !continuationBindLiterals else { throw ValidationError("--continuation-bind-literals requires --continuation") }
                guard !continuationInlineLeaves else { throw ValidationError("--continuation-inline-leaves requires --continuation") }
            #endif

            try writeFile("module.h") { file in
                try emitter.emitHeader { try file.write(contentsOf: Data($0.utf8)) }
            }
            try writeFile("module.c") { file in
                try writeFile("data.bin") { data in
                    try emitter.emitRuntime(
                        to: { try file.write(contentsOf: Data($0.utf8)) },
                        data: { try data.write(contentsOf: Data($0)) })
                }
            }
            try """
            .section .rodata
            .hidden wk_initial_data
            .global wk_initial_data
            wk_initial_data:
            .incbin "data.bin"
            .section .note.GNU-stack,"",@progbits

            """.write(to: directory.appending(path: "data.S"), atomically: true, encoding: .utf8)

            let speedSet = try speedFunctions.map { path in
                let indices = try JSONDecoder().decode([Int].self, from: Data(contentsOf: URL(filePath: path)))
                guard indices.allSatisfy({ (0..<emitter.functionCount).contains($0) }) else {
                    throw ValidationError("speed function index out of range")
                }
                return Set(indices)
            }

            // Small batches keep Clang's peak memory bounded for large modules.
            let batchSize = 512
            var sources = ["module.c", "data.S"]
            for start in stride(from: 0, to: emitter.functionCount, by: batchSize) {
                let name = "functions_\(start).c"
                try writeFile(name) { file in
                    try emitter.emitFunctions(start..<min(emitter.functionCount, start + batchSize), speedFunctions: speedSet) {
                        try file.write(contentsOf: Data($0.utf8))
                    }
                }
                sources.append(name)
            }
            print("Emitted \(emitter.functionCount) native function bodies in \(directory.path)")
            if emitOnly { return }

            let sectionFlags = pruneUnreachable ? ["-ffunction-sections", "-fdata-sections"] : []
            let linkerFlags = pruneUnreachable ? ["-Wl,--gc-sections"] : []
            try compile(
                sources, in: directory, output: "module.so",
                cFlags: ["-std=c11", "-O2", "-ffp-contract=off"] + sectionFlags,
                linkFlags: linkerFlags + ["-lm"])
        }

        private func compile(
            _ sources: [String], in directory: URL, output: String, cFlags: [String], linkFlags: [String] = []
        ) throws {
            func clang(_ arguments: [String]) throws -> Process {
                let process = Process()
                process.executableURL = URL(filePath: "/usr/bin/env")
                process.arguments = ["clang"] + arguments
                process.currentDirectoryURL = directory
                try process.run()
                return process
            }
            func wait(_ process: Process) throws {
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { throw ValidationError("Clang failed: \(process.arguments ?? [])") }
            }
            var objects: [String] = []
            for start in stride(from: 0, to: sources.count, by: jobs) {
                var running: [Process] = []
                do {
                    for source in sources[start..<min(sources.count, start + jobs)] {
                        let object = source + ".o"
                        let flags = source.hasSuffix(".c") ? cFlags : []
                        running.append(try clang(flags + ["-fPIC", "-c", source, "-o", object]))
                        objects.append(object)
                    }
                    for process in running { try wait(process) }
                } catch {
                    for process in running where process.isRunning { process.terminate() }
                    for process in running { process.waitUntilExit() }
                    throw error
                }
            }
            try wait(clang(["-shared", "-Wl,-z,defs", "-o", output] + objects + linkFlags))
        }

        #if arch(x86_64)
            private func buildCatalog(_ emitter: CEmitter, directory: URL) throws {
                let limit = continuationLimit ?? .max
                guard limit > 0 else { throw ValidationError("continuation limit must be positive") }
                var entries: [ContinuationCatalogEntry] = []
                var identities: Set<ContinuationCatalogEntry.Identity> = []
                var sources: [URL] = []
                var batch = ""
                func flush() throws {
                    guard !batch.isEmpty else { return }
                    let url = directory.appending(path: "continuations_\(sources.count).c")
                    try batch.write(to: url, atomically: true, encoding: .utf8)
                    sources.append(url)
                    batch = ""
                }
                func record(_ entry: ContinuationCatalogEntry, source: String) throws {
                    guard identities.insert(entry.identity).inserted else { return }
                    entries.append(entry)
                    batch += source + "\n"
                    if entries.count % 512 == 0 { try flush() }
                }
                let order = try continuationOrder.map {
                    try JSONDecoder().decode([String: [Int]].self, from: Data(contentsOf: URL(filePath: $0)))
                }
                let splitResumes = try continuationSplitResumes.map {
                    try JSONDecoder().decode([String: Set<Int>].self, from: Data(contentsOf: URL(filePath: $0)))
                }
                for (moduleIndex, path) in ([input] + continuationModule).enumerated() {
                    let training = moduleIndex == 0 ? emitter : try CEmitter(module: parseWasm(filePath: path))
                    let filename = URL(filePath: path).lastPathComponent
                    let indices = order?[filename] ?? Array(0..<training.functionCount)
                    let splitIndices = splitResumes?[filename] ?? []
                    if let invalid = splitIndices.first(where: { !(0..<training.functionCount).contains($0) }) {
                        throw ValidationError("defined-function index \(invalid) out of range for \(path)")
                    }
                    var selected = 0
                    var eligibility: [UInt32: Bool] = [:]
                    for index in indices where selected < limit {
                        guard (0..<training.functionCount).contains(index) else {
                            throw ValidationError("defined-function index \(index) out of range for \(path)")
                        }
                        var source = ""
                        let splitClosedResumes = splitIndices.contains(index)
                        guard
                            let candidate = try? training.emitCatalogCandidate(
                                index, symbolPrefix: "wk_catalog_\(moduleIndex)_\(index)",
                                splitClosedResumes: splitClosedResumes, to: { source += $0 })
                        else { continue }
                        selected += 1
                        try record(candidate, source: source)
                        let typedCallees =
                            continuationInlineLeaves
                            ? (try? training.inlineableContinuationCallees(of: index, eligibility: &eligibility)) ?? []
                            : []
                        if !typedCallees.isEmpty {
                            var inlineSource = ""
                            if let entry = try? training.emitCatalogCandidate(
                                index, symbolPrefix: "wk_inlined_\(moduleIndex)_\(index)",
                                typedCallees: typedCallees, splitClosedResumes: splitClosedResumes,
                                to: { inlineSource += $0 })
                            {
                                try record(entry, source: inlineSource)
                            }
                        }
                        if continuationBindLiterals {
                            var boundSource = ""
                            if let bound = try? training.emitCatalogCandidate(
                                index, symbolPrefix: "wk_bound_\(moduleIndex)_\(index)", bindLiterals: true,
                                splitClosedResumes: splitClosedResumes, to: { boundSource += $0 })
                            {
                                try record(bound, source: boundSource)
                                if !typedCallees.isEmpty {
                                    var inlineSource = ""
                                    if let entry = try? training.emitCatalogCandidate(
                                        index, symbolPrefix: "wk_inlined_bound_\(moduleIndex)_\(index)",
                                        typedCallees: typedCallees, bindLiterals: true, splitClosedResumes: splitClosedResumes,
                                        to: { inlineSource += $0 })
                                    {
                                        try record(entry, source: inlineSource)
                                    }
                                }
                            }
                        }
                    }
                }
                try flush()
                guard !entries.isEmpty else { throw ValidationError("no eligible continuation functions") }
                if continuationInlineLeaves {
                    // Keep the generic variants available when an unseen
                    // instance has a different callee behind the same call.
                    entries = entries.filter(\.hasTypedCalls) + entries.filter { !$0.hasTypedCalls }
                }
                let version = CEmitter.continuationFormatVersion
                if indexedCatalog {
                    let bytes = try IndexedContinuationManifest.encode(version: version, entries: entries)
                    try bytes.write(to: directory.appending(path: IndexedContinuationManifest.filename), options: .atomic)
                } else {
                    let encoder = JSONEncoder()
                    if compactCatalog { encoder.userInfo[ContinuationCatalogKey.compactEncoding] = true }
                    let manifest = ContinuationManifest(version: version, entries: entries)
                    try encoder.encode(manifest).write(to: directory.appending(path: "catalog.json"), options: .atomic)
                }
                print("Emitted \(entries.count) continuation functions in \(directory.path)")
                guard !emitOnly else { return }

                let root = URL(fileURLWithPath: #filePath)
                    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                let include =
                    handlerInclude.map { URL(filePath: $0).standardizedFileURL.path }
                    ?? root.appending(path: "Sources/_CWasmKit/include").path
                let flags =
                    [
                        "-std=c11", "-O2", "-Werror",
                        "-DWASMKIT_TC_USE=\(ContinuationCatalog.clangConvention)", "-I", include,
                    ] + (continuationInstrument ? ["-DWK_CONTINUATION_INSTRUMENT=1"] : [])
                try compile(sources.map(\.lastPathComponent), in: directory, output: "catalog.so", cFlags: flags)
            }
        #endif
    }
#endif
