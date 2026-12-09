import Testing
import WAT
import WasmParser

@testable import WasmKit

@Suite
struct StoreAllocatorTests {
    @Test
    func bumpAllocatorDeallocates() {
        class NonTrivialEntity {}
        weak var weakEntity: NonTrivialEntity?
        do {
            let allocator = BumpAllocator<NonTrivialEntity>(initialCapacity: 2)
            do {
                let entity = NonTrivialEntity()
                // Allocate space placing non-trivial entity
                // This `allocate` call should retain the entity
                _ = allocator.allocate(initializing: entity)
                // Ensure that the initial page is full
                _ = allocator.allocate(initializing: entity)
                _ = allocator.allocate(initializing: entity)
                weakEntity = entity
            }
            // The entity is still alive because the allocator retains it
            #expect(weakEntity != nil)
        }
        // The entity should be deallocated when the allocator is deallocated
        #expect(weakEntity == nil)
    }

    @Test
    func storeAllocatorLeak() throws {
        weak var weakAllocator: StoreAllocator?
        do {
            let module = try parseWasm(
                bytes: wat2wasm(
                    """
                      (module
                        (memory (;0;) 0)
                        (export "a" (memory 0)))
                    """))
            let engine = try Engine()
            let store = Store(engine: engine)
            _ = try module.instantiate(store: store)
            weakAllocator = store.allocator
        }
        #expect(weakAllocator == nil)
    }

    @Test(arguments: [Limits(min: 2, max: 5), Limits(min: 2), Limits(min: 1, max: 4)])
    func tableImportRefusesTableOutsideLimits(provided: Limits) throws {
        let store = Store(engine: try Engine())
        let table = try Table(store: store, type: TableType(elementType: .funcRef, limits: provided))
        let declared = TableType(elementType: .funcRef, limits: Limits(min: 2, max: 4))
        try expectImportTypeMismatch(
            #"(module (import "host" "t" (table 2 4 funcref)))"#,
            in: store, imports: ["host": ["t": table]],
            entity: "table type for host.t",
            mismatch: "expected \(declared), got \(TableType(elementType: .funcRef, limits: provided))")
    }

    @Test
    func grownTableSatisfiesLargerImportMinimum() throws {
        let store = Store(engine: try Engine())
        let exporter = try instantiateWat(
            """
            (module
                (table (export "t") 1 funcref)
                (func (export "grow") (result i32) (table.grow (ref.null func) (i32.const 2)))
            )
            """, in: store)
        let grow = try #require(exporter.exports[function: "grow"])
        #expect(try grow() == [.i32(1)])
        let table = try #require(exporter.exports[table: "t"])
        _ = try instantiateWat(
            #"(module (import "host" "t" (table 3 funcref)))"#, in: store, imports: ["host": ["t": table]])
    }

    @Test
    func grownMemorySatisfiesLargerImportMinimum() throws {
        let store = Store(engine: try Engine())
        let exporter = try instantiateWat(
            """
            (module
                (memory (export "m") 1)
                (func (export "grow") (result i32) (memory.grow (i32.const 2)))
            )
            """, in: store)
        let grow = try #require(exporter.exports[function: "grow"])
        #expect(try grow() == [.i32(1)])
        let memory = try #require(exporter.exports[memory: "m"])
        _ = try instantiateWat(
            #"(module (import "host" "m" (memory 3)))"#, in: store, imports: ["host": ["m": memory]])
    }

    @Test(arguments: [Limits(min: 2, max: 4), Limits(min: 3, max: 3), Limits(min: 4, max: 4)])
    func tableImportAcceptsTableWithinLimits(provided: Limits) throws {
        let store = Store(engine: try Engine())
        let table = try Table(store: store, type: TableType(elementType: .funcRef, limits: provided))
        _ = try instantiateWat(
            #"(module (import "host" "t" (table 2 4 funcref)))"#, in: store, imports: ["host": ["t": table]])
    }

    @Test(arguments: [MemoryType(min: 2, max: 4), MemoryType(min: 3, max: 3)])
    func memoryImportAcceptsMemoryWithinLimits(provided: MemoryType) throws {
        let store = Store(engine: try Engine())
        let memory = try Memory(store: store, type: provided)
        _ = try instantiateWat(
            #"(module (import "host" "m" (memory 2 4)))"#, in: store, imports: ["host": ["m": memory]])
    }

    @Test(arguments: [MemoryType(min: 2, max: 5), MemoryType(min: 2), MemoryType(min: 1, max: 4)])
    func memoryImportRefusesMemoryOutsideLimits(provided: MemoryType) throws {
        let store = Store(engine: try Engine())
        let memory = try Memory(store: store, type: provided)
        try expectImportTypeMismatch(
            #"(module (import "host" "m" (memory 2 4)))"#,
            in: store, imports: ["host": ["m": memory]],
            entity: "memory type for host.m",
            mismatch: "expected \(MemoryType(min: 2, max: 4)), got \(provided)")
    }

    @Test
    func memoryImportMismatchReportsProvidedTypeAsActual() throws {
        let store = Store(engine: try Engine())
        let memory = try Memory(store: store, type: MemoryType(min: 1))
        try expectImportTypeMismatch(
            #"(module (import "host" "m" (memory 2)))"#,
            in: store, imports: ["host": ["m": memory]],
            entity: "memory type for host.m",
            mismatch: "expected \(MemoryType(min: 2)), got \(MemoryType(min: 1))")
    }

    @Test(arguments: [Limits(min: 2), Limits(min: 2, max: 4), Limits(min: 5, max: 5)])
    func tableImportWithoutMaximumAcceptsAnyMaximum(provided: Limits) throws {
        let store = Store(engine: try Engine())
        let table = try Table(store: store, type: TableType(elementType: .funcRef, limits: provided))
        _ = try instantiateWat(
            #"(module (import "host" "t" (table 2 funcref)))"#, in: store, imports: ["host": ["t": table]])
    }

    @Test(arguments: [MemoryType(min: 2), MemoryType(min: 2, max: 4), MemoryType(min: 5, max: 5)])
    func memoryImportWithoutMaximumAcceptsAnyMaximum(provided: MemoryType) throws {
        let store = Store(engine: try Engine())
        let memory = try Memory(store: store, type: provided)
        _ = try instantiateWat(
            #"(module (import "host" "m" (memory 2)))"#, in: store, imports: ["host": ["m": memory]])
    }

    // Supplying a shared memory needs one to be creatable, which it is not under ASan or on Windows.
    @Test(arguments: SpectestTests.sharedMemorySupported ? [false, true] : [false])
    func memoryImportRefusesDifferentSharedFlag(supplied: Bool) throws {
        let store = Store(engine: try Engine(configuration: EngineConfiguration(features: [.threads])))
        let suppliedType = MemoryType(min: 2, max: 4, shared: supplied)
        let memory = try Memory(store: store, type: suppliedType)
        let declared = supplied ? "(memory 2 4)" : "(memory 2 4 shared)"
        try expectImportTypeMismatch(
            #"(module (import "host" "m" \#(declared)))"#,
            in: store, imports: ["host": ["m": memory]], features: [.threads],
            entity: "memory type for host.m",
            mismatch: "expected \(MemoryType(min: 2, max: 4, shared: !supplied)), got \(suppliedType)")
    }

    @Test(arguments: [false, true])
    func memoryImportRefusesDifferentMemory64Flag(supplied: Bool) throws {
        let features: WasmFeatureSet = [.memory64]
        let store = Store(engine: try Engine(configuration: EngineConfiguration(features: features)))
        let suppliedType = MemoryType(min: 2, max: 4, isMemory64: supplied)
        let memory = try Memory(store: store, type: suppliedType)
        let declared = supplied ? "(memory 2 4)" : "(memory i64 2 4)"
        try expectImportTypeMismatch(
            #"(module (import "host" "m" \#(declared)))"#,
            in: store, imports: ["host": ["m": memory]], features: features,
            entity: "memory type for host.m",
            mismatch: "expected \(MemoryType(min: 2, max: 4, isMemory64: !supplied)), got \(suppliedType)")
    }

    @Test
    func tableImportRefusesSharedTable() throws {
        let store = Store(engine: try Engine())
        let suppliedType = TableType(elementType: .funcRef, limits: Limits(min: 2, max: 4, shared: true))
        let table = try Table(store: store, type: suppliedType)
        try expectImportTypeMismatch(
            #"(module (import "host" "t" (table 2 4 funcref)))"#,
            in: store, imports: ["host": ["t": table]],
            entity: "table type for host.t",
            mismatch: "expected \(TableType(elementType: .funcRef, limits: Limits(min: 2, max: 4))), got \(suppliedType)")
    }
}
