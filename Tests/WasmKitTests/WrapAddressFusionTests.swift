import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// An access to a 32-bit memory whose address is an `i32.wrap_i64` reads the
/// wrap's `i64` operand in its place. These pass addresses with their upper
/// 32 bits set, which only the wrap may drop.
@Suite struct WrapAddressFusionTests {
    static let wat = """
        (module (memory 1)
          (data (i32.const 8) "\\01\\02\\03\\04\\05\\06\\07\\08\\f0\\00\\00\\00\\00\\00\\00\\00")
          (func (export "loadLocal") (param i64) (result i64)
            local.get 0 i32.wrap_i64 i64.load offset=8)
          (func (export "loadNarrow") (param i64) (result i32 i64 f64 i32)
            local.get 0 i32.wrap_i64 i32.load
            local.get 0 i32.wrap_i64 i64.load8_u offset=1
            local.get 0 i32.wrap_i64 f64.load
            local.get 0 i32.wrap_i64 i32.load16_s offset=7)
          (func (export "loadSum") (param i64 i64) (result i64)
            local.get 0 local.get 1 i64.add i32.wrap_i64 i64.load)
          (func (export "loadImm") (param i64) (result i32)
            local.get 0 i64.const 0x100000008 i64.add i32.wrap_i64 i32.load)
          (func (export "loadTee") (param i64) (result i32 i64) (local i64)
            local.get 0 i64.const 8 i64.add local.tee 1 i32.wrap_i64 i32.load local.get 1)
          (func (export "loadChain") (param i64) (result i64)
            local.get 0 i32.wrap_i64 i64.load offset=16 i32.wrap_i64 i64.load)
          (func (export "loadRelinked") (param i64) (result i32 i32) (local i32)
            local.get 0 i32.wrap_i64 local.set 1 local.get 1 i32.load offset=8 local.get 1)
          (func (export "storeLocal") (param i64 i64) (result i64)
            local.get 0 i32.wrap_i64 local.get 1 i64.store offset=32
            i32.const 32 i64.load)
          (func (export "storeSum") (param i64 i64 i32) (result i32)
            local.get 0 local.get 1 i64.add i32.wrap_i64 local.get 2 i32.store8
            local.get 0 local.get 1 i64.add i32.wrap_i64 i32.load)
          (func (export "storeSelf") (param i64) (result i64)
            local.get 0 i32.wrap_i64 local.get 0 i64.store
            local.get 0 i32.wrap_i64 i64.load)
          (func (export "storeComputed") (param i64 i32) (result i32)
            local.get 0 i32.wrap_i64 local.get 1 i32.const 1 i32.add i32.store offset=4
            i32.const 4 i32.load))
        """

    @Test(arguments: [EngineConfiguration.ThreadingModel.direct, .token])
    func wrappedAddresses(threadingModel: EngineConfiguration.ThreadingModel) throws {
        let module = try parseWasm(bytes: wat2wasm(Self.wat))
        let store = Store(engine: Engine(configuration: .init(threadingModel: threadingModel)))
        let instance = try module.instantiate(store: store)
        func call(_ name: String, _ args: [Value]) throws -> [Value] {
            guard let function = instance.exports[function: name] else { throw WasmKitError("missing \(name)") }
            return try function(args)
        }
        let high: UInt64 = 0xdead_beef_0000_0000

        #expect(try call("loadLocal", [.i64(high)]) == [.i64(0x0807_0605_0403_0201)])
        #expect(
            try call("loadNarrow", [.i64(high | 8)])
                == [.i32(0x0403_0201), .i64(2), .f64(0x0807_0605_0403_0201), .i32(0xffff_f008)])
        #expect(try call("loadSum", [.i64(high | 4), .i64(4)]) == [.i64(0x0807_0605_0403_0201)])
        #expect(try call("loadSum", [.i64(0xffff_ffff), .i64(9)]) == [.i64(0x0807_0605_0403_0201)])
        #expect(try call("loadImm", [.i64(high)]) == [.i32(0x0403_0201)])
        #expect(try call("loadTee", [.i64(high)]) == [.i32(0x0403_0201), .i64(high | 8)])
        #expect(try call("loadChain", [.i64(high | 0)]) == [.i64(0)])
        #expect(try call("loadRelinked", [.i64(high)]) == [.i32(0x0403_0201), .i32(0)])

        #expect(try call("storeLocal", [.i64(high), .i64(0x1122_3344_5566_7788)]) == [.i64(0x1122_3344_5566_7788)])
        #expect(try call("storeSum", [.i64(high | 0x40), .i64(4), .i32(0x1ab)]) == [.i32(0xab)])
        #expect(try call("storeSelf", [.i64(high | 0x48)]) == [.i64(high | 0x48)])
        #expect(try call("storeComputed", [.i64(high), .i32(41)]) == [.i32(42)])

        // The wrapped address, not the whole `i64`, is bounds checked.
        #expect(try call("loadLocal", [.i64(0xffff_ffff_0000_fff0)]) == [.i64(0)])
        for x: UInt64 in [0xfff1, high | 0xfff1, 0xffff_fff8] {
            #expect(throws: (any Error).self) { try call("loadLocal", [.i64(x)]) }
            #expect(throws: (any Error).self) { try call("storeLocal", [.i64(x), .i64(0)]) }
        }
        #expect(throws: (any Error).self) { try call("loadSum", [.i64(0xffff_fffc), .i64(0)]) }

        #if Disassembler
            let dumpStore = Store(engine: Engine(configuration: .init(threadingModel: threadingModel)))
            let dumpInstance = try module.instantiate(store: dumpStore)
            var listing = ""
            try dumpInstance.dumpFunctions(to: &listing, module: module)
            // Only the wraps whose result is stored to a local or is not
            // consumed right away (`loadRelinked`, `storeComputed`) remain.
            let wraps = listing.components(separatedBy: "i32WrapI64").count - 1
            let expected = threadingModel == .token ? 17 : 2
            #expect(wraps == expected)
        #endif
    }
}
