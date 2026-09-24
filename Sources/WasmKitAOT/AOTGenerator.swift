// The generator behind `wasmkit aot`.
//
// Given a module, it compiles the bodies of the selected functions to Swift and writes two
// artifacts: the Swift source, and the module with those bodies replaced by a placeholder that
// traps (the "stripped" module). Everything else in the module, data segments included, is copied
// byte for byte, so the runtime keeps loading it with its ordinary parser. The Swift source pairs
// with the stripped module through a hash of its bytes; see `PrecompiledCode` in WasmKit for the
// runtime side.
//
// A function whose body uses something the generator does not compile yet is left to the
// interpreter, which is why supporting an instruction is a performance question rather than a
// correctness one.

import WasmParser
import WasmTypes

@_spi(AOT) import WasmKit

/// Which functions to compile.
public enum AOTSelection: Sendable {
    /// Every function the generator supports, if the module has at most ``automaticLimit`` bytes
    /// of code; otherwise none, with a warning to record a profile.
    case automatic
    /// Every function the generator supports.
    case all
    /// The functions with these indices (imports included in the numbering).
    case functions(Set<UInt32>)
    /// The functions whose name in the name section starts with this prefix.
    case namePrefix(String)
    /// The functions that account for `coverage` of the profiled time, and the callees they call
    /// often, up to `codeSizeLimit` bytes of Wasm code.
    case profile(AOTProfile, coverage: Double = 0.95, codeSizeLimit: Int = 1 << 20)
}

/// Options of ``generateAOT(module:features:options:)``.
public struct AOTOptions: Sendable {
    /// The name of the generated Swift type conforming to `PrecompiledCode`.
    public var name: String
    public var selection: AOTSelection
    /// Whether the source starts with its `import`; off to concatenate several into one file.
    public var emitsImports: Bool
    /// Whether the stripped module is bundled as a resource of the target the code is compiled
    /// in, as `WasmKitAOTPlugin` does. The generated type then gets a `module()` that loads it.
    public var bundlesStrippedModule: Bool
    /// Whether the code charges fuel, for an engine with `EngineConfiguration.fuelMetering`. It
    /// charges exactly what the interpreter would.
    public var chargesFuel: Bool
    /// Whether memory accesses are left to the engine's guard pages instead of checking their
    /// bounds in software, which is faster but only runs in an engine that provides them; see
    /// `AOTGuardedMemory` in WasmKit.
    public var guardsMemory: Bool

    public init(
        name: String, selection: AOTSelection = .automatic, emitsImports: Bool = true,
        bundlesStrippedModule: Bool = false, chargesFuel: Bool = false, guardsMemory: Bool = false
    ) {
        self.name = name
        self.selection = selection
        self.emitsImports = emitsImports
        self.bundlesStrippedModule = bundlesStrippedModule
        self.chargesFuel = chargesFuel
        self.guardsMemory = guardsMemory
    }
}

/// The outcome of ``generateAOT(module:features:options:)``.
public struct AOTResult: Sendable {
    /// The module with the compiled bodies replaced, to be loaded with `parseWasm(bytes:precompiled:)`.
    public var strippedModule: [UInt8]
    /// The Swift source of the `PrecompiledCode` type.
    public var swiftSource: String
    /// The indices of the functions compiled to Swift.
    public var compiledFunctions: [UInt32]
    /// The selected functions left to the interpreter, with the reason.
    public var skippedFunctions: [(index: UInt32, reason: String)]
    /// Things the user should know about the selection.
    public var warnings: [String] = []
}

/// An error that stops the generator.
public struct AOTGeneratorError: Error, CustomStringConvertible {
    public let description: String
    init(_ description: String) { self.description = description }
}

/// Compiles functions of `bytes` ahead of time into Swift.
public func generateAOT(module bytes: [UInt8], features: WasmFeatureSet = .default, options: AOTOptions) throws -> AOTResult {
    // The runtime never sees the bodies that get compiled, so validate them here, with the same
    // validator the interpreter uses.
    try validateFunctionBodies(of: parseWasm(bytes: bytes, features: features))

    let info = try ModuleInfo(bytes: bytes, features: features)
    var compiled: [UInt32: String] = [:]
    var skipped: [(index: UInt32, reason: String)] = []
    #if Interpreter
        let selection = options.selection
    #else
        // Built without the interpreter, so is the application the code goes into: every function
        // has to be compiled.
        let selection = AOTSelection.all
    #endif
    let (candidateSet, warning) = selection.candidates(in: info)
    let candidates = candidateSet.sorted()
    // Which functions end up compiled decides how calls to them are emitted, and a function can
    // only be kept when its body compiles. Iterate until no call target changes status.
    var selected = Set(candidates)
    var signatures: Set<FunctionType> = []
    var leaves: Set<UInt32> = []
    var frameSizes: [UInt32: Int] = [:]
    while true {
        compiled = [:]
        signatures = []
        leaves = []
        frameSizes = [:]
        var failed: [(index: UInt32, reason: String)] = []
        for index in candidates where selected.contains(index) {
            var emitter = FunctionEmitter(
                info: info, functionIndex: index, compiled: selected, chargesFuel: options.chargesFuel,
                guardsMemory: options.guardsMemory)
            do {
                do {
                    compiled[index] = try emitter.emit()
                } catch let error as UnsupportedFeature where error.retryPlainly {
                    // The body's `switch` turned out to need a jump into one of its arms, so it
                    // is compiled again with the chain of blocks left as it stands.
                    emitter = FunctionEmitter(
                        info: info, functionIndex: index, compiled: selected,
                        chargesFuel: options.chargesFuel, guardsMemory: options.guardsMemory,
                        recognisesSwitches: false)
                    compiled[index] = try emitter.emit()
                }
                signatures.formUnion(emitter.indirectSignatures)
                if emitter.isLeaf { leaves.insert(index) }
                frameSizes[index] = emitter.frameSizeEstimate
            } catch {
                failed.append((index, error.reason))
            }
        }
        if failed.isEmpty { break }
        skipped += failed
        selected.subtract(failed.map(\.index))
    }
    // A function that calls nothing cannot recurse, so it does not check the machine stack; the
    // functions that do reserve room for one such frame on top of their own.
    let leafSlack = leaves.compactMap { frameSizes[$0] }.max() ?? 0
    for (index, source) in compiled {
        let check = FunctionEmitter.stackCheck(
            isLeaf: leaves.contains(index), frameSize: frameSizes[index] ?? 0, leafSlack: leafSlack)
        compiled[index] = source.split(separator: FunctionEmitter.stackCheckPlaceholder, omittingEmptySubsequences: false)
            .joined(separator: check)
    }

    #if !Interpreter
        if !skipped.isEmpty {
            let reasons = skipped.map { "function \($0.index): \($0.reason)" }.joined(separator: "; ")
            throw AOTGeneratorError(
                "WasmKit is built without the Interpreter trait, so every function has to be compiled, but "
                    + "these cannot be yet: \(reasons)")
        }
    #endif
    let compiledIndices = compiled.keys.sorted()
    let stripped = try strip(bytes, compiled: Set(compiledIndices), info: info)
    let hash = stripped.withUnsafeBytes { wasmKitAOTModuleHash($0) }
    let source = SourceWriter.file(
        name: options.name, info: info, hash: hash, emitsImports: options.emitsImports,
        bundlesStrippedModule: options.bundlesStrippedModule, chargesFuel: options.chargesFuel,
        guardsMemory: options.guardsMemory,
        functions: compiledIndices.map { ($0, compiled[$0]!) },
        dispatchers: FunctionEmitter.dispatchers(info: info, compiled: Set(compiledIndices), signatures: signatures)
    )
    return AOTResult(
        strippedModule: stripped, swiftSource: source,
        compiledFunctions: compiledIndices, skippedFunctions: skipped.sorted { $0.index < $1.index },
        warnings: warning.map { [$0] } ?? []
    )
}

/// Validates every function body with the interpreter's translator, which is also its validator
/// and is compiled even without the Interpreter trait.
private func validateFunctionBodies(of module: Module) throws {
    try module.validateAllFunctionBodies()
}

/// What the generator needs to know about the module, read with WasmParser.
struct ModuleInfo {
    var types: [FunctionType] = []
    /// The type index of every function, imports first.
    var functionTypeIndices: [UInt32] = []
    var importedFunctionCount = 0
    var globalTypes: [GlobalType] = []
    var memories: [MemoryType] = []
    var tables: [TableType] = []
    var codes: [Code] = []
    var names: [UInt32: String] = [:]

    init(bytes: [UInt8], features: WasmFeatureSet) throws {
        var parser = Parser(bytes: bytes, features: features)
        var definedTypeIndices: [UInt32] = []
        var definedGlobals: [GlobalType] = []
        var definedMemories: [MemoryType] = []
        var definedTables: [TableType] = []
        while let payload = try parser.parseNext() {
            switch payload {
            case .typeSection(let types): self.types = types
            case .importSection(let imports):
                for entry in imports {
                    switch entry.descriptor {
                    case .function(let typeIndex):
                        functionTypeIndices.append(typeIndex)
                        importedFunctionCount += 1
                    case .global(let type): globalTypes.append(type)
                    case .memory(let type): memories.append(type)
                    case .table(let type): tables.append(type)
                    case .tag: break
                    }
                }
            case .functionSection(let indices): definedTypeIndices = indices
            case .globalSection(let globals): definedGlobals = globals.map(\.type)
            case .memorySection(let memories): definedMemories = memories.map(\.type)
            case .tableSection(let tables): definedTables = tables.map(\.type)
            case .codeSection(let codes): self.codes = codes
            case .customSection(let section) where section.name == "name":
                var nameParser = NameSectionParser(stream: StaticByteStreamSource(bytes: section.bytes))
                // Names are only used for comments and name-based selection.
                for case .functions(let names) in (try? nameParser.parseAll()) ?? [] {
                    self.names = names
                }
            default: break
            }
        }
        functionTypeIndices += definedTypeIndices
        globalTypes += definedGlobals
        memories += definedMemories
        tables += definedTables
    }

    func isTable64(_ index: UInt32) -> Bool {
        tables[Int(index)].limits.isMemory64
    }

    var definedFunctionIndices: Range<UInt32> {
        UInt32(importedFunctionCount)..<UInt32(functionTypeIndices.count)
    }

    func functionType(_ index: UInt32) -> FunctionType {
        types[Int(functionTypeIndices[Int(index)])]
    }

    func code(_ index: UInt32) -> Code {
        codes[Int(index) - importedFunctionCount]
    }
}

// MARK: - Stripping

/// The body a compiled function gets in the stripped module: no locals, `unreachable`, `end`.
private let placeholderBody: [UInt8] = [0x00, 0x00, 0x0B]

/// Replaces the bodies of `compiled` with the placeholder and appends the `wasmkit.aot` section.
func strip(_ bytes: [UInt8], compiled: Set<UInt32>, info: ModuleInfo) throws -> [UInt8] {
    var reader = ByteReader(bytes: bytes, offset: 8)
    var output = Array(bytes[0..<8])
    while !reader.isAtEnd {
        let sectionStart = reader.offset
        let id = try reader.byte()
        let size = Int(try reader.leb())
        let contentStart = reader.offset
        guard contentStart + size <= bytes.count else { throw AOTGeneratorError("section extends past the end of the module") }
        if id == 10 {
            var body = ByteReader(bytes: bytes, offset: contentStart)
            let count = try body.leb()
            var content = leb(count)
            for i in 0..<Int(count) {
                let entrySize = Int(try body.leb())
                let entryStart = body.offset
                body.offset += entrySize
                if compiled.contains(UInt32(info.importedFunctionCount + i)) {
                    content += leb(UInt64(placeholderBody.count)) + placeholderBody
                } else {
                    content += leb(UInt64(entrySize)) + bytes[entryStart..<entryStart + entrySize]
                }
            }
            output += [id] + leb(UInt64(content.count)) + content
        } else {
            output += bytes[sectionStart..<contentStart + size]
        }
        reader.offset = contentStart + size
    }
    // The marker: format version 1, then the number of compiled functions.
    let name = Array("wasmkit.aot".utf8)
    let payload = leb(UInt64(name.count)) + name + [1] + leb(UInt64(compiled.count))
    output += [0] + leb(UInt64(payload.count)) + payload
    return output
}

private struct ByteReader {
    let bytes: [UInt8]
    var offset: Int

    var isAtEnd: Bool { offset >= bytes.count }

    mutating func byte() throws -> UInt8 {
        guard offset < bytes.count else { throw AOTGeneratorError("unexpected end of module") }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func leb() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            let b = try byte()
            result |= UInt64(b & 0x7f) << shift
            if b & 0x80 == 0 { return result }
            shift += 7
            guard shift < 64 else { throw AOTGeneratorError("LEB128 value is too long") }
        }
    }
}

private func leb(_ value: UInt64) -> [UInt8] {
    var value = value
    var bytes: [UInt8] = []
    repeat {
        var b = UInt8(value & 0x7f)
        value >>= 7
        if value != 0 { b |= 0x80 }
        bytes.append(b)
    } while value != 0
    return bytes
}

// MARK: - Source file

enum SourceWriter {
    static func file(
        name: String, info: ModuleInfo, hash: UInt64, emitsImports: Bool, bundlesStrippedModule: Bool,
        chargesFuel: Bool, guardsMemory: Bool, functions: [(UInt32, String)], dispatchers: [String]
    ) -> String {
        let namespace = "_\(name)Functions"
        var out = """
            // Generated by `wasmkit aot`. Do not edit.
            //
            // \(functions.count) of \(info.definedFunctionIndices.count) functions are compiled to Swift; the rest run in the
            // interpreter. Load the stripped module generated alongside with `\(name).module(bytes:)`.


            """
        if emitsImports {
            out += "@_spi(AOT) import WasmKit\n"
            if bundlesStrippedModule {
                out += "#if canImport(Foundation)\n    import Foundation\n#endif\n"
            }
            out += "\n"
        }
        out += """
            public enum \(name): PrecompiledCode {
                public static var moduleHash: UInt64 { 0x\(String(hash, radix: 16)) }
                public static var chargesFuel: Bool { \(chargesFuel) }
                public static var requiresGuardedMemory: Bool { \(guardsMemory) }
                public static var functions: [PrecompiledFunction] {
                    _ = AOTABI.v1
                    return [

            """
        for (index, _) in functions {
            // A closure literal rather than the function itself, which Swift 5 mode would warn
            // about converting to `@Sendable`.
            out += "            PrecompiledFunction(index: \(index)) { try \(namespace).e\(index)($0, $1) },\n"
        }
        out += """
                    ]
                }

                /// Parses the stripped module generated together with this code.
                public static func module(bytes: [UInt8]) throws -> Module {
                    try parseWasm(bytes: bytes, precompiled: \(name).self)
                }
            }


            """
        if bundlesStrippedModule {
            out += """
                #if canImport(Foundation)
                    extension \(name) {
                        /// Loads the stripped module bundled as a resource together with this code.
                        public static func module() throws -> Module {
                            guard let url = Bundle.module.url(forResource: "\(name).stripped", withExtension: "wasm") else {
                                throw CocoaError(.fileNoSuchFile)
                            }
                            return try module(bytes: [UInt8](Data(contentsOf: url)))
                        }
                    }
                #endif


                """
        }
        out += """
            fileprivate enum \(namespace) {

            """
        for (_, source) in functions {
            out += source
        }
        for dispatcher in dispatchers {
            out += dispatcher
        }
        out += "}\n"
        return out
    }
}
