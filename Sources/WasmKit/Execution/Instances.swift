import Synchronization
import WasmParser

@_exported import struct WasmParser.ByteSlice
@_exported import struct WasmParser.GlobalType
@_exported import struct WasmParser.Limits
@_exported import struct WasmParser.MemoryType
@_exported import struct WasmParser.TableType

// This file defines the internal representation of WebAssembly entities and
// their public API.
//
// Typically, the internal representation is an unowned handle to an entity
// storage, and the public API provides a memory-safe way to access and
// manipulate the entity. The handle is usually owned by a ``StoreAllocator``
// that manages the lifetime of the entity storage. The public API must ensure
// that the entity handle does not outlive the ``StoreAllocator``.
//
// # Naming Conventions
// - Internal entity storage: `${Name}Entity`
// - Entity handle: `Internal${Name}`
// - Public entity: `${Name}`
//
// +--- Public API -----------------------------------------------+
// |                                                              |
// |     allocator: StoreAllocator  ---------+                    |
// |     handle: Internal${Name}             |                    |
// |        |                                v                    |
// |        |                    +--- StoreAllocator ---+         |
// |        v                    |                      |         |
// |   +---------------+         |  +-----------------+ |         |
// |   | Entity handle | ---------->| Entity storage  | |         |
// |   +---------------+         |  +-----------------+ |         |
// |                             |                      |         |
// |                             +----------------------+         |
// |                                                              |
// +--------------------------------------------------------------+

/// Internal representation of a reference to a WebAssembly entity.
///
/// This type is designed to eliminate ARC retain/release for entities
/// known to be alive during a VM execution.
package struct EntityHandle<T: ~Copyable>: Equatable, Hashable, Copyable {
    private let pointer: UnsafeMutablePointer<T>

    init(unsafe pointer: UnsafeMutablePointer<T>) {
        self.pointer = pointer
    }

    init?(bitPattern: UInt) {
        guard let pointer = UnsafeMutablePointer<T>(bitPattern: bitPattern) else { return nil }
        self.pointer = pointer
    }

    @inline(__always)
    package func withValue<R>(_ body: (inout T) throws -> R) rethrows -> R {
        return try body(&pointer.pointee)
    }

    var bitPattern: Int {
        return Int(bitPattern: pointer)
    }
}

extension EntityHandle: ValidatableEntity where T: ValidatableEntity, T: ~Copyable {
    static func createOutOfBoundsError(index: Int, count: Int) -> WasmKitError {
        T.createOutOfBoundsError(index: index, count: count)
    }
}

package struct InstanceEntity /* : ~Copyable */ {
    /// The canonical signature of each type in the module's type section.
    var types: [FunctionType]
    /// The canonical type ID of each type in the module's type section.
    var typeIDs: [InternedFuncType]
    var functions: ImmutableArray<InternalFunction>
    var tables: ImmutableArray<InternalTable>
    var memories: ImmutableArray<InternalMemory>
    var globals: ImmutableArray<InternalGlobal>
    /// The canonical type of each global as this module declares it. An imported
    /// immutable global may hold a value of a subtype.
    var globalTypes: [GlobalType]
    var tags: ImmutableArray<InternalTag>
    var elementSegments: ImmutableArray<InternalElementSegment>
    var dataSegments: ImmutableArray<InternalDataSegment>
    var exports: [String: InternalExternalValue]
    /// The functions that constant expressions refer to, which `ref.func` may name.
    var functionRefs: FunctionIndexSet
    var features: WasmFeatureSet
    var dataCount: UInt32?
    var isDebuggable: Bool

    var instructionMapping: DebuggerInstructionMapping

    static var empty: InstanceEntity {
        InstanceEntity(
            types: [],
            typeIDs: [],
            functions: ImmutableArray(),
            tables: ImmutableArray(),
            memories: ImmutableArray(),
            globals: ImmutableArray(),
            globalTypes: [],
            tags: ImmutableArray(),
            elementSegments: ImmutableArray(),
            dataSegments: ImmutableArray(),
            exports: [:],
            functionRefs: FunctionIndexSet(),
            features: [],
            dataCount: nil,
            isDebuggable: false,
            instructionMapping: .init()
        )
    }

    package func compileAllFunctions(store: Store) throws {
        let store = StoreRef(store)
        for function in functions {
            guard function.isWasm else { continue }
            try function.wasm.ensureCompiled(store: store)
        }
    }
}

package typealias InternalInstance = EntityHandle<InstanceEntity>

/// A map of exported entities by name.
public struct Exports: Sequence {
    let store: Store
    let items: [String: InternalExternalValue]

    /// A collection of exported entities without their names.
    public var values: [ExternalValue] {
        self.map { $0.value }
    }

    /// Returns the exported entity with the given name.
    public subscript(_ name: String) -> ExternalValue? {
        guard let entity = items[name] else { return nil }
        return ExternalValue(handle: entity, store: store)
    }

    /// Returns the exported function with the given name.
    public subscript(function name: String) -> Function? {
        guard case .function(let function) = self[name] else { return nil }
        return function
    }

    /// Returns the exported table with the given name.
    public subscript(table name: String) -> Table? {
        guard case .table(let table) = self[name] else { return nil }
        return table
    }

    /// Returns the exported memory with the given name.
    public subscript(memory name: String) -> Memory? {
        guard case .memory(let memory) = self[name] else { return nil }
        return memory
    }

    /// Returns the exported global with the given name.
    public subscript(global name: String) -> Global? {
        guard case .global(let global) = self[name] else { return nil }
        return global
    }

    public struct Iterator: IteratorProtocol {
        private let store: Store
        private var iterator: Dictionary<String, InternalExternalValue>.Iterator

        init(parent: Exports) {
            self.store = parent.store
            self.iterator = parent.items.makeIterator()
        }

        public mutating func next() -> (name: String, value: ExternalValue)? {
            guard let (name, entity) = iterator.next() else { return nil }
            return (name, ExternalValue(handle: entity, store: store))
        }
    }

    public func makeIterator() -> Iterator {
        Iterator(parent: self)
    }
}

/// A stateful instance of a WebAssembly module.
/// Usually instantiated by ``Module/instantiate(store:imports:)``.
/// > Note:
/// <https://webassembly.github.io/spec/core/exec/runtime.html#module-instances>
public struct Instance {
    package let handle: InternalInstance
    let store: Store

    init(handle: InternalInstance, store: Store) {
        self.handle = handle
        self.store = store
    }

    /// Finds an exported entity by name.
    ///
    /// - Parameter name: The name of the exported entity.
    /// - Returns: The exported entity if found, otherwise `nil`.
    public func export(_ name: String) -> ExternalValue? {
        guard let entity = handle.exports[name] else { return nil }
        return ExternalValue(handle: entity, store: store)
    }

    /// Finds an exported function by name.
    ///
    /// - Parameter name: The name of the exported function.
    /// - Returns: The address of the exported function if found, otherwise `nil`.
    package func exportedFunction(name: String) -> Function? {
        guard case .function(let function) = self.export(name) else { return nil }
        return function
    }

    /// A dictionary of exported entities by name.
    public var exports: Exports {
        Exports(store: store, items: handle.exports)
    }

    #if Disassembler
        /// Dumps the textual representation of all functions in the instance.
        ///
        /// - Precondition: The instance must be compiled with the token threading model.
        @_spi(OnlyForCLI)
        public func dumpFunctions<Target>(to target: inout Target, module: Module) throws where Target: TextOutputStream {
            for (offset, function) in self.handle.functions.enumerated() {
                let index = offset
                guard function.isWasm else { continue }
                target.write("==== Function[\(index)]")
                if let name = try? store.nameRegistry.lookup(function) {
                    target.write(" '\(name)'")
                }
                target.write(" ====\n")
                guard case .uncompiled(let code) = function.wasm.code else {
                    fatalError("Already compiled!?")
                }
                try function.wasm.ensureCompiled(store: StoreRef(store))
                let (iseq, _) = function.assumeCompiled()

                // Print slot space information
                let localTypes = code.withValue { $0.locals }
                let stackLayout = try StackLayout(
                    type: store.engine.funcTypeInterner.resolve(function.type),
                    locals: localTypes,
                    codeSize: code.expression.count
                )
                stackLayout.dump(to: &target, iseq: iseq)

                var context = InstructionPrintingContext(
                    shouldColor: true,
                    function: Function(handle: function, store: store),
                    nameRegistry: store.nameRegistry
                )
                iseq.write(to: &target, context: &context)
            }
        }
    #endif  // Disassembler
}

extension Instance {
    @available(*, unavailable, message: "Address-based APIs has been removed; use `Instance/export` to access exported memories")
    public var memoryAddresses: [Never] { [] }
    @available(*, unavailable, message: "Address-based APIs has been removed; use `Instance/export` to access exported globals")
    public var globalAddresses: [Never] { [] }
    @available(*, unavailable, message: "Address-based APIs has been removed;")
    public var elementAddresses: [Never] { [] }
    @available(*, unavailable, message: "Address-based APIs has been removed;")
    public var dataAddresses: [Never] { [] }
    @available(*, unavailable, message: "Address-based APIs has been removed;")
    public var exportInstances: [Never] { [] }
}

/// Deprecated typealias for `Instance`.
@available(*, deprecated, renamed: "Instance", message: "ModuleInstance has been renamed to Instance to match the terminology in the WebAssembly ecosystem")
public typealias ModuleInstance = Instance

/// > Note:
/// <https://webassembly.github.io/spec/core/exec/runtime.html#table-instances>
/// Storage for a table's elements: one raw address per element, where `0` is the
/// null reference of the table's element type.
///
/// A table is homogeneous, so the element type belongs to the table rather than
/// to every slot. Keeping only the address means the storage is correct when
/// zero-filled, so it never has to be written on creation.
struct TableElements: ~Copyable {
    private var base: UnsafeMutablePointer<Int>?
    private(set) var count: Int
    /// Counts writes, for an accelerator that keeps its own view of the table.
    private(set) var epoch: UInt64 = 0

    init(count: Int) throws(Trap) {
        let (byteCount, overflow) = count.multipliedReportingOverflow(by: MemoryLayout<Int>.stride)
        guard !overflow else {
            throw Trap(.initialTableSizeExceedsLimit(numberOfElements: count))
        }
        guard count > 0 else {
            self.base = nil
            self.count = 0
            return
        }
        guard let raw = FailableAllocation.allocateZeroed(byteCount: byteCount) else {
            throw Trap(.initialTableSizeExceedsLimit(numberOfElements: count))
        }
        self.base = raw.bindMemory(to: Int.self, capacity: count)
        self.count = count
    }

    deinit {
        FailableAllocation.deallocate(base)
    }

    subscript(index: Int) -> Int {
        get { base.unsafelyUnwrapped.advanced(by: index).pointee }
        set {
            epoch &+= 1
            base.unsafelyUnwrapped.advanced(by: index).pointee = newValue
        }
    }

    /// Returns false when the allocator cannot satisfy the larger table.
    mutating func grow(to newCount: Int) -> Bool {
        guard var grown = try? TableElements(count: newCount) else { return false }
        if let base, count > 0 {
            grown.base.unsafelyUnwrapped.update(from: base, count: count)
        }
        grown.epoch = epoch &+ 1
        swap(&self, &grown)
        return true
    }

    /// The address of ``epoch``, which is stable for as long as the table's is.
    mutating func withUnsafeEpoch<R>(_ body: (UnsafeMutablePointer<UInt64>) throws -> R) rethrows -> R {
        try withUnsafeMutablePointer(to: &epoch, body)
    }

    func withUnsafeBufferPointer<R>(_ body: (UnsafeBufferPointer<Int>) throws -> R) rethrows -> R {
        try body(UnsafeBufferPointer(start: base, count: count))
    }

    mutating func withUnsafeMutableBufferPointer<R>(_ body: (UnsafeMutableBufferPointer<Int>) throws -> R) rethrows -> R {
        epoch &+= 1
        return try body(UnsafeMutableBufferPointer(start: base, count: count))
    }
}

/// > Note:
/// <https://webassembly.github.io/spec/core/exec/runtime.html#table-instances>
struct TableEntity: ~Copyable {
    var elements: TableElements
    let tableType: TableType
    var limits: Limits { tableType.limits }

    static func maxSize(isMemory64: Bool) -> UInt64 {
        return isMemory64 ? UInt64.max : UInt64(UInt32.max)
    }

    /// The raw slot value for a reference, where `0` is always null.
    ///
    /// A function address is a live `EntityHandle` pointer and so is never `0`,
    /// which leaves `0` free to mean null without any encoding. An extern or
    /// exception address is an embedder-chosen integer and `0` is a valid one --
    /// the spec suite stores `(ref.extern 0)` -- so those are biased by one.
    /// ``UntypedValue`` already reserves the top bit for null, so a valid
    /// address is below `1 << 63` and the bias cannot wrap onto `0`.
    static func rawValue(_ reference: Reference) -> Int {
        switch reference {
        case .function(let address):
            return address ?? 0
        case .extern(let address), .exception(let address):
            return address.map { $0 &+ 1 } ?? 0
        }
    }

    /// Rebuilds a typed reference from a raw slot, using the table's element type.
    static func reference(_ raw: Int, type: ReferenceType) -> Reference {
        switch type.heapType {
        case .abstract(.externRef):
            return .extern(raw == 0 ? nil : raw &- 1)
        case .abstract(.exnRef):
            return .exception(raw == 0 ? nil : raw &- 1)
        case .abstract(.funcRef), .concrete:
            return .function(raw == 0 ? nil : raw)
        case .abstract(.any), .abstract(.eq), .abstract(.i31), .abstract(.structRef), .abstract(.arrayRef),
            .abstract(.noneRef), .abstract(.noExtern), .abstract(.noFunc), .abstract(.noExn):
            preconditionFailure("GC reference type \(type) is not supported yet")
        }
    }

    func reference(at index: Int) -> Reference {
        Self.reference(elements[index], type: tableType.elementType)
    }

    /// Creates a table whose elements start as `initialValue`, or null.
    init(_ tableType: TableType, initialValue: Reference? = nil, resourceLimiter: any ResourceLimiter) throws {
        // The validator caps a declared table size at `UInt32.max`, which still
        // exceeds `Int` on a 32-bit host, so the conversion has to be checked.
        guard let numberOfElements = Int(exactly: tableType.limits.min) else {
            throw Trap(.initialTableSizeExceedsLimit(numberOfElements: Int.max))
        }
        guard try resourceLimiter.limitTableGrowth(to: numberOfElements) else {
            throw Trap(.initialTableSizeExceedsLimit(numberOfElements: numberOfElements))
        }
        var elements = try TableElements(count: numberOfElements)
        if let initialValue {
            let raw = Self.rawValue(initialValue)
            if raw != 0 {
                elements.withUnsafeMutableBufferPointer { $0.update(repeating: raw) }
            }
        }
        self.elements = elements
        self.tableType = tableType
    }

    /// > Note: https://webassembly.github.io/spec/core/exec/modules.html#grow-table
    /// Returns true if gorwth succeeds, otherwise returns false
    /// Whether the table's limits refuse growing it by `growthSize` elements, which
    /// ``grow(by:value:resourceLimiter:)`` would report as `false` without asking the resource
    /// limiter.
    func refusesGrowth(by growthSize: UInt64) -> Bool {
        newElementCount(growingBy: growthSize) == nil
    }

    /// The element count after growing by `growthSize`, or `nil` when the limits refuse it.
    private func newElementCount(growingBy growthSize: UInt64) -> Int? {
        let (newSize, overflow) = UInt64(elements.count).addingReportingOverflow(growthSize)
        let maxLimit = limits.max ?? (limits.isMemory64 ? UInt64.max : UInt64(UInt32.max))
        guard !overflow, newSize <= maxLimit else { return nil }
        // A table64 can name more elements than the host can index.
        return Int(exactly: newSize)
    }

    mutating func grow(by growthSize: UInt64, value: Reference, resourceLimiter: any ResourceLimiter) throws -> Bool {
        guard let newElementCount = newElementCount(growingBy: growthSize) else {
            return false
        }
        guard try resourceLimiter.limitTableGrowth(to: newElementCount) else {
            return false
        }
        let oldCount = elements.count
        // Reports failure rather than aborting when the host cannot satisfy it.
        guard elements.grow(to: newElementCount) else { return false }
        let raw = Self.rawValue(value)
        if raw != 0 {
            // The new slots are already zero, i.e. null; only a non-null fill
            // has to touch them.
            elements.withUnsafeMutableBufferPointer {
                $0[oldCount..<newElementCount].initialize(repeating: raw)
            }
        }
        return true
    }

    mutating func initialize(_ segment: InternalElementSegment, from source: Int, to destination: Int, count: Int) throws {
        try self.initialize(segment.references, from: source, to: destination, count: count)
    }

    mutating func initialize(_ references: [Reference], from source: Int, to destination: Int, count: Int) throws {
        let (destinationEnd, destinationOverflow) = destination.addingReportingOverflow(count)
        let (sourceEnd, sourceOverflow) = source.addingReportingOverflow(count)

        guard !destinationOverflow, destinationEnd <= elements.count else {
            throw Trap(.tableOutOfBounds(destinationEnd))
        }
        guard !sourceOverflow, sourceEnd <= references.count else {
            throw Trap(.tableOutOfBounds(sourceEnd))
        }

        elements.withUnsafeMutableBufferPointer { table in
            for offset in 0..<count {
                table[destination + offset] = TableEntity.rawValue(references[source + offset])
            }
        }
    }

    /// Writes the functions `indices` name among `functions` from `destination` on.
    ///
    /// - Precondition: every index is within `functions`.
    mutating func initialize(functions indices: [UInt32], of functions: ImmutableArray<InternalFunction>, to destination: Int) throws {
        let (destinationEnd, destinationOverflow) = destination.addingReportingOverflow(indices.count)
        guard !destinationOverflow, destinationEnd <= elements.count else {
            throw Trap(.tableOutOfBounds(destinationEnd))
        }
        elements.withUnsafeMutableBufferPointer { table in
            for (offset, index) in indices.enumerated() {
                table[destination + offset] = functions[Int(index)].bitPattern
            }
        }
    }

    mutating func fill(repeating value: Reference, from index: Int, count: Int) throws {
        let (end, overflow) = index.addingReportingOverflow(count)
        guard !overflow, end <= elements.count else { throw Trap(.tableOutOfBounds(end)) }
        guard count > 0 else { return }

        let raw = Self.rawValue(value)
        elements.withUnsafeMutableBufferPointer {
            $0[index..<index + count].initialize(repeating: raw)
        }
    }

    static func copy(
        _ sourceTable: UnsafeBufferPointer<Int>,
        _ destinationTable: UnsafeMutableBufferPointer<Int>,
        from source: Int, to destination: Int, count: Int
    ) throws {
        let (destinationEnd, destinationOverflow) = destination.addingReportingOverflow(count)
        let (sourceEnd, sourceOverflow) = source.addingReportingOverflow(count)

        guard !destinationOverflow, destinationEnd <= destinationTable.count else {
            throw Trap(.tableOutOfBounds(Int(destinationEnd)))
        }
        guard !sourceOverflow, sourceEnd <= sourceTable.count else {
            throw Trap(.tableOutOfBounds(Int(sourceEnd)))
        }

        guard count > 0,
            let sourceBase = sourceTable.baseAddress,
            let destinationBase = destinationTable.baseAddress
        else { return }

        // A slot is a bare address, so the elements can be moved with a single
        // `memmove`, which is also overlap-safe as required when the source and
        // destination tables are the same.
        let destination = UnsafeMutableRawPointer(destinationBase.advanced(by: destination))
        destination.copyMemory(
            from: sourceBase.advanced(by: source),
            byteCount: count * MemoryLayout<Int>.stride
        )
    }
}

extension TableEntity: ValidatableEntity {
    static func createOutOfBoundsError(index: Int, count: Int) -> WasmKitError {
        WasmKitError(message: .indexOutOfBounds("table", index, max: count))
    }
}

typealias InternalTable = EntityHandle<TableEntity>

extension InternalTable {
    func copy(_ sourceTable: InternalTable, from source: Int, to destination: Int, count: Int) throws {
        // Check if the source and destination tables are the same for dynamic exclusive
        // access enforcement
        if self == sourceTable {
            try withValue {
                try $0.elements.withUnsafeMutableBufferPointer {
                    try TableEntity.copy(UnsafeBufferPointer($0), $0, from: source, to: destination, count: count)
                }
            }
        } else {
            try withValue { destinationTable in
                try sourceTable.withValue { sourceTable in
                    try destinationTable.elements.withUnsafeMutableBufferPointer { dest in
                        try sourceTable.elements.withUnsafeBufferPointer { src in
                            try TableEntity.copy(src, dest, from: source, to: destination, count: count)
                        }
                    }
                }
            }
        }
    }
}

/// A WebAssembly `table` instance.
/// > Note:
/// <https://webassembly.github.io/spec/core/exec/runtime.html#table-instances>
public struct Table: Equatable {
    let handle: InternalTable
    let allocator: StoreAllocator

    init(handle: InternalTable, allocator: StoreAllocator) {
        self.handle = handle
        self.allocator = allocator
    }

    /// Creates a new WebAssembly `table` instance with the given type.
    ///
    /// - Parameters:
    ///   - store: The store that to allocate the global instance in.
    ///   - type: The type of the table instance.
    /// - Throws: `Trap` if the initial and maximum table size exceeds the resource limit.
    ///
    /// ```swift
    /// let engine = Engine()
    /// let store = Store(engine: engine)
    /// let tableType = TableType(elementType: .funcRef, limits: Limits(min: 1))
    /// let table = try Table(store: store, type: tableType)
    ///
    /// let module = try parseWasm(
    ///     bytes: try wat2wasm(#"(module (table (import "env" "table") 1 funcref))"#)
    /// )
    /// let imports: Imports = ["env": ["table": table]]
    /// let instance = try module.instantiate(store: store, imports: imports)
    /// ```
    public init(store: Store, type: TableType) throws {
        self.init(
            handle: try store.allocator.allocate(tableType: type, resourceLimiter: store.resourceLimiter),
            allocator: store.allocator
        )
    }

    /// The type of the table instance.
    public var type: TableType {
        handle.tableType
    }

    /// Accesses the element at the given index.
    public subscript(index: Int) -> Reference {
        get { handle.withValue { $0.reference(at: index) } }
        nonmutating set {
            handle.withValue { $0.elements[index] = TableEntity.rawValue(newValue) }
        }
    }
}

struct MemoryEntity: ~Copyable {
    static let pageSize = 64 * 1024

    static func maxPageCount(isMemory64: Bool) -> UInt64 {
        // The pages that fit in the 32- or 64-bit address space. Shift in the
        // UInt64 domain: `1 << 32` would be evaluated as `Int`, which is 32 bits
        // wide on targets like riscv32, wrapping to zero and rejecting every guest
        // that declares a memory.
        (UInt64(1) << (isMemory64 ? 48 : 16))
    }

    private struct MallocStorage {
        var buffer: UnsafeMutableBufferPointer<UInt8>

        init(byteSize: Int, isMemory64: Bool, engineConfiguration: EngineConfiguration) throws(Trap) {
            // The guest picks this size, so an allocation the host cannot satisfy
            // has to be an error rather than an abort.
            guard let storage = FailableAllocation.allocateZeroed(byteCount: byteSize) else {
                throw Trap(.initialMemorySizeExceedsLimit(byteSize: byteSize))
            }
            buffer = UnsafeMutableBufferPointer<UInt8>(
                start: storage.assumingMemoryBound(to: UInt8.self), count: byteSize
            )
        }

        var data: UnsafeBufferPointer<UInt8> {
            UnsafeBufferPointer(buffer)
        }
        var baseAddress: UnsafeMutableRawPointer? {
            UnsafeMutableRawPointer(buffer.baseAddress)
        }

        var byteCount: Int {
            buffer.count
        }

        var trapGuardReservationSize: Int { 0 }

        mutating func grow(to newByteCount: Int) throws {
            let oldByteCount = buffer.count
            let delta = newByteCount - oldByteCount
            // A guest's allocator grows its memory a little at a time, and copying the whole
            // memory into a new allocation each time made growing quadratic: a page at a time
            // to 128 MiB took over half a minute. Extending the allocation lets the allocator
            // grow a large block in place or move its pages instead. Only the new bytes are
            // zeroed, which touches them; a growth by at least the current size still goes
            // through a fresh zeroed allocation, whose pages cost nothing until used, and whose
            // copy is paid for by the doubling.
            if delta > 0, delta < oldByteCount, let old = buffer.baseAddress,
                let grown = FailableAllocation.reallocate(UnsafeMutableRawPointer(old), byteCount: newByteCount)
            {
                (grown + oldByteCount).initializeMemory(as: UInt8.self, repeating: 0, count: delta)
                buffer = UnsafeMutableBufferPointer(start: grown.assumingMemoryBound(to: UInt8.self), count: newByteCount)
                return
            }
            guard let raw = FailableAllocation.allocateZeroed(byteCount: newByteCount) else {
                throw Trap(.initialMemorySizeExceedsLimit(byteSize: newByteCount))
            }
            let storage = UnsafeMutableBufferPointer<UInt8>(
                start: raw.assumingMemoryBound(to: UInt8.self), count: newByteCount
            )
            let oldStorage = self.buffer
            if oldStorage.count > 0 {
                storage.baseAddress!.update(from: oldStorage.baseAddress!, count: oldStorage.count)
            }
            FailableAllocation.deallocate(oldStorage.baseAddress)
            self.buffer = storage
        }

        func deallocate() {
            FailableAllocation.deallocate(buffer.baseAddress)
        }
    }

    /// Backing storage for a linear memory; shared memories are the `.shared` case.
    private enum Storage {
        #if (os(macOS) || os(iOS) || os(Linux) || os(Android)) && !$Embedded
            case mprotect(MprotectLinearMemory)
            case shared(SharedMemoryStorage)
        #endif
        case malloc(MallocStorage)

        init(
            initialBytes: Int,
            maxBytes: Int,
            isMemory64: Bool,
            isShared: Bool,
            engineConfiguration: EngineConfiguration
        ) throws(Trap) {
            if isShared {
                #if (os(macOS) || os(iOS) || os(Linux) || os(Android)) && !$Embedded
                    self = .shared(try SharedMemoryStorage(initialBytes: initialBytes, maxBytes: maxBytes, isMemory64: isMemory64, engineConfiguration: engineConfiguration))
                    return
                #else
                    throw Trap(.sharedMemoryRequiresMprotect)
                #endif
            }

            #if (os(macOS) || os(iOS) || os(Linux) || os(Android)) && !$Embedded
                if !isMemory64, engineConfiguration.memoryBoundsChecking == .mprotect {
                    let reservationSize = MprotectLinearMemory.wasm32ReservationSize(offsetGuardSize: engineConfiguration.memoryOffsetGuardSize)
                    do {
                        self = .mprotect(try MprotectLinearMemory(committedSize: initialBytes, reservationSize: reservationSize))
                        return
                    } catch {
                        // Fall back to malloc if mprotect fails for some reasons (e.g. vm.max_map_count exhaustion on Linux)
                    }
                }
            #endif
            self = .malloc(try MallocStorage(byteSize: initialBytes, isMemory64: isMemory64, engineConfiguration: engineConfiguration))
        }

        var data: UnsafeBufferPointer<UInt8> {
            switch self {
            #if (os(macOS) || os(iOS) || os(Linux) || os(Android)) && !$Embedded
                case .mprotect(let memory):
                    return memory.makeBufferPointer()
            #endif
            case .malloc(let buffer):
                return buffer.data
            #if (os(macOS) || os(iOS) || os(Linux) || os(Android)) && !$Embedded
                case .shared(let shared):
                    return UnsafeBufferPointer(
                        start: shared.basePointer.assumingMemoryBound(to: UInt8.self),
                        count: shared.currentByteCount.load(ordering: .acquiring)
                    )
            #endif
            }
        }

        var baseAddress: UnsafeMutableRawPointer? {
            switch self {
            #if (os(macOS) || os(iOS) || os(Linux) || os(Android)) && !$Embedded
                case .mprotect(let memory):
                    return memory.baseAddress
            #endif
            case .malloc(let buffer):
                return buffer.baseAddress
            #if (os(macOS) || os(iOS) || os(Linux) || os(Android)) && !$Embedded
                case .shared(let shared):
                    return shared.basePointer
            #endif
            }
        }

        var byteCount: Int {
            switch self {
            #if (os(macOS) || os(iOS) || os(Linux) || os(Android)) && !$Embedded
                case .mprotect(let memory):
                    return memory.committedSize
            #endif
            case .malloc(let buffer):
                return buffer.byteCount
            #if (os(macOS) || os(iOS) || os(Linux) || os(Android)) && !$Embedded
                case .shared(let shared):
                    return shared.currentByteCount.load(ordering: .acquiring)
            #endif
            }
        }

        var trapGuardReservationSize: Int {
            switch self {
            #if (os(macOS) || os(iOS) || os(Linux) || os(Android)) && !$Embedded
                case .mprotect(let memory):
                    return memory.reservationSize
            #endif
            case .malloc(let buffer):
                return buffer.trapGuardReservationSize
            #if (os(macOS) || os(iOS) || os(Linux) || os(Android)) && !$Embedded
                case .shared(let shared):
                    return shared.reservationSize
            #endif
            }
        }

        /// The `Ms` bound for the fast-path software check. Equal to `byteCount` for
        /// inline memories, but the (constant) guard-page reservation for shared memory,
        /// whose real bound is enforced by the guard pages via the trap guard.
        var boundsCheckLimit: Int {
            switch self {
            #if (os(macOS) || os(iOS) || os(Linux) || os(Android)) && !$Embedded
                case .mprotect(let memory):
                    return memory.committedSize
            #endif
            case .malloc(let buffer):
                return buffer.byteCount
            #if (os(macOS) || os(iOS) || os(Linux) || os(Android)) && !$Embedded
                case .shared(let shared):
                    return shared.reservationSize
            #endif
            }
        }

        /// Grows by `pageCount` pages and returns the old page count, or -1 if rejected
        /// (over the maximum or the resource limit). Shared memory serializes its own
        /// bounds/limiter/commit atomically; the single-threaded backings check then commit.
        mutating func grow(by pageCount: Int, maxPageCount: UInt64, resourceLimiter: any ResourceLimiter) throws -> Int {
            switch self {
            #if (os(macOS) || os(iOS) || os(Linux) || os(Android)) && !$Embedded
                case .mprotect(var memory):
                    guard let target = try Self.checkGrow(currentBytes: memory.committedSize, by: pageCount, maxPageCount: maxPageCount, resourceLimiter: resourceLimiter) else { return -1 }
                    try memory.grow(to: target.newByteCount)
                    self = .mprotect(memory)
                    return target.oldPages
            #endif
            case .malloc(var buffer):
                guard let target = try Self.checkGrow(currentBytes: buffer.byteCount, by: pageCount, maxPageCount: maxPageCount, resourceLimiter: resourceLimiter) else { return -1 }
                try buffer.grow(to: target.newByteCount)
                self = .malloc(buffer)
                return target.oldPages
            #if (os(macOS) || os(iOS) || os(Linux) || os(Android)) && !$Embedded
                case .shared(let shared):
                    return try shared.grow(by: pageCount, resourceLimiter: resourceLimiter)
            #endif
            }
        }

        /// Bounds + resource-limit check shared by the single-threaded backings. Returns the
        /// old page count and the target byte size, or `nil` if the grow is rejected.
        private static func checkGrow(
            currentBytes: Int, by pageCount: Int, maxPageCount: UInt64, resourceLimiter: any ResourceLimiter
        ) throws -> (oldPages: Int, newByteCount: Int)? {
            let oldPages = currentBytes / MemoryEntity.pageSize
            // `maxPageCount` is `UInt64.max` for a memory64, so neither the page
            // total nor its byte count is bounded by the check below on its own.
            let (newPageCount, pageOverflow) = oldPages.addingReportingOverflow(pageCount)
            guard !pageOverflow, newPageCount <= maxPageCount else { return nil }
            let (newByteCount, byteOverflow) = newPageCount.multipliedReportingOverflow(by: MemoryEntity.pageSize)
            guard !byteOverflow else { return nil }
            guard try resourceLimiter.limitMemoryGrowth(to: newByteCount) else { return nil }
            return (oldPages, newByteCount)
        }

        func deallocate() {
            switch self {
            #if (os(macOS) || os(iOS) || os(Linux) || os(Android)) && !$Embedded
                case .mprotect(let memory):
                    memory.deallocate()
            #endif
            case .malloc(let buffer):
                buffer.deallocate()
            #if (os(macOS) || os(iOS) || os(Linux) || os(Android)) && !$Embedded
                case .shared:
                    // Ref-counted; ARC frees the backing when the last importer is released.
                    break
            #endif
            }
        }
    }
    private var storage: Storage
    let maxPageCount: UInt64
    let limit: Limits

    /// The shared backing's `atomic.wait`/`notify` parking lot, or nil if not shared.
    var sharedParkingLot: AtomicParkingLot? {
        #if (os(macOS) || os(iOS) || os(Linux) || os(Android)) && !$Embedded
            if case .shared(let shared) = storage { return shared.parkingLot }
        #endif
        return nil
    }

    init(_ memoryType: MemoryType, engineConfiguration: EngineConfiguration, resourceLimiter: any ResourceLimiter) throws {
        // A memory64 minimum can name more pages than `Int` can hold bytes for, so
        // the byte count has to be computed before it can be range-checked.
        let (initialBytes, initialOverflow) = Int(clamping: memoryType.min).multipliedReportingOverflow(by: Self.pageSize)
        guard !initialOverflow else {
            throw Trap(.initialMemorySizeExceedsLimit(byteSize: Int.max))
        }
        guard try resourceLimiter.limitMemoryGrowth(to: initialBytes) else {
            throw Trap(.initialMemorySizeExceedsLimit(byteSize: initialBytes))
        }

        let defaultMaxPageCount = Self.maxPageCount(isMemory64: memoryType.isMemory64)
        let maxPages = memoryType.max ?? defaultMaxPageCount
        // Clamp an overflowing maximum rather than failing; the real cap is enforced at grow.
        let (product, overflow) = Int(clamping: maxPages).multipliedReportingOverflow(by: Self.pageSize)
        let maxBytes = overflow ? (Int.max / Self.pageSize) * Self.pageSize : product

        self.storage = try Storage(
            initialBytes: initialBytes,
            maxBytes: maxBytes,
            isMemory64: memoryType.isMemory64,
            isShared: memoryType.shared,
            engineConfiguration: engineConfiguration
        )

        maxPageCount = maxPages
        limit = memoryType
    }

    #if (os(macOS) || os(iOS) || os(Linux) || os(Android)) && !$Embedded
        /// Creates a memory entity for a shared memory backed by pre-allocated `SharedMemoryStorage`.
        init(_ memoryType: MemoryType, sharedStorage: SharedMemoryStorage) {
            precondition(memoryType.shared)
            self.storage = .shared(sharedStorage)
            self.maxPageCount = memoryType.max ?? Self.maxPageCount(isMemory64: memoryType.isMemory64)
            self.limit = memoryType
        }
    #endif

    deinit {
        // Frees the inline `.mprotect`/`.malloc` backing. `.shared` is a no-op: ARC
        // releases the ref-counted backing when `storage` is torn down.
        storage.deallocate()
    }

    var data: UnsafeBufferPointer<UInt8> { storage.data }

    var baseAddress: UnsafeMutableRawPointer? { storage.baseAddress }

    var byteCount: Int { storage.byteCount }

    var boundsCheckLimit: Int { storage.boundsCheckLimit }

    var trapGuardReservationSize: Int { storage.trapGuardReservationSize }

    /// Whether the memory's limits refuse growing it by `pageCount` pages, which ``grow(by:resourceLimiter:)``
    /// would report as -1 without asking the resource limiter.
    func refusesGrowth(by pageCount: Int) -> Bool {
        let (newPageCount, pageOverflow) = (byteCount / MemoryEntity.pageSize).addingReportingOverflow(pageCount)
        return pageOverflow || UInt64(newPageCount) > maxPageCount
            || newPageCount.multipliedReportingOverflow(by: MemoryEntity.pageSize).overflow
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/exec/modules.html#grow-mem>
    mutating func grow(by pageCount: Int, resourceLimiter: any ResourceLimiter) throws -> Value {
        let oldPages = try storage.grow(by: pageCount, maxPageCount: maxPageCount, resourceLimiter: resourceLimiter)
        guard oldPages >= 0 else {
            return limit.isMemory64 ? .i64((-1 as Int64).unsigned) : .i32((-1 as Int32).unsigned)
        }
        return limit.isMemory64 ? .i64(UInt64(oldPages)) : .i32(UInt32(oldPages))
    }

    mutating func copy(from source: UInt64, to destination: UInt64, count: UInt64) throws {
        let (destinationEnd, destinationOverflow) = destination.addingReportingOverflow(count)
        let (sourceEnd, sourceOverflow) = source.addingReportingOverflow(count)

        let byteCount = byteCount
        guard !destinationOverflow, destinationEnd <= byteCount,
            !sourceOverflow, sourceEnd <= byteCount
        else {
            throw Trap(.memoryOutOfBounds)
        }
        let count = Int(count)
        guard count > 0, let baseAddress = baseAddress else { return }
        // Both ranges have been bounds-checked above, so a single `memmove` is
        // enough here. `memmove` is overlap-safe, which `memory.copy` requires.
        baseAddress.advanced(by: Int(destination)).copyMemory(
            from: baseAddress.advanced(by: Int(source)),
            byteCount: count
        )
    }

    /// Takes the segment's bytes rather than its handle: reading one entity
    /// handle from inside another's `withValue` is what made this crash in a
    /// release build. See ``Execution/memoryInit(sp:immediate:)``.
    mutating func initialize(_ segmentBytes: ByteSlice, from source: UInt32, to destination: UInt64, count: UInt32) throws {
        let (destinationEnd, destinationOverflow) = destination.addingReportingOverflow(UInt64(count))
        let (sourceEnd, sourceOverflow) = source.addingReportingOverflow(count)

        let byteCount = byteCount
        guard !destinationOverflow, destinationEnd <= byteCount,
            !sourceOverflow, sourceEnd <= segmentBytes.count
        else {
            throw Trap(.memoryOutOfBounds)
        }
        segmentBytes.withUnsafeBufferPointer { segment in
            guard
                let memory = baseAddress,
                let segment = UnsafeRawPointer(segment.baseAddress)
            else { return }
            let dest = memory.advanced(by: Int(destination))
            let src = segment.advanced(by: Int(source))
            dest.copyMemory(from: src, byteCount: Int(count))
        }
    }

    /// Arranges for `segments` to be written into the memory when the chunks
    /// they are in are first accessed, instead of now.
    ///
    /// - Parameter segments: sorted by offset, not overlapping, not empty, all within the memory.
    /// - Returns: false if this memory cannot do that. Nothing was written then.
    mutating func initializeLazily(segments: [(offset: Int, bytes: ByteSlice)], source: [DataSegment]) -> Bool {
        #if os(Linux) && !$Embedded
            guard case .mprotect(var memory) = storage, memory.lazyData == nil,
                let first = segments.first, let last = segments.last
            else { return false }
            let chunkSize = 1 << LazyDataImage.chunkShift
            let start = first.offset & ~(chunkSize - 1)
            let end = (last.offset + last.bytes.count + chunkSize - 1) & ~(chunkSize - 1)
            // A memory is a whole number of 64 KiB pages, and so of chunks.
            guard end - start >= LazyDataImage.minimumByteCount, end <= memory.committedSize,
                let image = LazyDataImage(base: memory.baseAddress, start: start, end: end, segments: segments, source: source)
            else { return false }
            memory.lazyData = image
            storage = .mprotect(memory)
            return true
        #else
            return false
        #endif
    }

    /// Makes sure `count` bytes at `offset` have their contents, for a memory
    /// some of whose data segments are written when they are first accessed.
    ///
    /// Reading or writing the memory does that by itself. Only a pointer into
    /// the memory that is handed to something outside the process's own code,
    /// a system call, needs it done first.
    @inline(__always)
    func makePresent(offset: Int, count: Int) {
        #if os(Linux) && !$Embedded
            if case .mprotect(let memory) = storage, let lazyData = memory.lazyData {
                lazyData.makePresent(offset: offset, count: count)
            }
        #endif
    }

    /// Makes the pages of a range that is about to be written present, where the system
    /// can do that at once. Their contents do not change.
    ///
    /// - Precondition: the range is within the memory.
    func populate(offset: Int, count: Int) {
        precondition(offset >= 0 && count >= 0 && offset <= byteCount - count)
        guard let baseAddress else { return }
        #if !$Embedded
            SystemVirtualMemory.populate(baseAddress + offset, count: count)
        #endif
    }

    mutating func write(offset: Int, bytes: ByteSlice) throws {
        let (endOffset, overflow) = offset.addingReportingOverflow(bytes.count)
        guard !overflow, endOffset <= byteCount else {
            throw Trap(.memoryOutOfBounds)
        }
        guard bytes.count > 0 else { return }
        bytes.withUnsafeBufferPointer { source in
            baseAddress!.advanced(by: offset).assumingMemoryBound(to: UInt8.self).update(from: source.baseAddress!, count: bytes.count)
        }
    }

    mutating func fill(offset: Int, value: UInt8, count: Int) throws {
        let (endOffset, overflow) = offset.addingReportingOverflow(count)
        guard !overflow, endOffset <= byteCount else {
            throw Trap(.memoryOutOfBounds)
        }
        guard count > 0 else { return }
        baseAddress!.advanced(by: offset).assumingMemoryBound(to: UInt8.self).update(repeating: value, count: count)
    }
}

extension MemoryEntity: ValidatableEntity {
    static func createOutOfBoundsError(index: Int, count: Int) -> WasmKitError {
        WasmKitError(message: .indexOutOfBounds("memory", index, max: count))
    }
}

typealias InternalMemory = EntityHandle<MemoryEntity>

extension InternalMemory {
    /// Implements `memory.copy` from `sourceMemory` into this memory, which may
    /// be the same memory.
    func copy(from sourceMemory: InternalMemory, sourceOffset: UInt64, destOffset: UInt64, count: UInt64) throws {
        if self == sourceMemory {
            try withValue { try $0.copy(from: sourceOffset, to: destOffset, count: count) }
            return
        }
        // Read the source's extent before opening this memory's access: reaching
        // through a second entity handle from inside `withValue` miscompiles in a
        // release build (see ``Execution/memoryInit(sp:immediate:)``).
        let (sourceBase, sourceByteCount) = sourceMemory.withValue { ($0.baseAddress, $0.byteCount) }
        try withValue { destination in
            let (destinationEnd, destinationOverflow) = destOffset.addingReportingOverflow(count)
            let (sourceEnd, sourceOverflow) = sourceOffset.addingReportingOverflow(count)
            guard !destinationOverflow, destinationEnd <= destination.byteCount,
                !sourceOverflow, sourceEnd <= sourceByteCount
            else {
                throw Trap(.memoryOutOfBounds)
            }
            let count = Int(count)
            guard count > 0, let destinationBase = destination.baseAddress, let sourceBase else { return }
            // Two memories never overlap, so a plain copy is enough.
            destinationBase.advanced(by: Int(destOffset))
                .copyMemory(from: sourceBase.advanced(by: Int(sourceOffset)), byteCount: count)
        }
    }
}

/// A WebAssembly `memory` instance.
/// > Note:
/// <https://webassembly.github.io/spec/core/exec/runtime.html#memory-instances>
public struct Memory: Equatable {
    let handle: InternalMemory
    let allocator: StoreAllocator

    init(handle: InternalMemory, allocator: StoreAllocator) {
        self.handle = handle
        self.allocator = allocator
    }

    /// Creates a new WebAssembly `memory` instance with the given type.
    ///
    /// - Parameters:
    ///   - store: The store that to allocate the global instance in.
    ///   - type: The type of the memory instance.
    /// - Throws: `Trap` if the initial and maximum memory size exceeds the resource limit.
    ///
    /// ```swift
    /// import WasmKit
    /// import WAT
    ///
    /// let engine = Engine()
    /// let store = Store(engine: engine)
    /// let memoryType = MemoryType(min: 1, max: nil)
    /// let memory = try Memory(store: store, type: memoryType)
    ///
    /// let module = try parseWasm(
    ///     bytes: try wat2wasm(#"(module (memory (import "env" "memory") 1))"#)
    /// )
    /// let imports: Imports = ["env": ["memory": memory]]
    /// let instance = try module.instantiate(store: store, imports: imports)
    /// ```
    public init(store: Store, type: MemoryType) throws {
        // Validate the memory type because the type is not validated at instantiation time.
        try ModuleValidator.checkMemoryType(type, features: store.engine.configuration.features)

        self.init(
            handle: try store.allocator.allocate(memoryType: type, engineConfiguration: store.engine.configuration, resourceLimiter: store.resourceLimiter),
            allocator: store.allocator
        )
    }

    #if (os(macOS) || os(iOS) || os(Linux) || os(Android)) && !$Embedded
        /// Creates a store-local wrapper around a store-independent shared-memory backing.
        ///
        /// The resulting ``Memory`` belongs to `store` and must not be shared
        /// between stores. Multiple wrappers made from the same
        /// ``SharedMemory`` observe the same bytes, growth, and atomic
        /// wait/notify state.
        public init(store: Store, sharedMemory: SharedMemory) {
            self.init(store: store, type: sharedMemory.type, sharedStorage: sharedMemory.storage)
        }

        /// Wrap an existing `SharedMemoryStorage` in a new `Memory`, so one shared memory can
        /// be imported into child `Store`s (the `wasi_thread_spawn` path).
        init(store: Store, type: MemoryType, sharedStorage: SharedMemoryStorage) {
            self.init(
                handle: store.allocator.allocate(memoryType: type, sharedStorage: sharedStorage),
                allocator: store.allocator
            )
        }
    #endif

    /// Returns a copy of the memory data.
    @available(*, deprecated, message: "Use `withUnsafeBufferPointer(offset:count:_:)` or `withUnsafeMutableBufferPointer(offset:count:_:)` instead")
    public var data: [UInt8] {
        handle.withValue {
            $0.makePresent(offset: 0, count: $0.byteCount)
            return Array($0.data)
        }
    }

    /// The type of the memory instance.
    public var type: MemoryType {
        handle.withValue { $0.limit }
    }

    /// The current size of the memory in bytes.
    public var byteCount: Int {
        handle.withValue { $0.byteCount }
    }
}

extension Memory: GuestMemory {
    /// Executes the given closure with an immutable buffer pointer to the host memory region mapped as guest memory.
    ///
    /// - Throws: A ``Trap`` for an out of bounds memory access if the `count` bytes at
    ///   `offset` do not lie inside the memory. An empty range is accepted at any `offset`.
    public func withUnsafeBufferPointer<T>(
        offset: UInt,
        count: Int,
        _ body: (UnsafeRawBufferPointer) throws -> T
    ) throws -> T {
        try withUnsafeMutableBufferPointer(offset: offset, count: count) { buffer in
            try body(UnsafeRawBufferPointer(buffer))
        }
    }

    /// Executes the given closure with a mutable buffer pointer to the host memory region mapped as guest memory.
    ///
    /// - Throws: A ``Trap`` for an out of bounds memory access if the `count` bytes at
    ///   `offset` do not lie inside the memory. An empty range is accepted at any `offset`.
    public func withUnsafeMutableBufferPointer<T>(
        offset: UInt,
        count: Int,
        _ body: (UnsafeMutableRawBufferPointer) throws -> T
    ) throws -> T {
        precondition(count >= 0, "Negative byte count")
        // An empty range is never dereferenced, so it may start anywhere,
        // including past the end of memory or in a memory with no storage.
        guard count > 0 else { return try body(UnsafeMutableRawBufferPointer(start: nil, count: 0)) }
        return try handle.withValue { memory in
            // Written so that neither side can overflow, whatever `offset` is.
            guard count <= memory.byteCount, offset <= UInt(memory.byteCount - count) else {
                throw Trap(.memoryOutOfBounds)
            }
            guard let base = memory.baseAddress else {
                preconditionFailure("Memory has no base address")
            }
            // `body` may pass the buffer to a system call.
            memory.makePresent(offset: Int(offset), count: count)
            let start = base.advanced(by: Int(offset))
            return try body(UnsafeMutableRawBufferPointer(start: start, count: count))
        }
    }
}

/// An entity representing a WebAssembly `global` instance storage.
struct GlobalEntity /* : ~Copyable */ {
    /// The raw, untagged 16-byte storage of the global's value.
    ///
    /// Scalar values (`i32`, `i64`, `f32`, `f64` and references) live in `lo`
    /// and leave `hi` zero; only `v128` uses both halves. The static type of a
    /// global never changes, so the shape is known at translation time and the
    /// `global.get`/`global.set` handlers are split by shape
    /// (`globalGet`/`globalGetV128`) instead of testing a tag at run time.
    var rawStorage: V128Storage

    var value: Value {
        get {
            switch globalType.valueType {
            case .v128:
                return .v128(rawStorage.value)
            case .i32, .i64, .f32, .f64, .ref:
                return UntypedValue(storage: rawStorage.lo).cast(to: globalType.valueType)
            }
        }
        set {
            rawStorage = GlobalEntity.rawStorage(of: newValue)
        }
    }
    let globalType: GlobalType

    private static func rawStorage(of value: Value) -> V128Storage {
        switch value {
        case .v128(let v):
            return V128Storage(v)
        case .i32, .i64, .f32, .f64, .ref:
            return V128Storage(lo: UntypedValue(value).storage, hi: 0)
        }
    }

    init(globalType: GlobalType, initialValue: Value) throws {
        try initialValue.checkType(globalType.valueType)
        self.rawStorage = GlobalEntity.rawStorage(of: initialValue)
        self.globalType = globalType
    }
}

extension GlobalEntity: ValidatableEntity {
    static func createOutOfBoundsError(index: Int, count: Int) -> WasmKitError {
        WasmKitError(message: .indexOutOfBounds("global", index, max: count))
    }
}

typealias InternalGlobal = EntityHandle<GlobalEntity>

/// A WebAssembly `global` instance.
/// > Note:
/// <https://webassembly.github.io/spec/core/exec/runtime.html#global-instances>
public struct Global: Equatable {
    let handle: InternalGlobal
    let allocator: StoreAllocator

    /// The value of the global instance.
    public var value: Value {
        handle.value
    }

    /// Assigns a new value to the global instance.
    ///
    /// - Parameter value: The new value to assign.
    /// - Throws: `Trap` if the global is immutable.
    public func assign(_ value: Value) throws {
        try handle.withValue { global in
            guard global.globalType.mutability == .variable else {
                throw Trap(.cannotAssignToImmutableGlobal)
            }
            try value.checkType(global.globalType.valueType)
            global.value = value
        }
    }

    init(handle: InternalGlobal, allocator: StoreAllocator) {
        self.handle = handle
        self.allocator = allocator
    }

    /// Initializes a new global instance with the given type and initial value.
    /// The returned global instance may be used to instantiate a new
    /// WebAssembly module.
    @available(*, deprecated, renamed: "init(store:type:value:)")
    public init(globalType: GlobalType, initialValue: Value, store: Store) {
        try! self.init(store: store, type: globalType, value: initialValue)
    }

    /// Create a new WebAssembly `global` instance.
    ///
    /// - Parameters:
    ///   - store: The store that to allocate the global instance in.
    ///   - type: The type of the global instance.
    ///   - value: Initial value of the global instance.
    /// - Throws: `Trap` if the initial value does not match the global type.
    ///
    /// ```swift
    /// import WasmKit
    /// import WAT
    ///
    /// let engine = Engine()
    /// let store = Store(engine: engine)
    /// let globalType = GlobalType(mutability: .constant, valueType: .i32)
    /// let i32Global = try Global(store: store, type: globalType, value: .i32(42))
    ///
    /// let module = try parseWasm(
    ///     bytes: try wat2wasm(#"(module (global (import "env" "i32-global") i32))"#)
    /// )
    /// let imports: Imports = ["env": ["i32-global": i32Global]]
    /// let instance = try module.instantiate(store: store, imports: imports)
    /// ```
    public init(store: Store, type: GlobalType, value: Value) throws {
        let handle = try store.allocator.allocate(globalType: type, initialValue: value)
        self.init(handle: handle, allocator: store.allocator)
    }
}

/// A WebAssembly `tag` instance.
/// > Note:
/// <https://webassembly.github.io/spec/core/exec/runtime.html#syntax-taginst>
public struct Tag: Equatable {
    let handle: InternalTag
    let allocator: StoreAllocator

    init(handle: InternalTag, allocator: StoreAllocator) {
        self.handle = handle
        self.allocator = allocator
    }

    /// Create a new WebAssembly `tag` instance.
    ///
    /// - Parameters:
    ///   - store: The store to allocate the tag instance in.
    ///   - type: The function type describing the tag's parameters.
    public init(store: Store, type: FunctionType) {
        let handle = store.allocator.allocate(tagType: store.engine.internType(type))
        self.init(handle: handle, allocator: store.allocator)
    }
}

/// > Note:
/// <https://webassembly.github.io/spec/core/exec/runtime.html#element-instances>
/// A set of function indices of one instance.
struct FunctionIndexSet {
    private var words: [UInt64] = []

    mutating func insert(_ index: FunctionIndex) {
        let word = Int(index / 64)
        if word >= words.count { words.append(contentsOf: repeatElement(0, count: word + 1 - words.count)) }
        words[word] |= 1 << UInt64(index % 64)
    }

    mutating func insert(contentsOf indices: [FunctionIndex]) {
        guard let highest = indices.max() else { return }
        let wordCount = Int(highest / 64) + 1
        if wordCount > words.count { words.append(contentsOf: repeatElement(0, count: wordCount - words.count)) }
        words.withUnsafeMutableBufferPointer { words in
            for index in indices { words[Int(index / 64)] |= 1 << UInt64(index % 64) }
        }
    }

    func contains(_ index: FunctionIndex) -> Bool {
        let word = Int(index / 64)
        return word < words.count && words[word] & (1 << UInt64(index % 64)) != 0
    }
}

struct ElementSegmentEntity {
    let type: ReferenceType
    var references: [Reference]

    mutating func drop() {
        self.references = []
    }
}

extension ElementSegmentEntity: ValidatableEntity {
    static func createOutOfBoundsError(index: Int, count: Int) -> WasmKitError {
        WasmKitError(message: .indexOutOfBounds("element", index, max: count))
    }
}

typealias InternalElementSegment = EntityHandle<ElementSegmentEntity>

/// > Note:
/// <https://webassembly.github.io/spec/core/exec/runtime.html#syntax-datainst>
struct DataSegmentEntity {
    /// Bytes stored in this data instance.
    let data: ByteSlice

    mutating func drop() {
        self = DataSegmentEntity(data: ByteSlice())
    }
}

typealias InternalDataSegment = EntityHandle<DataSegmentEntity>

/// > Note:
/// <https://webassembly.github.io/spec/core/exec/runtime.html#syntax-taginst>
struct TagEntity {
    let type: InternedFuncType
}

extension TagEntity: ValidatableEntity {
    static func createOutOfBoundsError(index: Int, count: Int) -> WasmKitError {
        WasmKitError(message: .indexOutOfBounds("tag", index, max: count))
    }
}

typealias InternalTag = EntityHandle<TagEntity>

/// > Note:
/// <https://webassembly.github.io/spec/core/exec/runtime.html#syntax-externval>
public enum ExternalValue: Equatable {
    case function(Function)
    case table(Table)
    case memory(Memory)
    case global(Global)
    case tag(Tag)

    init(handle: InternalExternalValue, store: Store) {
        switch handle {
        case .function(let function):
            self = .function(Function(handle: function, store: store))
        case .table(let table):
            self = .table(Table(handle: table, allocator: store.allocator))
        case .memory(let memory):
            self = .memory(Memory(handle: memory, allocator: store.allocator))
        case .global(let global):
            self = .global(Global(handle: global, allocator: store.allocator))
        case .tag(let tag):
            self = .tag(Tag(handle: tag, allocator: store.allocator))
        }
    }

    func internalize() -> (InternalExternalValue, StoreAllocator) {
        switch self {
        case .function(let function):
            return (.function(function.handle), function.store.allocator)
        case .table(let table):
            return (.table(table.handle), table.allocator)
        case .memory(let memory):
            return (.memory(memory.handle), memory.allocator)
        case .global(let global):
            return (.global(global.handle), global.allocator)
        case .tag(let tag):
            return (.tag(tag.handle), tag.allocator)
        }
    }
}

enum InternalExternalValue {
    case function(InternalFunction)
    case table(InternalTable)
    case memory(InternalMemory)
    case global(InternalGlobal)
    case tag(InternalTag)
}

extension InternalInstance {
    var instructionMapping: DebuggerInstructionMapping { withValue { $0.instructionMapping } }
    var types: [FunctionType] { withValue { $0.types } }
    var typeCanonicalizer: TypeCanonicalizer { TypeCanonicalizer(typeIDs: withValue { $0.typeIDs }) }
    var functions: ImmutableArray<InternalFunction> { withValue { $0.functions } }
    var tables: ImmutableArray<InternalTable> { withValue { $0.tables } }
    var memories: ImmutableArray<InternalMemory> { withValue { $0.memories } }
    var globals: ImmutableArray<InternalGlobal> { withValue { $0.globals } }
    var globalTypes: [GlobalType] { withValue { $0.globalTypes } }
    var tags: ImmutableArray<InternalTag> { withValue { $0.tags } }
    var elementSegments: ImmutableArray<InternalElementSegment> { withValue { $0.elementSegments } }
    var dataSegments: ImmutableArray<InternalDataSegment> { withValue { $0.dataSegments } }
    var exports: [String: InternalExternalValue] { withValue { $0.exports } }
    var functionRefs: FunctionIndexSet { withValue { $0.functionRefs } }
    var features: WasmFeatureSet { withValue { $0.features } }
    var isDebuggable: Bool { withValue { $0.isDebuggable } }
}

extension InternalTable {
    var elementCount: Int { withValue { $0.elements.count } }
    /// The raw slot at `index`; `0` is the null reference.
    func rawElement(at index: Int) -> Int { withValue { $0.elements[index] } }
    func reference(at index: Int) -> Reference { withValue { $0.reference(at: index) } }
    var tableType: TableType { withValue { $0.tableType } }
    var limits: Limits { withValue { $0.limits } }
}

extension InternalMemory {
    var limit: Limits { withValue { $0.limit } }
    var maxPageCount: UInt64 { withValue { $0.maxPageCount } }
    var byteCount: Int { withValue { $0.byteCount } }
    var data: UnsafeBufferPointer<UInt8> { withValue { $0.data } }
    var baseAddress: UnsafeMutableRawPointer? { withValue { $0.baseAddress } }
}

extension InternalGlobal {
    var value: Value { withValue { $0.value } }
    var globalType: GlobalType { withValue { $0.globalType } }
    var rawStorage: V128Storage { withValue { $0.rawStorage } }
}

extension InternalElementSegment {
    var type: ReferenceType { withValue { $0.type } }
    var references: [Reference] { withValue { $0.references } }
}

extension InternalDataSegment {
    var data: ByteSlice { withValue { $0.data } }
}

extension EntityHandle<TagEntity> {
    var type: InternedFuncType { withValue { $0.type } }
}

extension EntityHandle<HostFunctionEntity> {
    var type: InternedFuncType { withValue { $0.type } }
    var parameterTypes: [ValueType] { withValue { $0.parameterTypes } }
    var resultTypes: [ValueType] { withValue { $0.resultTypes } }
    var layout: ParameterAreaLayout { withValue { $0.layout } }
    var implementation: Function.RawImplementation { withValue { $0.implementation } }
}

extension InternalUncompiledCode {
    var locals: [ValueType] { withValue { $0.locals } }
    var expression: ByteSlice { withValue { $0.expression } }
    #if WasmDebuggingSupport
        var originalAddress: Int { withValue { $0.originalAddress } }
        var originalBodyAddress: Int { withValue { $0.originalBodyAddress } }
    #endif
}
