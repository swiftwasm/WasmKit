// `wasmkit-aot`, the tool the `WasmKitAOTPlugin` build plugin runs. It does what `wasmkit aot`
// does, without depending on the rest of the command line tool.
//
//     wasmkit-aot <input.wasm> --output-dir <dir> [--name <Name>] [--options <file.aot.json>]
//                 [--bundle-resource]
//
// The options file is a JSON object; every key is optional:
//
//     {"name": "Hello", "functions": [3, 7], "namePrefix": "hot_"}
//
// With neither `functions` nor `namePrefix`, every function the generator supports is compiled.

import Foundation
import WasmKitAOT

struct Failure: Error, CustomStringConvertible {
    let description: String
}

func run() throws {
    var arguments = Array(CommandLine.arguments.dropFirst())
    func take(_ name: String) throws -> String? {
        guard let index = arguments.firstIndex(of: name) else { return nil }
        guard index + 1 < arguments.count else { throw Failure(description: "\(name) needs a value") }
        defer { arguments.removeSubrange(index...index + 1) }
        return arguments[index + 1]
    }
    let outputDirectory = try take("--output-dir") ?? "."
    var name = try take("--name")
    let optionsPath = try take("--options")
    let bundlesResource = arguments.contains("--bundle-resource")
    arguments.removeAll { $0 == "--bundle-resource" }
    guard arguments.count == 1 else { throw Failure(description: "usage: wasmkit-aot <input.wasm> --output-dir <dir> ...") }
    let input = URL(fileURLWithPath: arguments[0])

    var selection = AOTSelection.all
    if let optionsPath {
        let data = try Data(contentsOf: URL(fileURLWithPath: optionsPath))
        guard let options = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure(description: "\(optionsPath) must hold a JSON object")
        }
        if let value = options["name"] as? String { name = value }
        if let value = options["functions"] as? [Int] { selection = .functions(Set(value.map(UInt32.init))) }
        if let value = options["namePrefix"] as? String { selection = .namePrefix(value) }
    }
    let typeName = name ?? typeName(from: input.deletingPathExtension().lastPathComponent)
    let bytes = try [UInt8](Data(contentsOf: input))
    let result = try generateAOT(
        module: bytes,
        options: AOTOptions(name: typeName, selection: selection, bundlesStrippedModule: bundlesResource)
    )
    let directory = URL(fileURLWithPath: outputDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data(result.strippedModule).write(to: directory.appendingPathComponent("\(typeName).stripped.wasm"))
    try result.swiftSource.write(to: directory.appendingPathComponent("\(typeName).swift"), atomically: true, encoding: .utf8)
    for (index, reason) in result.skippedFunctions {
        print("wasmkit-aot: function \(index) stays in the interpreter: \(reason)")
    }
}

/// A Swift type name derived from a file name: letters and digits, starting with a letter.
func typeName(from fileName: String) -> String {
    let parts = fileName.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
    var name = parts.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
    if name.first?.isLetter != true { name = "Module" + name }
    return name
}

do {
    try run()
} catch {
    FileHandle.standardError.write(Data("wasmkit-aot: \(error)\n".utf8))
    exit(1)
}
