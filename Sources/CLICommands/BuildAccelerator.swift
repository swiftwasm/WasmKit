#if os(Linux) && (arch(x86_64) || arch(arm64)) && !hasFeature(Embedded)
    import ArgumentParser
    import Foundation
    import WasmKit
    import WasmTypes

    package struct BuildAccelerator: ParsableCommand {
        package static let configuration = CommandConfiguration(
            commandName: "build-accelerator",
            abstract: "Compile the functions of sample modules into a library that speeds up other modules with the same functions")

        @Argument(help: "Sample modules. A function that appears in several is compiled once.")
        var inputs: [String]

        @Option(name: .shortAndLong, help: "The library to write.")
        var output: String

        @Option(help: "Directory for intermediate files. A temporary directory by default. Reusing one skips objects that are up to date.")
        var buildDirectory: String?

        @Option(help: "Number of parallel Clang invocations.")
        var jobs: Int = ProcessInfo.processInfo.activeProcessorCount

        @Option(help: "The C compiler.")
        var clang: String = "clang"

        @Option(help: "Extra C compiler flag. May be repeated.")
        var cFlag: [String] = []

        @Option(help: "Path to the engine's Sources/_CWasmKit/include directory.")
        var engineInclude: String?

        @Option(help: "Profile from profile-accelerator. May be repeated. Only functions that ran in one of them are compiled.")
        var profile: [String] = []

        @Option(help: "Approximate size of the library in megabytes. Keeps the functions the profiles call most worthwhile.")
        var sizeLimit: Double?

        package init() {}

        package func validate() throws {
            if let sizeLimit {
                guard sizeLimit > 0, sizeLimit.isFinite else { throw ValidationError("--size-limit must be positive") }
                guard !profile.isEmpty else { throw ValidationError("--size-limit requires --profile") }
            }
        }

        package func run() throws {
            guard (1...256).contains(jobs) else { throw ValidationError("--jobs must be between 1 and 256") }
            let manager = FileManager.default
            let directory =
                buildDirectory.map { URL(fileURLWithPath: $0).standardizedFileURL }
                ?? manager.temporaryDirectory.appending(path: "wasmkit-accelerator-\(UUID().uuidString)")
            defer { if buildDirectory == nil { try? manager.removeItem(at: directory) } }

            var builder = try AcceleratorBuilder(directory: directory)
            if !profile.isEmpty {
                let profiles = try profile.map { try JSONDecoder().decode(AcceleratorProfile.self, from: Data(contentsOf: URL(filePath: $0))) }
                builder.selection = AcceleratorSelection(profiles, nativeSizeLimit: sizeLimit.map { Int($0 * 1e6) })
            }
            for input in inputs {
                let summary = try builder.add(parseWasm(filePath: input))
                print("\(input): \(summary.functions) functions, \(summary.added) new, \(summary.unsupported) unsupported")
            }
            print("Compiling \(builder.entryCount) functions")
            try builder.finish(output: output, clang: clang, flags: cFlag, engineInclude: engineInclude, jobs: jobs)
            let size = try manager.attributesOfItem(atPath: output)[.size] as? Int ?? 0
            print("Wrote \(output) (\(Double(size / 100_000) / 10) MB)")
        }
    }

    package struct AcceleratorCoverage: ParsableCommand {
        package static let configuration = CommandConfiguration(
            commandName: "accelerator-coverage", abstract: "Report which functions of a module an accelerator has native code for")

        @Argument(help: "Accelerator library.")
        var accelerator: String
        @Argument(help: "Module to check.")
        var input: String
        @Option(help: "VM self profile from aot-macro, to weight functions by time.")
        var profile: String?
        @Option(help: "How many of the hottest functions without native code to list.")
        var misses = 20

        package init() {}

        package func run() throws {
            let accelerator = try Accelerator(path: accelerator)
            let module = try parseWasm(filePath: input)
            let emitter = try CEmitter(module: module)
            var weights: [Int: Double] = [:]
            if let profile {
                let times = try JSONDecoder().decode([String: Double].self, from: Data(contentsOf: URL(filePath: profile)))
                for (index, time) in times { if let index = Int(index) { weights[index] = time } }
            }
            var matched = 0
            var matchedWeight = 0.0
            var missed: [(index: Int, weight: Double, supported: Bool)] = []
            for index in 0..<emitter.functionCount {
                if try accelerator.hasCode(forFunction: index, in: module) {
                    matched += 1
                    matchedWeight += weights[index] ?? 0
                } else {
                    missed.append((index, weights[index] ?? 0, try emitter.acceleratorKey(index) != nil))
                }
            }
            let total = weights.values.reduce(0, +)
            print("functions: \(matched) of \(emitter.functionCount)")
            guard total > 0 else { return }
            print("VM self time: \(matchedWeight / total * 100)%")
            for miss in missed.sorted(by: { $0.weight > $1.weight }).prefix(misses) where miss.weight > 0 {
                print("  defined \(miss.index): \(miss.weight / total * 100)%\(miss.supported ? "" : " (unsupported)")")
            }
        }
    }
#endif
