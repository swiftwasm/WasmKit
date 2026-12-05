import Testing
import WAT
import WasmKit
import WasmKitDynamicLoader

@Suite
struct DynamicLoaderTests {
    static let mainModule = #"""
        (module
          (import "env" "__indirect_function_table" (table 2 funcref))
          (memory (export "memory") 1)
          (global $heap (export "heap_next") (mut i32) (i32.const 1028))
          (global (export "main_value") i32 (i32.const 64))
          (global $freed (export "freed") (mut i32) (i32.const 0))
          (data (i32.const 64) "\63")
          (func $seven (export "seven") (result i32) (i32.const 7))
          (func (export "eight") (result i32) (i32.const 8))
          (func (export "malloc") (param $size i32) (result i32)
            (global.get $heap)
            (global.set $heap (i32.add (global.get $heap) (local.get $size))))
          (func (export "free") (param $address i32) (global.set $freed (local.get $address)))
          (elem (i32.const 1) $seven))
        """#

    /// 16 bytes of data aligned to 16.
    static let sideWithData = #"""
        (module
          (@custom "dylink.0" "\01\04\10\04\00\00")
          (import "env" "__memory_base" (global $memory_base i32))
          (func (export "memory_base") (result i32) (global.get $memory_base)))
        """#

    /// Two functions placed at `__table_base`.
    static let sideWithElements = #"""
        (module
          (@custom "dylink.0" "\01\04\00\00\02\00")
          (import "env" "__indirect_function_table" (table 2 funcref))
          (import "env" "__table_base" (global $table_base i32))
          (type $ret (func (result i32)))
          (func $eleven (result i32) (i32.const 11))
          (func $twelve (result i32) (i32.const 12))
          (elem (global.get $table_base) $eleven $twelve)
          (func (export "table_base") (result i32) (global.get $table_base))
          (func (export "call_slot") (param i32) (result i32) (call_indirect (type $ret) (local.get 0))))
        """#

    /// 16 bytes of data aligned to 16 and two table slots.
    static let sideWithDataAndSlots = #"""
        (module
          (@custom "dylink.0" "\01\04\10\04\02\00")
          (import "env" "__memory_base" (global $memory_base i32))
          (import "env" "__table_base" (global $table_base i32))
          (func (export "memory_base") (result i32) (global.get $memory_base))
          (func (export "table_base") (result i32) (global.get $table_base)))
        """#

    /// 16 bytes of data aligned to 16 and a start function that traps.
    static let sideTrappingAtStart = #"""
        (module
          (@custom "dylink.0" "\01\04\10\04\00\00")
          (func $trap unreachable)
          (start $trap))
        """#

    /// Reads the `GOT.func` entry for `name` and calls through it.
    static func sideImportingFunction(_ name: String) -> String {
        #"""
        (module
          (@custom "dylink.0" "")
          (import "env" "__indirect_function_table" (table 2 funcref))
          (import "GOT.func" "\#(name)" (global $entry (mut i32)))
          (type $ret (func (result i32)))
          (func (export "slot") (result i32) (global.get $entry))
          (func (export "call") (result i32) (call_indirect (type $ret) (global.get $entry))))
        """#
    }

    static func makeLoader(main: String = mainModule) throws -> DynamicLoader {
        try DynamicLoader(store: Store(engine: Engine()), mainModule: parseWasm(bytes: wat2wasm(main)), imports: Imports())
    }

    static func load(_ side: String, into loader: DynamicLoader) throws -> Instance {
        try loader.load(parseWasm(bytes: wat2wasm(side)))
    }

    static func call(_ instance: Instance, _ name: String, _ arguments: [Value] = []) throws -> [Value]? {
        try instance.exports[function: name]?.invoke(arguments)
    }

    static func heapNext(_ loader: DynamicLoader) -> Value? {
        loader.mainInstance.exports[global: "heap_next"]?.value
    }

    static func freed(_ loader: DynamicLoader) -> Value? {
        loader.mainInstance.exports[global: "freed"]?.value
    }

    @Test
    func callMainFunctionThroughEnvImport() throws {
        let loader = try Self.makeLoader()
        let side = try Self.load(
            #"""
            (module
              (@custom "dylink.0" "")
              (import "env" "memory" (memory 1))
              (import "env" "seven" (func $seven (result i32)))
              (func (export "call_seven") (result i32) (call $seven)))
            """#, into: loader)
        #expect(try Self.call(side, "call_seven") == [.i32(7)])
    }

    @Test
    func alignMemoryBaseFromMalloc() throws {
        let loader = try Self.makeLoader()
        let side = try Self.load(Self.sideWithData, into: loader)
        // malloc(16 + 15) returns 1028, which rounds up to 1040.
        #expect(try Self.call(side, "memory_base") == [.i32(1040)])
        #expect(Self.heapNext(loader) == .i32(1059))
    }

    @Test
    func skipMallocWithoutData() throws {
        let loader = try Self.makeLoader()
        let side = try Self.load(
            #"""
            (module
              (@custom "dylink.0" "")
              (import "env" "__memory_base" (global $memory_base i32))
              (func (export "memory_base") (result i32) (global.get $memory_base)))
            """#, into: loader)
        #expect(try Self.call(side, "memory_base") == [.i32(0)])
        #expect(Self.heapNext(loader) == .i32(1028))
    }

    @Test
    func placeElementSegmentAtTableBase() throws {
        let loader = try Self.makeLoader()
        let side = try Self.load(Self.sideWithElements, into: loader)
        #expect(try Self.call(side, "table_base") == [.i32(2)])
        #expect(loader.table.count == 4)
        #expect(try Self.call(side, "call_slot", [.i32(1)]) == [.i32(7)])
        #expect(try Self.call(side, "call_slot", [.i32(2)]) == [.i32(11)])
        #expect(try Self.call(side, "call_slot", [.i32(3)]) == [.i32(12)])
    }

    @Test
    func alignTableBase() throws {
        let loader = try Self.makeLoader()
        let side = try Self.load(
            #"""
            (module
              (@custom "dylink.0" "\01\04\00\00\01\02")
              (import "env" "__table_base" (global $table_base i32))
              (func (export "table_base") (result i32) (global.get $table_base)))
            """#, into: loader)
        #expect(try Self.call(side, "table_base") == [.i32(4)])
        #expect(loader.table.count == 5)
    }

    @Test
    func skipTableAlignmentWithoutSlots() throws {
        let loader = try Self.makeLoader()
        let side = try Self.load(
            #"""
            (module
              (@custom "dylink.0" "\01\04\00\00\00\1f")
              (import "env" "__table_base" (global $table_base i32))
              (func (export "table_base") (result i32) (global.get $table_base)))
            """#, into: loader)
        #expect(try Self.call(side, "table_base") == [.i32(2)])
        #expect(loader.table.count == 2)
    }

    @Test
    func resolveMainDataThroughGOTMem() throws {
        let loader = try Self.makeLoader()
        let side = try Self.load(
            #"""
            (module
              (@custom "dylink.0" "")
              (import "env" "memory" (memory 1))
              (import "GOT.mem" "main_value" (global $main_value (mut i32)))
              (func (export "address") (result i32) (global.get $main_value))
              (func (export "value") (result i32) (i32.load (global.get $main_value))))
            """#, into: loader)
        #expect(try Self.call(side, "address") == [.i32(64)])
        #expect(try Self.call(side, "value") == [.i32(99)])
    }

    @Test
    func reuseMainFunctionSlotThroughGOTFunc() throws {
        let loader = try Self.makeLoader()
        let side = try Self.load(Self.sideImportingFunction("seven"), into: loader)
        #expect(try Self.call(side, "slot") == [.i32(1)])
        #expect(try Self.call(side, "call") == [.i32(7)])
        #expect(loader.table.count == 2)
    }

    @Test
    func appendSlotForMainFunctionOutsideTable() throws {
        let loader = try Self.makeLoader()
        let first = try Self.load(Self.sideImportingFunction("eight"), into: loader)
        #expect(try Self.call(first, "slot") == [.i32(2)])
        #expect(try Self.call(first, "call") == [.i32(8)])
        let second = try Self.load(Self.sideImportingFunction("eight"), into: loader)
        #expect(try Self.call(second, "slot") == [.i32(2)])
        #expect(loader.table.count == 3)
    }

    @Test
    func findSlotAgainAfterTableChange() throws {
        let loader = try Self.makeLoader()
        let first = try Self.load(Self.sideImportingFunction("eight"), into: loader)
        #expect(try Self.call(first, "slot") == [.i32(2)])
        loader.table[2] = .function(nil)
        let second = try Self.load(Self.sideImportingFunction("eight"), into: loader)
        #expect(try Self.call(second, "slot") == [.i32(3)])
        #expect(try Self.call(second, "call") == [.i32(8)])
    }

    @Test
    func findMainFunctionPlacedBetweenLoads() throws {
        let loader = try Self.makeLoader()
        _ = try Self.load(Self.sideImportingFunction("seven"), into: loader)
        let eight = try #require(loader.mainInstance.exports[function: "eight"])
        loader.table[0] = eight.reference
        let side = try Self.load(Self.sideImportingFunction("eight"), into: loader)
        #expect(try Self.call(side, "slot") == [.i32(0)])
        #expect(loader.table.count == 2)
    }

    @Test
    func loadTwoModulesIntoDisjointRanges() throws {
        let loader = try Self.makeLoader()
        let first = try Self.load(Self.sideWithDataAndSlots, into: loader)
        let second = try Self.load(Self.sideWithDataAndSlots, into: loader)
        #expect(try Self.call(first, "memory_base") == [.i32(1040)])
        #expect(try Self.call(first, "table_base") == [.i32(2)])
        // The second malloc(31) returns 1059, which rounds up to 1072.
        #expect(try Self.call(second, "memory_base") == [.i32(1072)])
        #expect(try Self.call(second, "table_base") == [.i32(4)])
        #expect(loader.table.count == 6)
    }

    @Test
    func useTableMainModuleExports() throws {
        let loader = try Self.makeLoader(
            main: #"""
                (module
                  (table (export "__indirect_function_table") 2 funcref)
                  (memory (export "memory") 1))
                """#)
        #expect(loader.table == loader.mainInstance.exports[table: "__indirect_function_table"])
        let side = try Self.load(Self.sideWithElements, into: loader)
        #expect(try Self.call(side, "table_base") == [.i32(2)])
        #expect(loader.table.count == 4)
    }

    @Test
    func replaceTableFromImports() throws {
        let store = Store(engine: Engine())
        let holder = try parseWasm(bytes: wat2wasm(#"(module (table (export "table") 5 funcref))"#)).instantiate(store: store)
        let callerTable = try #require(holder.exports[table: "table"])
        var imports = Imports()
        imports.define(module: "env", name: "__indirect_function_table", callerTable)
        let loader = try DynamicLoader(store: store, mainModule: parseWasm(bytes: wat2wasm(Self.mainModule)), imports: imports)
        #expect(loader.table != callerTable)
        #expect(loader.table.count == 2)
    }

    @Test
    func rejectModuleWithoutDylinkSection() throws {
        let loader = try Self.makeLoader()
        let error = #expect(throws: WasmKitError.self) { try Self.load("(module)", into: loader) }
        #expect(error?.description == "module has no dylink.0 section")
    }

    @Test
    func rejectMalformedDylinkSection() throws {
        let loader = try Self.makeLoader()
        let error = #expect(throws: WasmKitError.self) {
            try Self.load(#"(module (@custom "dylink.0" "\01\05\94"))"#, into: loader)
        }
        #expect(error?.description == "Unexpected end of byte sequence. at offset 0x3")
    }

    @Test
    func listEveryUnresolvedImportBeforeAllocating() throws {
        let loader = try Self.makeLoader()
        let error = #expect(throws: WasmKitError.self) {
            try Self.load(
                #"""
                (module
                  (@custom "dylink.0" "\01\04\10\04\02\00")
                  (import "env" "missing" (func))
                  (import "GOT.mem" "nope" (global (mut i32)))
                  (import "GOT.func" "nada" (global (mut i32)))
                  (import "other" "thing" (func)))
                """#, into: loader)
        }
        #expect(error?.description == "unresolved imports: env.missing, GOT.mem.nope, GOT.func.nada, other.thing")
        #expect(Self.heapNext(loader) == .i32(1028))
        #expect(loader.table.count == 2)
    }

    @Test
    func rejectMainModuleWithoutFunctionTable() throws {
        let error = #expect(throws: WasmKitError.self) {
            try Self.makeLoader(main: #"(module (memory (export "memory") 1))"#)
        }
        #expect(error?.description == "main module neither imports nor exports __indirect_function_table")
    }

    @Test
    func rejectTable64FunctionTable() throws {
        let main = try parseWasm(
            bytes: wat2wasm(#"(module (table (export "__indirect_function_table") i64 2 funcref))"#, features: .all), features: .all)
        let error = #expect(throws: WasmKitError.self) {
            try DynamicLoader(store: Store(engine: Engine()), mainModule: main, imports: Imports())
        }
        #expect(error?.description == "main module's __indirect_function_table is a table64, which wasm32 side modules cannot import")
    }

    @Test
    func rejectMissingMalloc() throws {
        let loader = try Self.makeLoader(
            main: #"""
                (module
                  (import "env" "__indirect_function_table" (table 2 funcref))
                  (memory (export "memory") 1))
                """#)
        let error = #expect(throws: WasmKitError.self) { try Self.load(Self.sideWithData, into: loader) }
        #expect(error?.description == "main module does not export malloc")
    }

    @Test
    func rejectMallocWithWrongType() throws {
        let loader = try Self.makeLoader(
            main: #"""
                (module
                  (import "env" "__indirect_function_table" (table 2 funcref))
                  (func (export "malloc") (param i64) (result i64) (i64.const 0)))
                """#)
        let error = #expect(throws: WasmKitError.self) { try Self.load(Self.sideWithData, into: loader) }
        #expect(error?.description == "main module's malloc is not (i32) -> i32")
    }

    @Test
    func rejectFreeWithWrongType() throws {
        let loader = try Self.makeLoader(
            main: #"""
                (module
                  (import "env" "__indirect_function_table" (table 2 funcref))
                  (global $heap (export "heap_next") (mut i32) (i32.const 1028))
                  (func (export "malloc") (param $size i32) (result i32)
                    (global.get $heap)
                    (global.set $heap (i32.add (global.get $heap) (local.get $size))))
                  (func (export "free") (param i64)))
                """#)
        let error = #expect(throws: WasmKitError.self) { try Self.load(Self.sideWithData, into: loader) }
        #expect(error?.description == "main module's free is not (i32) -> ()")
        #expect(Self.heapNext(loader) == .i32(1028))
    }

    @Test
    func rejectFailedAllocation() throws {
        let loader = try Self.makeLoader(
            main: #"""
                (module
                  (import "env" "__indirect_function_table" (table 2 funcref))
                  (func (export "malloc") (param i32) (result i32) (i32.const 0)))
                """#)
        let error = #expect(throws: WasmKitError.self) { try Self.load(Self.sideWithData, into: loader) }
        #expect(error?.description == "main module's malloc returned 0 for 31 bytes")
    }

    @Test
    func rejectAllocationPastAddressSpace() throws {
        let loader = try Self.makeLoader()
        let error = #expect(throws: WasmKitError.self) {
            try Self.load(#"(module (@custom "dylink.0" "\01\08\f8\ff\ff\ff\0f\04\00\00"))"#, into: loader)
        }
        // 0xfffffff8 + 15 overflows UInt32.
        #expect(error?.description == "cannot allocate 4294967288 bytes aligned to 2^4 in a 32-bit memory")
    }

    @Test
    func rejectAlignmentOf2To32() throws {
        let loader = try Self.makeLoader()
        let memoryError = #expect(throws: WasmKitError.self) {
            try Self.load(#"(module (@custom "dylink.0" "\01\04\10\20\00\00"))"#, into: loader)
        }
        #expect(memoryError?.description == "dylink.0 alignment 2^32 is too large")
        let tableError = #expect(throws: WasmKitError.self) {
            try Self.load(#"(module (@custom "dylink.0" "\01\04\00\00\01\20"))"#, into: loader)
        }
        #expect(tableError?.description == "dylink.0 alignment 2^32 is too large")
    }

    @Test
    func rejectTableGrowthPastMaximum() throws {
        let loader = try Self.makeLoader(
            main: #"""
                (module
                  (import "env" "__indirect_function_table" (table 2 2 funcref))
                  (memory (export "memory") 1))
                """#)
        let error = #expect(throws: WasmKitError.self) { try Self.load(Self.sideWithElements, into: loader) }
        #expect(error?.description == "function table cannot grow by 2 elements")
    }

    @Test
    func freeMemoryAfterStartFunctionTrap() throws {
        let loader = try Self.makeLoader()
        #expect(throws: Trap.self) { try Self.load(Self.sideTrappingAtStart, into: loader) }
        // malloc(16 + 15) returned 1028, which rounded up to 1040.
        #expect(Self.freed(loader) == .i32(1028))
    }

    @Test
    func freeMemoryAfterTableGrowthRefused() throws {
        let loader = try Self.makeLoader(main: Self.mainModule.replacing("(table 2 funcref)", with: "(table 2 2 funcref)"))
        let error = #expect(throws: WasmKitError.self) { try Self.load(Self.sideWithDataAndSlots, into: loader) }
        #expect(error?.description == "function table cannot grow by 2 elements")
        #expect(Self.freed(loader) == .i32(1028))
    }

    @Test
    func freeMemoryAfterOwnDataRejected() throws {
        let loader = try Self.makeLoader()
        let error = #expect(throws: WasmKitError.self) {
            try Self.load(
                #"""
                (module
                  (@custom "dylink.0" "\01\04\10\04\00\00")
                  (import "GOT.mem" "wide" (global (mut i32)))
                  (global (export "wide") i64 (i64.const 8)))
                """#, into: loader)
        }
        #expect(error?.description == "GOT.mem.wide needs an i32 global, but the side module exports a global of another type under that name")
        #expect(Self.freed(loader) == .i32(1028))
    }

    @Test
    func freeMemoryAfterRelocationTrap() throws {
        let loader = try Self.makeLoader()
        #expect(throws: Trap.self) {
            try Self.load(
                #"""
                (module
                  (@custom "dylink.0" "\01\04\10\04\00\00")
                  (func (export "__wasm_apply_data_relocs") unreachable))
                """#, into: loader)
        }
        #expect(Self.freed(loader) == .i32(1028))
    }

    @Test
    func keepMemoryWhenConstructorsTrap() throws {
        let loader = try Self.makeLoader()
        #expect(throws: Trap.self) {
            try Self.load(
                #"""
                (module
                  (@custom "dylink.0" "\01\04\10\04\00\00")
                  (func (export "__wasm_call_ctors") unreachable))
                """#, into: loader)
        }
        #expect(Self.freed(loader) == .i32(0))
    }

    @Test
    func throwLoadErrorWithoutFreeExport() throws {
        let loader = try Self.makeLoader(
            main: #"""
                (module
                  (import "env" "__indirect_function_table" (table 2 funcref))
                  (func (export "malloc") (param i32) (result i32) (i32.const 1028)))
                """#)
        #expect(throws: Trap.self) { try Self.load(Self.sideTrappingAtStart, into: loader) }
    }

    @Test
    func reportFailedFreeAfterFailedLoad() throws {
        let loader = try Self.makeLoader(
            main: #"""
                (module
                  (import "env" "__indirect_function_table" (table 2 funcref))
                  (func (export "malloc") (param i32) (result i32) (i32.const 1028))
                  (func (export "free") (param i32) unreachable))
                """#)
        let error = #expect(throws: WasmKitError.self) { try Self.load(Self.sideTrappingAtStart, into: loader) }
        let description = try #require(error?.description)
        #expect(description.hasPrefix("loading the side module failed with Trap: unreachable"))
        #expect(description.contains(", and the main module's free then failed with Trap: unreachable"))
    }

    @Test
    func resolveOwnFunctionThroughGOTFunc() throws {
        let loader = try Self.makeLoader()
        let side = try Self.load(
            #"""
            (module
              (@custom "dylink.0" "")
              (import "env" "__indirect_function_table" (table 2 funcref))
              (import "GOT.func" "own" (global $own (mut i32)))
              (type $ret (func (result i32)))
              (func (export "own") (result i32) (i32.const 42))
              (func (export "slot") (result i32) (global.get $own))
              (func (export "call") (result i32) (call_indirect (type $ret) (global.get $own))))
            """#, into: loader)
        #expect(try Self.call(side, "slot") == [.i32(2)])
        #expect(try Self.call(side, "call") == [.i32(42)])
        #expect(loader.table.count == 3)
    }

    @Test
    func reuseOwnElementSlotThroughGOTFunc() throws {
        let loader = try Self.makeLoader()
        let side = try Self.load(
            #"""
            (module
              (@custom "dylink.0" "\01\04\00\00\01\00")
              (import "env" "__indirect_function_table" (table 2 funcref))
              (import "env" "__table_base" (global $table_base i32))
              (import "GOT.func" "own" (global $own (mut i32)))
              (func $own (export "own") (result i32) (i32.const 42))
              (elem (global.get $table_base) $own)
              (func (export "slot") (result i32) (global.get $own)))
            """#, into: loader)
        #expect(try Self.call(side, "slot") == [.i32(2)])
        #expect(loader.table.count == 3)
    }

    @Test
    func shareSlotBetweenAliasesOfOwnFunction() throws {
        let loader = try Self.makeLoader()
        let side = try Self.load(
            #"""
            (module
              (@custom "dylink.0" "")
              (import "env" "__indirect_function_table" (table 2 funcref))
              (import "GOT.func" "first" (global $first (mut i32)))
              (import "GOT.func" "second" (global $second (mut i32)))
              (func $own (export "first") (export "second") (result i32) (i32.const 42))
              (func (export "first_slot") (result i32) (global.get $first))
              (func (export "second_slot") (result i32) (global.get $second)))
            """#, into: loader)
        #expect(try Self.call(side, "first_slot") == [.i32(2)])
        #expect(try Self.call(side, "second_slot") == [.i32(2)])
        #expect(loader.table.count == 3)
    }

    @Test
    func resolveManyOwnFunctionsThroughGOTFunc() throws {
        let count = 8000
        let names = (0..<count).map { "f\($0)" }
        let side = try parseWasm(
            bytes: wat2wasm(
                """
                (module
                  (@custom "dylink.0" "\\01\\05\\00\\00\\c0\\3e\\00")
                  (import "env" "__indirect_function_table" (table 2 funcref))
                  (import "env" "__table_base" (global $table_base i32))
                  \(names.map { #"(import "GOT.func" "\#($0)" (global $got_\#($0) (mut i32)))"# }.joined(separator: "\n  "))
                  \(names.map { #"(func $\#($0) (export "\#($0)"))"# }.joined(separator: "\n  "))
                  (elem (global.get $table_base) \(names.map { "$\($0)" }.joined(separator: " ")))
                  (func (export "last_slot") (result i32) (global.get $got_f\(count - 1))))
                """))
        let loader = try Self.makeLoader()
        let start = ContinuousClock.now
        let instance = try loader.load(side)
        let elapsed = ContinuousClock.now - start
        #expect(try Self.call(instance, "last_slot") == [.i32(UInt32(2 + count - 1))])
        #expect(elapsed < .seconds(1))
    }

    @Test
    func resolveOwnDataThroughGOTMem() throws {
        let loader = try Self.makeLoader()
        let side = try Self.load(
            #"""
            (module
              (@custom "dylink.0" "\01\04\20\02\00\00")
              (import "env" "__memory_base" (global $memory_base i32))
              (import "GOT.mem" "own_data" (global $own_data (mut i32)))
              (global (export "own_data") i32 (i32.const 8))
              (func (export "memory_base") (result i32) (global.get $memory_base))
              (func (export "own_data_address") (result i32) (global.get $own_data)))
            """#, into: loader)
        // malloc(32 + 3) returns 1028, already aligned to 4.
        #expect(try Self.call(side, "memory_base") == [.i32(1028)])
        #expect(try Self.call(side, "own_data_address") == [.i32(1036)])
    }

    @Test
    func preferMainDefinitionOverOwn() throws {
        let loader = try Self.makeLoader()
        let side = try Self.load(
            #"""
            (module
              (@custom "dylink.0" "")
              (import "GOT.func" "seven" (global $seven (mut i32)))
              (func (export "seven") (result i32) (i32.const 70))
              (func (export "slot") (result i32) (global.get $seven)))
            """#, into: loader)
        #expect(try Self.call(side, "slot") == [.i32(1)])
    }

    @Test
    func rejectOwnDataThatIsNotI32() throws {
        let loader = try Self.makeLoader()
        let error = #expect(throws: WasmKitError.self) {
            try Self.load(
                #"""
                (module
                  (@custom "dylink.0" "")
                  (import "GOT.mem" "wide" (global (mut i32)))
                  (global (export "wide") i64 (i64.const 8)))
                """#, into: loader)
        }
        #expect(error?.description == "GOT.mem.wide needs an i32 global, but the side module exports a global of another type under that name")
    }

    @Test
    func applyDataRelocationsBeforeConstructors() throws {
        let loader = try Self.makeLoader()
        let side = try Self.load(
            #"""
            (module
              (@custom "dylink.0" "\01\04\04\02\00\00")
              (import "env" "memory" (memory 1))
              (import "env" "__memory_base" (global $memory_base i32))
              (func (export "__wasm_apply_data_relocs") (i32.store (global.get $memory_base) (i32.const 5)))
              (func (export "__wasm_call_ctors")
                (i32.store (global.get $memory_base) (i32.mul (i32.load (global.get $memory_base)) (i32.const 2))))
              (func (export "word") (result i32) (i32.load (global.get $memory_base))))
            """#, into: loader)
        // Relocations then constructors give 5 * 2. The reverse order gives 5.
        #expect(try Self.call(side, "word") == [.i32(10)])
    }

    @Test
    func fillOwnEntriesBeforeDataRelocations() throws {
        let loader = try Self.makeLoader()
        let side = try Self.load(
            #"""
            (module
              (@custom "dylink.0" "\01\04\04\02\00\00")
              (import "env" "memory" (memory 1))
              (import "env" "__indirect_function_table" (table 2 funcref))
              (import "env" "__memory_base" (global $memory_base i32))
              (import "GOT.func" "own" (global $own (mut i32)))
              (func (export "own"))
              (func (export "__wasm_apply_data_relocs") (i32.store (global.get $memory_base) (global.get $own)))
              (func (export "word") (result i32) (i32.load (global.get $memory_base))))
            """#, into: loader)
        #expect(try Self.call(side, "word") == [.i32(2)])
    }

    @Test
    func rejectNeededLibraries() throws {
        let loader = try Self.makeLoader()
        let error = #expect(throws: WasmKitError.self) {
            try Self.load(#"(module (@custom "dylink.0" "\02\05\01\03lib"))"#, into: loader)
        }
        #expect(error?.description == "side module needs shared libraries lib, which DynamicLoader does not load")
    }

    @Test
    func rejectThreadLocalExport() throws {
        let loader = try Self.makeLoader()
        let error = #expect(throws: WasmKitError.self) {
            try Self.load(#"(module (@custom "dylink.0" "\03\07\01\03tls\80\02"))"#, into: loader)
        }
        #expect(error?.description == "side module exports thread-local symbol tls, which DynamicLoader does not support")
    }
}
