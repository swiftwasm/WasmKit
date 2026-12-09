import WasmKit
import WasmParser

/// Loads side modules that `wasm-ld -shared` produced into the store of a main module.
///
/// Side modules share the main module's memory and function table. Each side module's data goes into
/// memory the main module's `malloc` returns, and its table entries go into slots added to the table.
///
/// > Note: <https://github.com/WebAssembly/tool-conventions/blob/main/DynamicLinking.md>
public struct DynamicLoader {
    public let mainInstance: Instance
    /// The function table the main module and the side modules share.
    public let table: WasmKit.Table

    private let store: Store

    /// Instantiates `mainModule` in `store` with `imports`.
    ///
    /// When `mainModule` imports `env.__indirect_function_table`, the loader creates that table with the
    /// imported type and adds it to `imports`, replacing any table `imports` holds under that name. Otherwise `mainModule` must export `__indirect_function_table`.
    /// The caller runs the main module's constructors.
    public init(store: Store, mainModule: Module, imports: Imports) throws {
        var imports = imports
        let importedTableType = mainModule.imports.lazy.compactMap { entry -> TableType? in
            guard entry.module == "env", entry.name == "__indirect_function_table", case .table(let type) = entry.descriptor else {
                return nil
            }
            return type
        }.first
        let table: WasmKit.Table
        let mainInstance: Instance
        if let importedTableType {
            table = try WasmKit.Table(store: store, type: importedTableType)
            imports.define(module: "env", name: "__indirect_function_table", table)
            mainInstance = try mainModule.instantiate(store: store, imports: imports)
        } else {
            mainInstance = try mainModule.instantiate(store: store, imports: imports)
            guard let exportedTable = mainInstance.exports[table: "__indirect_function_table"] else {
                throw WasmKitError(message: .missingFunctionTable)
            }
            table = exportedTable
        }
        guard !table.type.limits.isMemory64 else {
            throw WasmKitError(message: .table64FunctionTable)
        }
        self.store = store
        self.table = table
        self.mainInstance = mainInstance
    }

    /// Instantiates the side module `module`, then calls its `__wasm_apply_data_relocs` and
    /// `__wasm_call_ctors` exports, in that order, when it has them.
    ///
    /// When loading fails before `__wasm_call_ctors` starts, the side module's data memory goes back to
    /// the main module's `free` export, if it has one. The table slots stay reserved.
    ///
    /// - Throws: `WasmKitError` when `module` lacks a valid `dylink.0` section, when an import resolves to
    ///   nothing, or when the main module cannot provide memory or table slots; otherwise any error from
    ///   instantiating `module` or running its initializers.
    public func load(_ module: Module) throws -> Instance {
        let dylink = try Self.dylinkSection(of: module)
        let bindings = try resolveImports(of: module)
        let allocation = try allocateMemory(size: dylink.memorySize, log2Alignment: dylink.memoryAlignment)
        let instance: Instance
        do {
            instance = try instantiateAndRelocate(module, dylink: dylink, bindings: bindings, memoryBase: allocation?.base ?? 0)
        } catch {
            if let allocation {
                try release(allocation, afterFailure: error)
            }
            throw error
        }
        // Keep the data memory allocated from here on. Constructors can register pointers into it with the main module.
        if let construct = instance.exports[function: "__wasm_call_ctors"] {
            try construct()
        }
        return instance
    }

    private func instantiateAndRelocate(_ module: Module, dylink: DylinkSection, bindings: [Binding], memoryBase: UInt32) throws -> Instance {
        let tableBase = try reserveTableSlots(count: dylink.tableSize, log2Alignment: dylink.tableAlignment)
        var imports = Imports()
        // Not cached across calls: guest or host code can rewrite the table between loads.
        var mainFunctionSlots: [Reference: UInt32]?
        var ownAddresses: [(got: WasmKit.Global, name: String)] = []
        var ownFunctions: [(got: WasmKit.Global, name: String)] = []
        for (entry, binding) in zip(module.imports, bindings) {
            let value: ExternalValue
            switch binding {
            case .functionTable:
                value = .table(table)
            case .memoryBase:
                value = .global(try constant(memoryBase))
            case .tableBase:
                value = .global(try constant(tableBase))
            case .mainExport(let exported):
                value = exported
            case .mainAddress(let address):
                value = .global(try gotEntry(address))
            case .mainFunction(let function):
                value = .global(try gotEntry(try slot(of: function, slots: &mainFunctionSlots)))
            case .ownAddress(let name):
                let got = try gotEntry(0)
                ownAddresses.append((got, name))
                value = .global(got)
            case .ownFunction(let name):
                let got = try gotEntry(0)
                ownFunctions.append((got, name))
                value = .global(got)
            }
            imports.define(module: entry.module, name: entry.name, value)
        }
        let instance = try module.instantiate(store: store, imports: imports)
        for (got, name) in ownAddresses {
            guard case .i32(let offset)? = instance.exports[global: name]?.value else {
                throw WasmKitError(message: .ownDataNotI32(name))
            }
            try got.assign(.i32(memoryBase &+ offset))
        }
        var ownFunctionSlots: [Reference: UInt32]?
        for (got, name) in ownFunctions {
            guard let function = instance.exports[function: name] else {
                throw WasmKitError(message: .unresolvedImports(["GOT.func.\(name)"]))
            }
            try got.assign(.i32(try slot(of: function, slots: &ownFunctionSlots)))
        }
        if let relocate = instance.exports[function: "__wasm_apply_data_relocs"] {
            try relocate()
        }
        return instance
    }

    private enum Binding {
        case functionTable
        case memoryBase
        case tableBase
        case mainExport(ExternalValue)
        case mainAddress(UInt32)
        case mainFunction(Function)
        case ownAddress(String)
        case ownFunction(String)
    }

    private func resolveImports(of module: Module) throws -> [Binding] {
        let ownExports = Dictionary(module.exports.map { ($0.name, $0.descriptor) }, uniquingKeysWith: { first, _ in first })
        var bindings: [Binding] = []
        var unresolved: [String] = []
        for entry in module.imports {
            if let binding = resolve(entry, ownExports: ownExports) {
                bindings.append(binding)
            } else {
                unresolved.append("\(entry.module).\(entry.name)")
            }
        }
        guard unresolved.isEmpty else {
            throw WasmKitError(message: .unresolvedImports(unresolved))
        }
        return bindings
    }

    private func resolve(_ entry: Import, ownExports: [String: ExportDescriptor]) -> Binding? {
        switch (entry.module, entry.name) {
        case ("env", "__indirect_function_table"):
            return .functionTable
        case ("env", "__memory_base"):
            return .memoryBase
        case ("env", "__table_base"):
            return .tableBase
        case ("env", _):
            return mainInstance.export(entry.name).map(Binding.mainExport)
        case ("GOT.mem", _):
            if case .global(let global)? = mainInstance.export(entry.name), case .i32(let address) = global.value {
                return .mainAddress(address)
            }
            guard case .global? = ownExports[entry.name] else { return nil }
            return .ownAddress(entry.name)
        case ("GOT.func", _):
            if let function = mainInstance.exports[function: entry.name] {
                return .mainFunction(function)
            }
            guard case .function? = ownExports[entry.name] else { return nil }
            return .ownFunction(entry.name)
        default:
            return nil
        }
    }

    private static func dylinkSection(of module: Module) throws -> DylinkSection {
        guard let section = module.customSections.first(where: { $0.name == "dylink.0" }) else {
            throw WasmKitError(message: .missingDylinkSection)
        }
        let dylink: DylinkSection
        do {
            dylink = try DylinkSection(bytes: section.bytes)
        } catch {
            throw WasmKitError(error)
        }
        guard dylink.neededLibraries.isEmpty else {
            throw WasmKitError(message: .neededLibraries(dylink.neededLibraries))
        }
        if let threadLocal = dylink.exports.first(where: \.isTLS) {
            throw WasmKitError(message: .threadLocalExport(threadLocal.name))
        }
        return dylink
    }

    private struct Allocation {
        /// The address the main module's `malloc` returned.
        var address: UInt32
        /// `address` rounded up to the side module's alignment.
        var base: UInt32
    }

    private func allocateMemory(size: UInt32, log2Alignment: UInt32) throws -> Allocation? {
        guard size > 0 else { return nil }
        guard log2Alignment < 32 else {
            throw WasmKitError(message: .alignmentTooLarge(log2Alignment))
        }
        guard let malloc = mainInstance.exports[function: "malloc"] else {
            throw WasmKitError(message: .missingMalloc)
        }
        guard malloc.type == FunctionType(parameters: [.i32], results: [.i32]) else {
            throw WasmKitError(message: .mallocTypeMismatch)
        }
        if let free = mainInstance.exports[function: "free"], free.type != FunctionType(parameters: [.i32], results: []) {
            throw WasmKitError(message: .freeTypeMismatch)
        }
        let mask = (UInt32(1) << log2Alignment) - 1
        let (request, overflow) = size.addingReportingOverflow(mask)
        guard !overflow else {
            throw WasmKitError(message: .allocationTooLarge(size: size, log2Alignment: log2Alignment))
        }
        let results = try malloc([.i32(request)])
        guard case .i32(let address) = results[0], address != 0 else {
            throw WasmKitError(message: .allocationFailed(bytes: request))
        }
        return Allocation(address: address, base: (address &+ mask) & ~mask)
    }

    private func release(_ allocation: Allocation, afterFailure failure: any Error) throws {
        guard let free = mainInstance.exports[function: "free"] else { return }
        do {
            try free([.i32(allocation.address)])
        } catch {
            throw WasmKitError(message: .releaseFailed(loadFailure: "\(failure)", freeFailure: "\(error)"))
        }
    }

    private func reserveTableSlots(count: UInt32, log2Alignment: UInt32) throws -> UInt32 {
        guard count > 0 else { return UInt32(table.count) }
        guard log2Alignment < 32 else {
            throw WasmKitError(message: .alignmentTooLarge(log2Alignment))
        }
        let mask = (UInt64(1) << log2Alignment) - 1
        let current = UInt64(table.count)
        let base = (current + mask) & ~mask
        let growth = base - current + UInt64(count)
        if try !table.grow(by: growth, value: .function(nil), store: store) {
            throw WasmKitError(message: .tableGrowthRefused(by: growth))
        }
        return UInt32(base)
    }

    private func slot(of function: Function, slots: inout [Reference: UInt32]?) throws -> UInt32 {
        let reference = function.reference
        if slots == nil {
            var firstSlots: [Reference: UInt32] = [:]
            for index in 0..<table.count {
                let element = table[index]
                if element != .function(nil), firstSlots[element] == nil {
                    firstSlots[element] = UInt32(index)
                }
            }
            slots = firstSlots
        }
        if let slot = slots?[reference] {
            return slot
        }
        let slot = try appendSlot(holding: reference)
        slots?[reference] = slot
        return slot
    }

    private func appendSlot(holding reference: Reference) throws -> UInt32 {
        let slot = UInt32(table.count)
        guard try table.grow(by: 1, value: reference, store: store) else {
            throw WasmKitError(message: .tableGrowthRefused(by: 1))
        }
        return slot
    }

    private func constant(_ value: UInt32) throws -> WasmKit.Global {
        try WasmKit.Global(store: store, type: GlobalType(mutability: .constant, valueType: .i32), value: .i32(value))
    }

    private func gotEntry(_ value: UInt32) throws -> WasmKit.Global {
        try WasmKit.Global(store: store, type: GlobalType(mutability: .variable, valueType: .i32), value: .i32(value))
    }
}
