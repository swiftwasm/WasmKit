// `wasmkit-aot`, the tool the `WasmKitAOTPlugin` build plugin runs. It does what `wasmkit aot`
// does, without depending on the rest of the command line tool.
//
//     wasmkit-aot <input.wasm> --output-dir <dir> [--name <Name>] [--options <file.aot.json>]
//                 [--bundle-resource]
//
// The options file is a JSON object; every key is optional:
//
//     {"name": "Hello", "profile": "hello.aotprofile", "all": false, "fuel": false,
//      "functions": [3, 7], "namePrefix": "hot_"}
//
// `profile` (relative to the options file) compiles the hot functions of a profile written by
// `wasmkit run --aot-profile`; `all` compiles every function the generator supports; `functions`
// and `namePrefix` pick functions by index or name; `fuel` charges fuel as the interpreter does. With none of them, a module with up to 256 KiB
// of code is compiled entirely and a larger one not at all, with a warning.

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

    var selection = AOTSelection.automatic
    var chargesFuel = false
    var guardsMemory = false
    var relocatesData = true
    if let optionsPath {
        let optionsURL = URL(fileURLWithPath: optionsPath)
        let data = try Data(contentsOf: optionsURL)
        guard let options = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure(description: "\(optionsPath) must hold a JSON object")
        }
        if let value = options["name"] as? String { name = value }
        if options["all"] as? Bool == true { selection = .all }
        if options["fuel"] as? Bool == true { chargesFuel = true }
        if options["guardedMemory"] as? Bool == true { guardsMemory = true }
        if options["fixedDataAddresses"] as? Bool == true { relocatesData = false }
        if let value = options["functions"] as? [Int] { selection = .functions(Set(value.map(UInt32.init))) }
        if let value = options["namePrefix"] as? String { selection = .namePrefix(value) }
        if let value = options["profile"] as? String {
            let profileURL = optionsURL.deletingLastPathComponent().appendingPathComponent(value)
            selection = .profile(try AOTProfile(text: String(contentsOf: profileURL, encoding: .utf8)))
        }
    }
    let typeName = name ?? typeName(from: input.deletingPathExtension().lastPathComponent)
    let bytes = try [UInt8](Data(contentsOf: input))
    let result = try generateAOT(
        module: bytes,
        options: AOTOptions(
            name: typeName, selection: selection, bundlesStrippedModule: bundlesResource,
            chargesFuel: chargesFuel, guardsMemory: guardsMemory, relocatesData: relocatesData)
    )
    let directory = URL(fileURLWithPath: outputDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data(result.strippedModule).write(to: directory.appendingPathComponent("\(typeName).stripped.wasm"))
    try result.swiftSource.write(to: directory.appendingPathComponent("\(typeName).swift"), atomically: true, encoding: .utf8)
    for warning in result.warnings {
        print("warning: wasmkit-aot: \(input.lastPathComponent): \(warning)")
    }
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
