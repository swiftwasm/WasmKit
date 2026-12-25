import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// A write to a local right after an instruction redirects the instruction's result
/// to the local's slot, by patching the register in the code already emitted.
@Suite struct ResultRelinkTests {
    private static let producers: [(type: String, body: String, expected: Value)] = [
        ("i32", "global.get $a", .i32(11)),
        ("i64", "global.get $b", .i64(22)),
        ("i32", "memory.size", .i32(1)),
        ("i32", "i32.const 0 memory.grow", .i32(1)),
        ("i32", "i32.const 8 i32.load", .i32(0x0403_0201)),
        ("i32", "i32.const 8 i32.load8_u offset=1", .i32(2)),
        ("i32", "local.get $p i32.load", .i32(0x0403_0201)),
        ("i32", "local.get $p i32.load i32.const 5 i32.add", .i32(0x0403_0206)),
        ("i32", "local.get $p i32.load i32.const 255 i32.and", .i32(1)),
        ("i32", "local.get $p i32.const 1 i32.add i32.load", .i32(0x0504_0302)),
        ("i32", "local.get $p i32.const 3 i32.mul", .i32(24)),
        ("i32", "local.get $p i32.eqz", .i32(0)),
        ("i64", "local.get $p i64.extend_i32_u", .i64(8)),
        ("i64", "local.get $q local.get $q i64.const 3 i64.shr_u i64.xor", .i64(100 ^ 12)),
        ("i32", "i32.const 1 i32.const 2 local.get $p select", .i32(1)),
        ("i32", "i32.const 1 i32.const 2 local.get $p i32.const 8 i32.eq select", .i32(1)),
        ("f64", "f64.const 4 f64.sqrt", .f64((2.0 as Double).bitPattern)),
        ("i32", "table.size", .i32(3)),
        ("i32", "ref.null func ref.is_null", .i32(1)),
        ("i32", "ref.func $f ref.is_null", .i32(0)),
    ]

    @Test(arguments: [EngineConfiguration.ThreadingModel.direct, .token])
    func writesToLocal(threadingModel: EngineConfiguration.ThreadingModel) throws {
        for producer in Self.producers {
            let module = try parseWasm(
                bytes: wat2wasm(
                    """
                    (module
                      (memory 1)
                      (table 3 funcref)
                      (global $a (mut i32) (i32.const 11))
                      (global $b (mut i64) (i64.const 22))
                      (data (i32.const 8) "\\01\\02\\03\\04\\05")
                      (elem declare func $f)
                      (func $f)
                      (func (export "set") (param $p i32) (param $q i64) (result \(producer.type)) (local $r \(producer.type))
                        \(producer.body) local.set $r local.get $r)
                      (func (export "tee") (param $p i32) (param $q i64) (result \(producer.type)) (local $r \(producer.type))
                        \(producer.body) local.tee $r drop local.get $r))
                    """))
            let store = Store(engine: Engine(configuration: .init(threadingModel: threadingModel)))
            let instance = try module.instantiate(store: store)
            for name in ["set", "tee"] {
                let function = try #require(instance.exports[function: name])
                #expect(try function([.i32(8), .i64(100)]) == [producer.expected], "\(producer.body)")
            }
        }
    }

    @Test(arguments: ["i32.const 255 i32.and", "i32.const 5 i32.add"])
    func loadWithImmediateWritesTheLocalItself(operation: String) throws {
        #if Disassembler
            let module = try parseWasm(
                bytes: wat2wasm(
                    """
                    (module (memory 1)
                      (func (export "f") (param $p i32) (local $r i32)
                        local.get $p i32.load \(operation) local.set $r
                        i32.const 0 local.get $r i32.store))
                    """))
            let store = Store(engine: Engine(configuration: .init(threadingModel: .direct)))
            let instance = try module.instantiate(store: store)
            var listing = ""
            try instance.dumpFunctions(to: &listing, module: module)
            #expect(!listing.lowercased().contains("copy"), "\(listing)")
        #endif
    }
}
