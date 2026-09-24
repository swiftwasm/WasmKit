import ArgumentParser
import Foundation
import WasmKitAOT
import WasmParser

package struct AOT: ParsableCommand {
    package static let configuration = CommandConfiguration(
        commandName: "aot",
        abstract: "Compile WebAssembly functions ahead of time into Swift",
        discussion: """
            Writes `<name>.swift`, a type conforming to `PrecompiledCode` with the selected \
            functions compiled to Swift, and `<name>.stripped.wasm`, the module with those \
            function bodies replaced. Load the two together with \
            `parseWasm(bytes:precompiled:)`. Functions the generator cannot compile yet \
            stay in the interpreter. By default a module with up to 256 KiB of code is \
            compiled entirely; for a larger one, record a profile with \
            `wasmkit run --aot-profile` and pass it with --profile, or pass --all.
            """
    )

    @Argument(help: "Path to the WebAssembly module (`.wasm`) to compile.")
    var path: String

    @Option(help: "Directory to write the generated files to.")
    var outputDir: String = "."

    @Option(help: "Name of the generated Swift type. Defaults to the module file name.")
    var name: String?

    @Option(
        name: .customLong("function"),
        help: "Compile only this function index (repeatable). Compiles every function by default.")
    var functions: [UInt32] = []

    @Option(help: "Compile only the functions whose name in the name section starts with this prefix.")
    var namePrefix: String?

    @Option(help: "Compile the hot functions of a profile recorded with `wasmkit run --aot-profile`.")
    var profile: String?

    @Option(help: "The share of the profiled time the compiled functions should account for.")
    var profileCoverage: Double = 0.95

    @Option(help: "The most Wasm code, in bytes, that a profile may select.")
    var profileCodeLimit: Int = 1 << 20

    @Flag(help: "Compile every function the generator supports, however large the module.")
    var all = false

    @Flag(help: "Charge fuel as the interpreter does, for an engine that meters fuel.")
    var fuel = false

    @Flag(
        help: """
            Leave the bounds of memory accesses to the engine's guard pages instead of checking \
            them in software. Faster, but the code then only runs in an engine that reserves \
            them, which rules out a platform without mprotect, a sanitizer build and token \
            threading.
            """)
    var guardedMemory = false

    @Flag(
        help: """
            Compile the data addresses the linker filled in as literals instead of reading them \
            from the link table. Faster where code reaches much data at fixed addresses, but a \
            function referring to data then only runs natively in builds of the module where that \
            data did not move.
            """)
    var fixedDataAddresses = false

    @Option(
        name: .customLong("match"),
        help: """
            Report how many functions of this module would run the compiled code: another build \
            of the same module, or another module linking the same libraries. With \
            `<module>,<profile>`, also the share of the profiled time they account for. Repeatable.
            """)
    var matchPaths: [String] = []

    package init() {}

    package func run() throws {
        let url = URL(fileURLWithPath: path)
        let bytes = try [UInt8](Data(contentsOf: url))
        let name = self.name ?? Self.typeName(from: url.deletingPathExtension().lastPathComponent)
        let selection: AOTSelection
        if let profile {
            selection = .profile(
                try AOTProfile(text: String(contentsOfFile: profile, encoding: .utf8)),
                coverage: profileCoverage, codeSizeLimit: profileCodeLimit)
        } else if let namePrefix {
            selection = .namePrefix(namePrefix)
        } else if !functions.isEmpty {
            selection = .functions(Set(functions))
        } else if all {
            selection = .all
        } else {
            selection = .automatic
        }
        let result = try generateAOT(
            module: bytes,
            options: AOTOptions(
                name: name, selection: selection, chargesFuel: fuel, guardsMemory: guardedMemory,
                relocatesData: !fixedDataAddresses))
        let directory = URL(fileURLWithPath: outputDir)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(result.strippedModule).write(to: directory.appendingPathComponent("\(name).stripped.wasm"))
        try result.swiftSource.write(to: directory.appendingPathComponent("\(name).swift"), atomically: true, encoding: .utf8)
        for warning in result.warnings {
            print("warning: \(warning)")
        }
        print("Compiled \(result.compiledFunctions.count) functions to \(name).swift")
        for (index, reason) in result.skippedFunctions {
            print("  function \(index) stays in the interpreter: \(reason)")
        }
        for argument in matchPaths {
            let parts = argument.split(separator: ",", maxSplits: 1).map(String.init)
            let path = parts[0]
            let other = try [UInt8](Data(contentsOf: URL(fileURLWithPath: path)))
            let clock = ContinuousClock()
            let start = clock.now
            let matches = try result.matches(in: other)
            let elapsed = start.duration(to: clock.now)
            var line = "\(path): \(matches.count) functions would run the \(result.compiledFunctions.count) compiled ones"
            let milliseconds = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
            line += " (parsed and matched in \(milliseconds) ms)"
            if parts.count > 1 {
                let profile = try AOTProfile(text: String(contentsOfFile: parts[1], encoding: .utf8))
                let native = Set(matches.map(\.function))
                let total = profile.functions.values.reduce(0) { $0 + $1.selfTime }
                let covered = profile.functions.filter { native.contains($0.key) }.values.reduce(0) { $0 + $1.selfTime }
                let share = total == 0 ? 0 : Double(covered) / Double(total) * 100
                line += ", covering \((share * 10).rounded() / 10)% of its profiled time"
            }
            print(line)
        }
    }

    /// A Swift type name derived from a file name: letters and digits, starting with a letter.
    static func typeName(from fileName: String) -> String {
        let parts = fileName.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        var name = parts.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
        if name.first?.isLetter != true { name = "Module" + name }
        return name
    }
}
