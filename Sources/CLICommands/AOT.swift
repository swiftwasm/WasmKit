#if os(Linux) && !hasFeature(Embedded)
    import ArgumentParser
    import Foundation
    import WasmKit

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

            // Small batches keep Clang's peak memory bounded for large modules.
            let batchSize = 512
            var sources = ["module.c", "data.S"]
            for start in stride(from: 0, to: emitter.functionCount, by: batchSize) {
                let name = "functions_\(start).c"
                try writeFile(name) { file in
                    try emitter.emitFunctions(start..<min(emitter.functionCount, start + batchSize)) {
                        try file.write(contentsOf: Data($0.utf8))
                    }
                }
                sources.append(name)
            }
            print("Emitted \(emitter.functionCount) native function bodies in \(directory.path)")
            if emitOnly { return }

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
                        let flags = source.hasSuffix(".c") ? ["-std=c11", "-O2", "-ffp-contract=off"] : []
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
            try wait(clang(["-shared", "-Wl,-z,defs", "-o", "module.so"] + objects + ["-lm"]))
        }
    }
#endif
