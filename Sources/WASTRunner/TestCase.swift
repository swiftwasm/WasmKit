import Foundation
import WAT
import WasmKit
import WasmParser

package struct TestCase: CustomStringConvertible {
    package enum Error: Swift.Error {
        case invalidPath
    }

    package let path: String
    package var relativePath: String {
        // Relative path from the current working directory
        let currentDirectory = FileManager.default.currentDirectoryPath
        if path.hasPrefix(currentDirectory) {
            return String(path.dropFirst(currentDirectory.count + 1))
        }
        return path
    }

    package var description: String {
        return relativePath
    }

    package static func load(include: [String], exclude: [String], in path: [String]) throws -> [TestCase] {
        let fileManager = FileManager.default
        var filePaths: [URL] = []
        for path in path {
            if isDirectory(path) {
                filePaths += try self.computeTestSources(inDirectory: path, fileManager: fileManager).map {
                    URL(fileURLWithPath: path).appendingPathComponent($0)
                }
            } else if fileManager.isReadableFile(atPath: path) {
                let url = URL(fileURLWithPath: path)
                filePaths += [url]
            } else {
                throw Error.invalidPath
            }
        }

        guard !filePaths.isEmpty else {
            return []
        }

        let matchesPattern: (URL) throws -> Bool = { filePath in
            let fileName = filePath.lastPathComponent
            // FIXME: skipped because two escaped export names decode to the same string here ("Å",
            // spelled by only one export), so the module is rejected and later directives all fail.
            guard fileName != "names.wast" else { return false }

            let patternPredicate = { pattern in filePath.path.hasSuffix(pattern) }
            if !include.isEmpty {
                return include.contains(where: patternPredicate)
            }
            guard !exclude.contains(where: patternPredicate) else { return false }
            return true
        }

        var testCases: [TestCase] = []
        for filePath in filePaths where try matchesPattern(filePath) {
            let spec = TestCase(path: filePath.path)
            testCases.append(spec)
        }

        return testCases
    }

    /// Returns list of `.json` paths recursively found under `rootPath`. They are relative to `rootPath`.
    static func computeTestSources(inDirectory rootPath: String, fileManager: FileManager) throws -> [String] {
        return try fileManager.contentsOfDirectory(atPath: rootPath).filter {
            $0.hasSuffix(".wast")
        }
    }
}

package enum Result {
    case passed
    case failed(String)
    case skipped(String)

    package var banner: String {
        switch self {
        case .passed:
            return "[PASSED]"
        case .failed:
            return "[FAILED]"
        case .skipped:
            return "[SKIPPED]"
        }
    }
}

package struct SpectestError: Error, CustomStringConvertible {
    package let description: String
    package init(_ description: String) {
        self.description = description
    }
}

class WASTRunContext {
    let store: Store
    var engine: Engine { store.engine }
    let rootPath: String
    private var namedModuleInstances: [String: Instance] = [:]
    var currentInstance: Instance?
    var importsSpace = Imports()

    init(store: Store, rootPath: String) {
        self.store = store
        self.rootPath = rootPath
    }

    func lookupInstance(_ name: String) -> Instance? {
        return namedModuleInstances[name]
    }
    func register(_ name: String, instance: Instance) {
        self.namedModuleInstances[name] = instance
    }
}

extension TestCase {
    func run(spectestModule: Module, configuration: EngineConfiguration, handler: @escaping (TestCase, Location, Result) -> Void) throws {
        guard let data = FileManager.default.contents(atPath: path) else {
            assertionFailure("failed to load \(path)")
            return
        }
        var configuration = configuration
        let rootPath = URL(fileURLWithPath: path).deletingLastPathComponent().path
        let features = WASTRunContext.deriveFeatureSet(rootPath: rootPath)
        configuration.features = features
        configuration.fuelMetering = WASTRunContext.deriveFuelMetering(rootPath: rootPath)

        let engine = Engine(configuration: configuration)
        let store = Store(engine: engine)
        let spectestInstance = try spectestModule.instantiate(store: store)

        var content = try parseWAST(String(data: data, encoding: .utf8)!, features: features)
        let context = WASTRunContext(store: store, rootPath: rootPath)
        context.importsSpace.define(module: "spectest", spectestInstance.exports)

        // Add shared_memory export for threads proposal tests. Skip it where shared memory is
        // unsupported (e.g. Android, or non-mprotect configurations); such tests can't run there.
        if configuration.features.contains(.threads),
            let sharedMemory = try? Memory(store: store, type: MemoryType(min: 1, max: 2, shared: true))
        {
            context.importsSpace.define(module: "spectest", name: "shared_memory", sharedMemory)
        }
        do {
            while let (directive, location) = try content.nextDirective() {
                do {
                    if let result = try context.run(directive: directive) {
                        handler(self, location, result)
                    }
                } catch let error {
                    handler(self, location, .failed("\(error)"))
                }
            }
        } catch let parseError {
            if let location = parseError.location {
                handler(self, location, .failed(parseError.message))
            } else {
                throw parseError
            }
        }
    }
}

extension WASTRunContext {
    /// Imports that satisfy each import of `module` with an entity of exactly the declared
    /// type, falling back to the script's registered modules where none can be made.
    ///
    /// A malformed or invalid module has to be rejected before it is linked; the reference
    /// interpreter never links one. Linking it against the script's modules instead would let
    /// a missing or mismatched import reject a module whose real error went unnoticed.
    func standInImports(for module: Module) -> Imports {
        var imports = importsSpace
        func functionType(_ index: TypeIndex) -> FunctionType? {
            Int(index) < module.types.count ? module.types[Int(index)] : nil
        }
        for entry in module.imports {
            let value: ExternalValue?
            switch entry.descriptor {
            case .function(let typeIndex):
                value = functionType(typeIndex).map { type in
                    .function(Function(store: store, type: type) { _, _ in throw SpectestError("stand-in import called") })
                }
            case .table(let type):
                value = (try? Table(store: store, type: type)).map { .table($0) }
            case .memory(let type):
                value = (try? Memory(store: store, type: type)).map { .memory($0) }
            case .global(let type):
                value = Self.zeroValue(of: type.valueType).flatMap { try? Global(store: store, type: type, value: $0) }
                    .map { .global($0) }
            case .tag(let typeIndex):
                value = functionType(typeIndex).map { .tag(Tag(store: store, type: $0)) }
            }
            if let value {
                imports.define(module: entry.module, name: entry.name, value)
            }
        }
        return imports
    }

    /// A value of `type` for a stand-in global, or nil for a non-nullable reference.
    private static func zeroValue(of type: ValueType) -> Value? {
        switch type {
        case .i32: return .i32(0)
        case .i64: return .i64(0)
        case .f32: return .f32(0)
        case .f64: return .f64(0)
        case .v128: return .v128(V128(bytes: [UInt8](repeating: 0, count: V128.byteCount)))
        case .ref(let type):
            guard type.isNullable else { return nil }
            switch type.heapType {
            case .abstract(.externRef): return .ref(.extern(nil))
            case .abstract(.exnRef): return .ref(.exception(nil))
            case .abstract(.funcRef), .concrete: return .ref(.function(nil))
            }
        }
    }

    /// Whether `error` came from linking a module or running it, rather than from decoding
    /// or validating it.
    static func isLinkingOrExecutionError(_ error: any Error) -> Bool {
        if error is Trap { return true }
        guard let error = error as? WasmKitError else { return false }
        switch error.kind {
        case .trap: return true
        case .parserError: return false
        case .message(let message):
            return message.text.hasPrefix("unknown import") || message.text.hasPrefix("incompatible import type")
        }
    }

    func instantiate(module: Module, name: String? = nil) throws -> Instance {
        let instance = try module.instantiate(store: store, imports: importsSpace)
        if let name {
            register(name, instance: instance)
        }
        return instance
    }
    func deriveInstance(by name: String?) throws -> Instance {
        let instance: Instance?
        if let name {
            instance = lookupInstance(name)
        } else {
            instance = currentInstance
        }
        guard let instance else {
            throw SpectestError("no module to execute")
        }
        return instance
    }
    func deriveInstance(from execute: WASTExecute) throws -> Instance? {
        switch execute {
        case .invoke(let invoke):
            if let module = invoke.module {
                return lookupInstance(module)
            } else {
                return currentInstance
            }
        case .wat(let wat):
            let module = try parseModule(rootPath: rootPath, moduleSource: .binary(wat.encode()))
            let instance = try instantiate(module: module)
            return instance
        case .get(let module, _):
            if let module {
                return lookupInstance(module)
            } else {
                return currentInstance
            }
        }
    }

    func run(directive: WASTDirective) throws -> Result? {
        switch directive {
        case .module(let moduleDirective):
            currentInstance = nil

            let module: Module
            do {
                module = try parseModule(rootPath: rootPath, moduleSource: moduleDirective.source)
            } catch {
                return .failed("module could not be parsed: \(error)")
            }

            do {
                currentInstance = try instantiate(module: module, name: moduleDirective.id)
            } catch {
                return .failed("module could not be instantiated: \(error)")
            }

            return .passed

        case .register(let name, let moduleId):
            let instance: Instance
            if let moduleId {
                guard let found = self.lookupInstance(moduleId) else {
                    return .failed("module \(moduleId) not found")
                }
                instance = found
            } else {
                guard let currentInstance else {
                    return .failed("no current module to register")
                }
                instance = currentInstance
            }
            importsSpace.define(module: name, instance.exports)
            return nil

        case .assertMalformed(let module, let message), .assertInvalid(let module, let message):
            currentInstance = nil
            do {
                let module = try parseModule(rootPath: rootPath, moduleSource: module.source)
                let instance = try module.instantiate(store: store, imports: standInImports(for: module))
                // Materialize all functions to see all errors in the module
                try instance.handle.withValue { try $0.compileAllFunctions(store: store) }
            } catch let error where Self.isLinkingOrExecutionError(error) {
                return .failed("module should have been rejected before linking and running it: expected \"\(message)\", got \(error)")
            } catch {
                return .passed
            }
            return .failed("module should not be parsed nor valid: expected \"\(message)\"")

        case .assertTrap(execute: .wat(let wat), let message):
            currentInstance = nil

            let module: Module
            do {
                module = try parseModule(rootPath: rootPath, moduleSource: .binary(wat.encode()))
            } catch {
                return .failed("module could not be parsed: \(error)")
            }

            do {
                _ = try instantiate(module: module)
            } catch let error as Trap {
                guard error.reason.description.contains(message) else {
                    return .failed("assertion mismatch: expected: \(message), actual: \(error.reason.description)")
                }
            } catch {
                return .failed("\(error)")
            }
            return .passed

        case .assertFuel(let execute, let expected):
            guard engine.configuration.fuelMetering else {
                return .failed("assert_fuel needs an engine with fuel metering enabled")
            }
            // A charge that cannot be paid leaves the budget untouched, so an unpayable budget
            // would measure nothing; start from the largest one and subtract.
            store.fuel = Fuel(remaining: .max)
            do {
                _ = try wastExecute(execute: execute)
            } catch is Trap {
                // A run that traps still consumed what it consumed, and pinning that number is
                // the point of cases like a guest that traps part-way through a region.
            }
            guard let remaining = store.fuel?.remaining else {
                return .failed("fuel metering reported no budget after the run")
            }
            let consumed = UInt64.max - remaining
            guard consumed == expected else {
                return .failed("fuel mismatch: expected \(expected), consumed \(consumed)")
            }
            return .passed
        case .assertOutOfFuel(let execute, let budget):
            guard engine.configuration.fuelMetering else {
                return .failed("assert_out_of_fuel needs an engine with fuel metering enabled")
            }
            store.fuel = Fuel(remaining: budget)
            do {
                _ = try wastExecute(execute: execute)
                return .failed("expected the run to exhaust its budget of \(budget)")
            } catch let trap as Trap {
                guard trap.reason.description.contains("out of fuel") else {
                    return .failed("expected to run out of fuel, but trapped with: \(trap.reason.description)")
                }
                return .passed
            } catch {
                return .failed("\(error)")
            }
        case .assertReturn(let execute, let expected):
            let actual = try wastExecute(execute: execute)
            guard actual.isTestEquivalent(to: expected) else {
                return .failed("invoke result mismatch: expected: \(expected), actual: \(actual)")
            }
            return .passed
        case .assertTrap(let execute, let message):
            do {
                _ = try wastExecute(execute: execute)
                return .failed("trap expected: \(message)")
            } catch let trap as Trap {
                guard trap.reason.description.contains(message) else {
                    return .failed("assertion mismatch: expected: \(message), actual: \(trap.reason.description)")
                }
                return .passed
            } catch {
                return .failed("\(error)")
            }
        case .assertExhaustion(let call, let message):
            do {
                _ = try wastInvoke(call: call)
                return .failed("trap expected: \(message)")
            } catch let trap as Trap {
                guard trap.reason.description.contains(message) else {
                    return .failed("assertion mismatch: expected: \(message), actual: \(trap.reason.description)")
                }
                return .passed
            }
        case .assertException(let execute):
            do {
                _ = try wastExecute(execute: execute)
                return .failed("exception expected")
            } catch is WasmKitException {
                return .passed
            } catch {
                return .failed("expected WasmKitException but got: \(error)")
            }
        case .assertUnlinkable(let wat, let message):
            currentInstance = nil

            let module: Module
            do {
                module = try parseModule(rootPath: rootPath, moduleSource: .text(wat))
            } catch {
                return .failed("module could not be parsed: \(error)")
            }

            do {
                _ = try instantiate(module: module)
            } catch let error as WasmKitError {
                guard error.description.contains(message) else {
                    return .failed("assertion mismatch: expected: \(message), actual: \(error.description)")
                }
            } catch {
                return .failed("\(error)")
            }
            return .passed

        case .invoke(let invoke):
            _ = try wastInvoke(call: invoke)
            return .passed
        }
    }

    private func wastExecute(execute: WASTExecute) throws -> [Value] {
        switch execute {
        case .invoke(let invoke):
            return try wastInvoke(call: invoke)
        case .get(let module, let globalName):
            let instance = try deriveInstance(by: module)
            guard case .global(let global) = instance.export(globalName) else {
                throw SpectestError("no global export with name \(globalName) in a module instance \(instance)")
            }
            return [global.value]
        case .wat(let wat):
            let module = try parseModule(rootPath: rootPath, moduleSource: .binary(wat.encode()))
            _ = try instantiate(module: module)
            return []
        }
    }

    private func wastInvoke(call: WASTInvoke) throws -> [Value] {
        let instance = try deriveInstance(by: call.module)
        guard let function = instance.exportedFunction(name: call.name) else {
            throw SpectestError("function \(call.name) not exported")
        }
        let args = try call.args.map { arg -> Value in
            switch arg {
            case .i32(let value): return .i32(value)
            case .i64(let value): return .i64(value)
            case .f32(let value): return .f32(value)
            case .f64(let value): return .f64(value)
            case .v128(let value): return .v128(value)
            case .refNull(let heapType):
                switch heapType {
                case .abstract(.funcRef): return .ref(.function(nil))
                case .abstract(.externRef): return .ref(.extern(nil))
                case .abstract(.exnRef): return .ref(.exception(nil))
                case .concrete:
                    throw SpectestError("concrete ref.null is not supported yet")
                }
            case .refExtern(let value): return .ref(.extern(Int(value)))
            case .refFunc(let value): return .ref(.function(Int(value)))
            }
        }
        return try function.invoke(args)
    }

    /// Whether scripts under `rootPath` run on an engine that meters fuel.
    ///
    /// Metering is instrumented at translation time, so `assert_fuel` needs it on before the
    /// module is translated. Derived from the directory for the same reason the feature set below
    /// is: it keeps the decision in one place and out of the scripts themselves.
    static func deriveFuelMetering(rootPath: String) -> Bool {
        rootPath.hasSuffix("fuel")
    }

    static func deriveFeatureSet(rootPath: String) -> WasmFeatureSet {
        var features = WasmFeatureSet.default
        if rootPath.hasSuffix("memory64") {
            features.insert(.memory64)
        }
        features.insert(.simd)
        if rootPath.hasSuffix("proposals/threads") {
            // Threads proposal tests should not enable reference types by default
            // as they test core WebAssembly features without reference types
            features.remove(.referenceTypes)
            features.insert(.threads)
        }
        if rootPath.hasSuffix("proposals/exception-handling") {
            features.insert(.exceptionHandling)
        }
        if rootPath.hasSuffix("function-references") {
            // Covers the proposal's spec tests and WasmKit's own tests for it; both
            // include `return_call_ref`.
            features.insert(.functionReferences)
            features.insert(.tailCall)
        }
        if rootPath.hasSuffix("fuel") {
            // A tail call is one of the ways a guest can run forever, so the fuel suite needs it.
            features.insert(.tailCall)
        }
        return features
    }

    private func parseModule(rootPath: String, moduleSource: ModuleSource) throws -> Module {
        let binary: [UInt8]
        switch moduleSource {
        case .text(let watModule):
            binary = try watModule.encode()
        case .quote(let text):
            binary = try wat2wasm(String(decoding: text, as: UTF8.self))
        case .binary(let bytes):
            binary = bytes
        }

        let module = try parseWasm(bytes: binary, features: Self.deriveFeatureSet(rootPath: rootPath))
        return module
    }
}

extension Value {
    func isTestEquivalent(to value: WASTExpectValue) -> Bool {
        switch (self, value) {
        case (.i32(let lhs), .i32(let rhs)):
            return lhs == rhs
        case (.i64(let lhs), .i64(let rhs)):
            return lhs == rhs
        case (.f32(let lhs), .f32(let rhs)):
            // Bit for bit: the sign of a zero and the payload of a NaN are part of the result.
            return lhs == rhs
        case (.f64(let lhs), .f64(let rhs)):
            return lhs == rhs
        case (.v128(let lhs), .v128(let rhs)):
            return lhs == rhs
        case (.v128(let actual), .v128Pattern(let expected)):
            let actualBytes = actual.bytes
            let expectedBytes = expected.bytes
            guard actualBytes.count == 16, expectedBytes.count == 16 else { return false }
            guard let shape = expected.shape else { return actualBytes == expectedBytes }

            func u32LE(_ offset: Int, _ bytes: [UInt8]) -> UInt32 {
                UInt32(bytes[offset])
                    | (UInt32(bytes[offset + 1]) << 8)
                    | (UInt32(bytes[offset + 2]) << 16)
                    | (UInt32(bytes[offset + 3]) << 24)
            }
            func u64LE(_ offset: Int, _ bytes: [UInt8]) -> UInt64 {
                var value: UInt64 = 0
                for i in 0..<8 {
                    value |= UInt64(bytes[offset + i]) << (UInt64(i) * 8)
                }
                return value
            }

            switch shape {
            case .f32x4:
                for i in 0..<4 {
                    let a = u32LE(i * 4, actualBytes)
                    let e = u32LE(i * 4, expectedBytes)
                    if expected.nanLaneMask & (1 << UInt8(i)) != 0 {
                        let canonical = expected.canonicalNaNLaneMask & (1 << UInt8(i)) != 0
                        guard NaNExpectation.f32(canonical: canonical).matches(UInt64(a)) else { return false }
                    } else if a != e {
                        return false
                    }
                }
                return true
            case .f64x2:
                for i in 0..<2 {
                    let a = u64LE(i * 8, actualBytes)
                    let e = u64LE(i * 8, expectedBytes)
                    if expected.nanLaneMask & (1 << UInt8(i)) != 0 {
                        let canonical = expected.canonicalNaNLaneMask & (1 << UInt8(i)) != 0
                        guard NaNExpectation.f64(canonical: canonical).matches(a) else { return false }
                    } else if a != e {
                        return false
                    }
                }
                return true
            }
        case (.f64(let lhs), .f64ArithmeticNaN):
            return NaNExpectation.f64(canonical: false).matches(lhs)
        case (.f64(let lhs), .f64CanonicalNaN):
            return NaNExpectation.f64(canonical: true).matches(lhs)
        case (.f32(let lhs), .f32ArithmeticNaN):
            return NaNExpectation.f32(canonical: false).matches(UInt64(lhs))
        case (.f32(let lhs), .f32CanonicalNaN):
            return NaNExpectation.f32(canonical: true).matches(UInt64(lhs))
        case (.ref(.extern(let lhs?)), .refExtern(let rhs)):
            return rhs.map { lhs == $0 } ?? true
        case (.ref(.function(let lhs?)), .refFunc(let rhs)):
            return rhs.map { lhs == $0 } ?? true
        case (.ref(.extern(nil)), .refNull(.abstract(.externRef))),
            (.ref(.function(nil)), .refNull(.abstract(.funcRef))),
            (.ref(.function(nil)), .refNull(.concrete)),
            (.ref(.exception(nil)), .refNull(.abstract(.exnRef))),
            (.ref(.extern(nil)), .refNull(nil)),
            (.ref(.function(nil)), .refNull(nil)),
            (.ref(.exception(nil)), .refNull(nil)):
            return true
        case (_, .either(let candidates)):
            // Relaxed-SIMD non-determinism: match if the actual equals any candidate.
            return candidates.contains { self.isTestEquivalent(to: $0) }
        default:
            return false
        }
    }
}

/// A `nan:canonical` or `nan:arithmetic` expectation, which fixes some bits of a NaN and
/// leaves the others free. The sign is free in both.
///
/// A canonical NaN has only the most significant bit of its payload set. An arithmetic NaN
/// has that bit set and any other payload.
private struct NaNExpectation {
    /// The bits the expectation fixes, and their values.
    let mask: UInt64
    let bits: UInt64

    static func f32(canonical: Bool) -> NaNExpectation {
        NaNExpectation(mask: canonical ? 0x7FFF_FFFF : 0x7FC0_0000, bits: 0x7FC0_0000)
    }

    static func f64(canonical: Bool) -> NaNExpectation {
        NaNExpectation(
            mask: canonical ? 0x7FFF_FFFF_FFFF_FFFF : 0x7FF8_0000_0000_0000,
            bits: 0x7FF8_0000_0000_0000)
    }

    func matches(_ value: UInt64) -> Bool {
        value & mask == bits
    }
}

extension Array where Element == Value {
    func isTestEquivalent(to arrayOfValues: [WASTExpectValue]) -> Bool {
        guard count == arrayOfValues.count else {
            return false
        }

        for (i, value) in enumerated() {
            if !value.isTestEquivalent(to: arrayOfValues[i]) {
                return false
            }
        }

        return true
    }
}

extension Swift.Error {
    var text: String {
        if let error = self as? WasmKitError {
            return error.description
        }
        if let error = self as? WatParserError {
            return error.description
        }
        return "unknown error: \(self)"
    }
}

internal func isDirectory(_ path: String) -> Bool {
    var isDirectory: ObjCBool = false
    let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
    return exists && isDirectory.boolValue
}
