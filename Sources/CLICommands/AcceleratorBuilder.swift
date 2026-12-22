#if os(Linux) && (arch(x86_64) || arch(arm64)) && !hasFeature(Embedded)
    import Foundation
    import WasmKit
    import WasmTypes

    /// Collects the functions of donor modules and compiles them into an accelerator library.
    package struct AcceleratorBuilder {
        package struct Summary {
            package var functions = 0
            /// Functions no earlier module had.
            package var added = 0
            package var unsupported = 0
        }

        package struct Failure: Error, CustomStringConvertible {
            package let description: String
        }

        private let directory: URL
        private var entries: [(key: (UInt64, UInt64), code: String, extra: String)] = []
        private var shapes: [UInt64: Set<[Int]>] = [:]
        private var seen: Set<[UInt64]> = []
        private var signatures: [FunctionType: Int] = [:]
        private var sources: [String] = []
        private var batch = ""

        /// The functions to compile. `nil` is all of them.
        package var selection: AcceleratorSelection?

        package var entryCount: Int { entries.count }
        package var sourceCount: Int { sources.count }

        /// - Parameter directory: Holds the generated files. Objects in it that are still up to date are reused.
        package init(directory: URL) throws {
            self.directory = directory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        /// Adds the functions of a module, which has to be valid: guests with the same functions are not
        /// validated any further.
        @discardableResult
        package mutating func add(_ module: Module) throws -> Summary {
            let emitter = try CEmitter(module: module)
            var summary = Summary(functions: emitter.functionCount)
            for index in 0..<emitter.functionCount {
                guard let key = try emitter.acceleratorKey(index) else {
                    summary.unsupported += 1
                    continue
                }
                if let selection, !selection.contains(key) { continue }
                guard seen.insert([key.0, key.1]).inserted else { continue }
                let name = "wk_body_\(entries.count)"
                guard let body = try emitter.emitAcceleratorBody(index, name: name) else {
                    summary.unsupported += 1
                    continue
                }
                for signature in body.signatures where signatures[signature] == nil { signatures[signature] = signatures.count }
                entries.append((body.key, name, "\(body.slots)"))
                if let shape = try emitter.acceleratorShape(index) { shapes[shape.key, default: []].insert(shape.addressSites) }
                batch += body.text
                summary.added += 1
                if batch.utf8.count > 1 << 20 { try flush() }
            }
            return summary
        }

        private mutating func flush() throws {
            guard !batch.isEmpty else { return }
            let name = "bodies_\(sources.count).c"
            try write("#include \"accelerator.h\"\n" + batch, to: name)
            sources.append(name)
            batch = ""
        }

        /// Leaves a file that already has the right contents alone, so that its object stays up to date.
        private func write(_ text: String, to name: String) throws {
            let url = directory.appending(path: name)
            let data = Data(text.utf8)
            if (try? Data(contentsOf: url)) != data { try data.write(to: url) }
        }

        package mutating func finish(
            output: String, clang: String = "clang", flags extraFlags: [String] = [], engineInclude: String? = nil,
            jobs: Int = ProcessInfo.processInfo.activeProcessorCount
        ) throws {
            try flush()
            for (signature, id) in signatures.sorted(by: { $0.value < $1.value }) {
                let (key, text) = try CEmitter.emitAcceleratorSignature(signature, id: id)
                entries.append((key, "wk_adapt_\(id)", "wk_thunk_\(id) - ."))
                batch += text
            }
            try flush()

            entries.sort { $0.key < $1.key }
            var index = ".section .rodata\n.balign 8\n.globl wk_index_count\n.hidden wk_index_count\nwk_index_count: .quad \(entries.count)\n"
            index += ".globl wk_index\n.hidden wk_index\nwk_index:\n"
            for entry in entries {
                index += ".quad \(entry.key.0), \(entry.key.1)\n.long \(entry.code) - .\n.long \(entry.extra)\n"
            }
            var sites: [Int] = []
            var shapeLines = ""
            var shapeCount = 0
            for (key, patterns) in shapes.sorted(by: { $0.key < $1.key }) {
                for pattern in patterns.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
                    shapeLines += ".quad \(key)\n.long \(sites.count), \(pattern.count)\n"
                    sites += pattern
                    shapeCount += 1
                }
            }
            index += ".globl wk_shape_count\n.hidden wk_shape_count\nwk_shape_count: .quad \(shapeCount)\n"
            index += ".globl wk_shapes\n.hidden wk_shapes\nwk_shapes:\n" + shapeLines
            index += ".globl wk_sites\n.hidden wk_sites\nwk_sites:\n" + sites.map { ".long \($0)\n" }.joined()
            index += ".section .note.GNU-stack,\"\",%progbits\n"
            let files = sources + ["runtime.c", "index.S"]

            let root = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let engine = URL(fileURLWithPath: engineInclude ?? root.appending(path: "Sources/_CWasmKit/include").path).standardizedFileURL
            // Assuming the default floating-point environment would let Clang drop operations that only quiet a NaN.
            // A tail call would turn runaway recursion, which has to exhaust the stack, into an endless loop.
            let flags =
                [
                    "-std=gnu11", "-O2", "-ffp-contract=off", "-ffp-exception-behavior=maytrap", "-fPIC", "-fno-semantic-interposition", "-fno-asynchronous-unwind-tables",
                    "-fno-optimize-sibling-calls", "-fno-strict-aliasing", "-Wno-nullability-completeness",
                    "-DWASMKIT_TC_USE=\(CEmitter.handlerConvention)", "-I", engine.path,
                ] + extraFlags
            try write(index, to: "index.S")
            try write(CEmitter.acceleratorHeader, to: "accelerator.h")
            try write(CEmitter.acceleratorRuntime, to: "runtime.c")
            try write(([clang] + flags).joined(separator: "\n"), to: "flags.txt")

            func modified(_ url: URL) -> Date? {
                (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            }
            let directory = directory
            let engineHeaders = try FileManager.default.contentsOfDirectory(at: engine, includingPropertiesForKeys: nil)
            let common = (engineHeaders + ["accelerator.h", "flags.txt"].map { directory.appending(path: $0) }).compactMap(modified).max()!

            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = jobs
            let failure = FailureBox()
            for file in files {
                let object = file + ".o"
                if let built = modified(directory.appending(path: object)), let source = modified(directory.appending(path: file)),
                    built > max(source, common)
                {
                    continue
                }
                queue.addOperation {
                    guard failure.description == nil else { return }
                    do {
                        // Written under another name first, so that an interrupted build leaves no partial object.
                        try Self.run(clang, (file.hasSuffix(".c") ? flags : []) + ["-c", file, "-o", object + ".tmp"], in: directory)
                        guard rename(directory.appending(path: object + ".tmp").path, directory.appending(path: object).path) == 0 else {
                            throw Failure(description: "could not write \(object)")
                        }
                    } catch { failure.record("\(error)") }
                }
            }
            queue.waitUntilAllOperationsAreFinished()
            if let description = failure.description { throw Failure(description: description) }
            try write(files.map { $0 + ".o" }.joined(separator: "\n"), to: "objects.rsp")
            let library = URL(fileURLWithPath: output).standardizedFileURL.path
            try Self.run(clang, ["-shared", "-Wl,-z,defs", "-Wl,--build-id=sha1", "-s", "-o", library, "@objects.rsp", "-lm", "-lpthread"], in: directory)
        }

        private final class FailureBox: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: String?
            var description: String? { lock.withLock { storage } }
            func record(_ description: String) { lock.withLock { storage = storage ?? description } }
        }

        private static func run(_ tool: String, _ arguments: [String], in directory: URL) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [tool] + arguments
            process.currentDirectoryURL = directory
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw Failure(description: "\(tool) failed: \(arguments.joined(separator: " "))")
            }
        }
    }
#endif
