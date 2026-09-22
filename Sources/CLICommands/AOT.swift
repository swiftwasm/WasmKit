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
            stay in the interpreter.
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

    package init() {}

    package func run() throws {
        let url = URL(fileURLWithPath: path)
        let bytes = try [UInt8](Data(contentsOf: url))
        let name = self.name ?? Self.typeName(from: url.deletingPathExtension().lastPathComponent)
        let selection: AOTSelection
        if let namePrefix {
            selection = .namePrefix(namePrefix)
        } else if !functions.isEmpty {
            selection = .functions(Set(functions))
        } else {
            selection = .all
        }
        let result = try generateAOT(module: bytes, options: AOTOptions(name: name, selection: selection))
        let directory = URL(fileURLWithPath: outputDir)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(result.strippedModule).write(to: directory.appendingPathComponent("\(name).stripped.wasm"))
        try result.swiftSource.write(to: directory.appendingPathComponent("\(name).swift"), atomically: true, encoding: .utf8)
        print("Compiled \(result.compiledFunctions.count) functions to \(name).swift")
        for (index, reason) in result.skippedFunctions {
            print("  function \(index) stays in the interpreter: \(reason)")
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
