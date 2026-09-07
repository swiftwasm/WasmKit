import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// Tests for issue 017: `VReg` stores a pre-shifted byte offset, so it addresses
/// only `VReg.minSlotIndex...VReg.maxSlotIndex` slots. A function whose frame
/// does not fit must be rejected with a clear error rather than silently
/// miscompiled by a wrapped register index.
@Suite
struct HugeFrameRejectionTests {

    /// The range is what the pre-shifted `Int16` encoding allows: `Int16.min/8`
    /// to `Int16.max/8`.
    @Test
    func addressableSlotRange() {
        #expect(VReg.minSlotIndex == -4096)
        #expect(VReg.maxSlotIndex == 4095)
        #expect(VReg(slotIndex: 1).byteOffset == 8)
        #expect(VReg(slotIndex: -1).byteOffset == -8)
        #expect(VReg(slotIndex: VReg.maxSlotIndex).slotIndex == Int16(VReg.maxSlotIndex))
        #expect(VReg(slotIndex: VReg.minSlotIndex).slotIndex == Int16(VReg.minSlotIndex))
        #expect(VReg.canRepresent(slotIndex: VReg.maxSlotIndex))
        #expect(!VReg.canRepresent(slotIndex: VReg.maxSlotIndex + 1))
        #expect(VReg.canRepresent(slotIndex: VReg.minSlotIndex))
        #expect(!VReg.canRepresent(slotIndex: VReg.minSlotIndex - 1))
    }

    /// The text of the error a compilation threw, or `nil` if it succeeded.
    private static func compilationErrorText(_ wat: String) -> String? {
        do {
            try compileEagerly(wat)
            return nil
        } catch let error as WasmKitError {
            guard case .message(let message) = error.kind else { return "\(error)" }
            return message.text
        } catch {
            return "\(error)"
        }
    }

    /// Compiles every function of `wat` eagerly, so a translation error surfaces
    /// at instantiation instead of on the first call.
    private static func compileEagerly(_ wat: String) throws {
        let module = try parseWasm(bytes: wat2wasm(wat))
        let store = Store(
            engine: Engine(configuration: EngineConfiguration(compilationMode: .eager))
        )
        _ = try module.instantiate(store: store)
    }

    /// A frame whose locals alone overflow the range is rejected while the stack
    /// layout is being computed.
    @Test
    func tooManyLocalsIsRejected() throws {
        let locals = String(repeating: "(local i64)\n", count: VReg.maxSlotIndex + 100)
        let wat = """
            (module
              (func (export "f") (result i64)
                \(locals)
                local.get 0
              )
            )
            """
        let message = Self.compilationErrorText(wat)
        #expect(message?.contains("too large for the interpreter") == true, "got: \(message ?? "no error")")
    }

    /// A frame whose *value stack* overflows the range is rejected when the
    /// function is finalized, before its instruction sequence is handed out.
    @Test
    func tooDeepValueStackIsRejected() throws {
        let depth = VReg.maxSlotIndex + 100
        var body = ""
        for i in 0..<depth {
            body += "i32.const \(i)\n"
        }
        body += String(repeating: "i32.add\n", count: depth - 1)
        let wat = """
            (module
              (func (export "f") (result i32)
                \(body)
              )
            )
            """
        let message = Self.compilationErrorText(wat)
        #expect(message?.contains("it needs slots") == true, "got: \(message ?? "no error")")
    }

    /// A frame that stays just inside the range still compiles and runs.
    @Test
    func frameJustInsideTheRangeStillWorks() throws {
        // Leave room for the frame header and the constant pool, both of which
        // count against the same range.
        let depth = VReg.maxSlotIndex - 200
        var body = ""
        for i in 0..<depth {
            body += "i32.const \(i % 7)\n"
        }
        body += String(repeating: "i32.add\n", count: depth - 1)
        let wat = """
            (module
              (func (export "f") (result i32)
                \(body)
              )
            )
            """
        let module = try parseWasm(bytes: wat2wasm(wat))
        let store = Store(
            engine: Engine(configuration: EngineConfiguration(compilationMode: .eager))
        )
        let instance = try module.instantiate(store: store)
        let f = try #require(instance.exports[function: "f"])
        let expected = (0..<depth).reduce(Int32(0)) { $0 &+ Int32($1 % 7) }
        #expect(try f() == [.i32(UInt32(bitPattern: expected))])
    }
}
