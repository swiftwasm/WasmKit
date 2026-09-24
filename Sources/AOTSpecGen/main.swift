// Generates precompiled code for the modules of WAST scripts, so that the spec tests can run
// through code `wasmkit aot` compiled. Used by the `GenerateAOTSpecTests` build plugin.
//
//     AOTSpecGen spec <file.wast> --output <file.swift> --prefix <TypePrefix> [--guarded-memory]

//     AOTSpecGen registry --output <file.swift> <TypePrefix>...
//
// Every function the generator supports is compiled, except in a script under a directory named
// `aot`, where only functions named `$aot_...` are, so that the script exercises calls between
// compiled and interpreted code. In a script under `aot-relink`, only the first module with
// `$aot_...` functions (the baseline) gets code; each later one is loaded whole with the
// baseline's code, and exactly its functions named `$aot_...` must then run natively.

import Foundation
import WAT
import WASTRunner
import WasmKitAOT
import WasmParser

@_spi(AOT) import WasmKit

struct Failure: Error, CustomStringConvertible {
    let description: String
}

func option(_ name: String, in arguments: inout [String]) throws -> String {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else {
        throw Failure(description: "missing \(name)")
    }
    let value = arguments[index + 1]
    arguments.removeSubrange(index...index + 1)
    return value
}

/// The modules of a script that the runner instantiates, as the bytes the runner encodes them to.
func modules(in path: String, features: WasmFeatureSet) throws -> [(bytes: [UInt8], named: [UInt8]?)] {
    let text = try String(contentsOfFile: path, encoding: .utf8)
    var wast = try parseWAST(text, features: features)
    var result: [(bytes: [UInt8], named: [UInt8]?)] = []
    func add(_ source: ModuleSource) {
        switch source {
        case .text(let wat):
            if let bytes = try? wat.encode() {
                result.append((bytes, try? wat.encode(options: EncodeOptions(nameSection: true))))
            }
        case .binary(let bytes):
            result.append((bytes, bytes))
        case .quote(let text):
            if let bytes = try? wat2wasm(String(decoding: text, as: UTF8.self)) {
                result.append((bytes, nil))
            }
        }
    }
    do {
        while let (directive, _) = try wast.nextDirective() {
            switch directive {
            case .module(let module): add(module.source)
            case .assertTrap(.wat(let wat), _), .assertReturn(.wat(let wat), _),
                .assertException(.wat(let wat)), .assertUnlinkable(let wat, _):
                add(.text(wat))
            default: break
            }
        }
    } catch {
        // The runner reports the script's parse error itself.
    }
    return result
}

/// The names of the functions of `bytes`, from its name section.
func functionNames(_ bytes: [UInt8], features: WasmFeatureSet) -> [UInt32: String] {
    var parser = Parser(bytes: bytes, features: features)
    while let payload = try? parser.parseNext() {
        guard case .customSection(let section) = payload, section.name == "name" else { continue }
        var names = NameSectionParser(stream: StaticByteStreamSource(bytes: section.bytes))
        for case .functions(let functions) in (try? names.parseAll()) ?? [] {
            return functions
        }
    }
    return [:]
}

func generateSpec(path: String, output: String, prefix: String, guardsMemory: Bool) throws {
    let rootPath = URL(fileURLWithPath: path).deletingLastPathComponent().path
    let features = spectestFeatures(rootPath: rootPath)
    let isMixed = URL(fileURLWithPath: rootPath).lastPathComponent == "aot"
    let isRelink = URL(fileURLWithPath: rootPath).lastPathComponent == "aot-relink"
    var baseline: String?
    var entries: [String] = []
    var sources: [String] = []
    var seen: Set<UInt64> = []
    let chargesFuel = spectestMetersFuel(rootPath: rootPath)
    let found = try modules(in: path, features: features)
    for (bytes, named) in found {
        let hash = bytes.withUnsafeBytes { wasmKitAOTModuleHash($0) }
        guard seen.insert(hash).inserted else { continue }
        let name = "\(prefix)_M\(entries.count)"
        if isRelink {
            let names = named.map { functionNames($0, features: features) } ?? [:]
            let native = names.filter { $0.value.hasPrefix("aot_") }.keys.sorted()
            if native.isEmpty { continue }
            if let baseline {
                let list = native.map(String.init).joined(separator: ", ")
                entries.append(
                    "        (0x\(String(hash, radix: 16)), \"\(Data(bytes).base64EncodedString())\", \(baseline).self, [\(list)]),")
                continue
            }
            baseline = name
        }
        var selection = AOTSelection.all
        if isMixed {
            guard let named,
                let chosen = try? generateAOT(
                    module: named, features: features, options: AOTOptions(name: name, selection: .namePrefix("aot_")))
            else { continue }
            selection = .functions(Set(chosen.compiledFunctions))
        }
        guard
            let result = try? generateAOT(
                module: bytes, features: features,
                options: AOTOptions(
                    name: name, selection: selection, emitsImports: false, chargesFuel: chargesFuel,
                    guardsMemory: guardsMemory)),
            !result.compiledFunctions.isEmpty
        else { continue }
        entries.append(
            "        (0x\(String(hash, radix: 16)), \"\(Data(result.strippedModule).base64EncodedString())\", \(name).self, nil),")
        sources.append(result.swiftSource)
    }
    let file = """
        // Generated by AOTSpecGen from \(URL(fileURLWithPath: path).lastPathComponent). Do not edit.

        @_spi(AOT) import WasmKit

        enum \(prefix) {
            static let wastPath = "\(path)"
            /// Whether the code leaves its bounds checks to the engine's guard pages.
            static let guardsMemory = \(guardsMemory)
            /// The hash of each original module, the module to load in its place in base64 (its
            /// stripped module, or itself for a later build of a baseline), its code, and the
            /// functions that must then run natively, where that is checked.
            nonisolated(unsafe) static let modules: [AOTSpecModule] = [
        \(entries.joined(separator: "\n"))
            ]
        }

        \(sources.joined(separator: "\n"))
        """
    try file.write(toFile: output, atomically: true, encoding: .utf8)
}

func generateRegistry(output: String, prefixes: [String]) throws {
    let file = """
        // Generated by AOTSpecGen. Do not edit.

        @_spi(AOT) import WasmKit

        typealias AOTSpecModule = (hash: UInt64, bytes: String, code: any PrecompiledCode.Type, native: [UInt32]?)

        enum AOTSpecRegistry {
            nonisolated(unsafe) static let scripts: [(wastPath: String, guardsMemory: Bool, modules: [AOTSpecModule])] = [
        \(prefixes.map { "        (\($0).wastPath, \($0).guardsMemory, \($0).modules)," }.joined(separator: "\n"))
            ]
        }

        """
    try file.write(toFile: output, atomically: true, encoding: .utf8)
}

var arguments = Array(CommandLine.arguments.dropFirst())
do {
    guard !arguments.isEmpty else { throw Failure(description: "usage: AOTSpecGen spec|registry ...") }
    switch arguments.removeFirst() {
    case "spec":
        let output = try option("--output", in: &arguments)
        let prefix = try option("--prefix", in: &arguments)
        var guardsMemory = false
        if let index = arguments.firstIndex(of: "--guarded-memory") {
            arguments.remove(at: index)
            guardsMemory = true
        }
        guard let path = arguments.first else { throw Failure(description: "missing the WAST script") }
        try generateSpec(path: path, output: output, prefix: prefix, guardsMemory: guardsMemory)
    case "registry":
        let output = try option("--output", in: &arguments)
        try generateRegistry(output: output, prefixes: arguments)
    case let command:
        throw Failure(description: "unknown command \(command)")
    }
} catch {
    FileHandle.standardError.write(Data("AOTSpecGen: \(error)\n".utf8))
    exit(1)
}
