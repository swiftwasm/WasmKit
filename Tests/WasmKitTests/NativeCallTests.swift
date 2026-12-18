import Testing
import WAT
@_spi(OnlyForCLI) @testable import WasmKit

@Suite struct NativeCallTests {
    @Test(arguments: [false, true])
    func linkedSubtractReadsCallerSlots(nativeRegions: Bool) throws {
        var configuration = EngineConfiguration(threadingModel: .direct)
        configuration.nativeRegions = nativeRegions
        let store = Store(engine: Engine(configuration: configuration))
        let instance = try instantiateWat(
            """
            (module
              (func $subtract (param i64 i64) (result i64)
                local.get 0 local.get 1 i64.sub)
              (func (export "run") (param i64 i64) (result i64)
                local.get 1 local.get 0 call $subtract
                local.get 0 i64.xor))
            """, in: store)
        let run = try #require(instance.exports[function: "run"])
        // Keep the original first caller local live across the call.
        #expect(try run([.i64(7), .i64(3)]) == [.i64((3 &- 7) ^ 7)])
        let (sequence, _) = instance.handle.functions[1].assumeCompiled()
        let head = Instruction.nativeI64SubCall(
            .init(
                source0: .zero, dest0: .zero, source1: .zero, dest1: .zero,
                rawCallee: 0, arguments: .zero, spAddend: .zero)
        ).headSlotInline(threadingModel: .direct)
        #expect(sequence.instructions.contains(head) == nativeRegions)
        #expect(try run([.i64(.max), .i64(0)]) == [.i64(1 ^ UInt64.max)])
        #expect(try run([.i64(42), .i64(.max)]) == [.i64((UInt64.max &- 42) ^ 42)])
    }
}
