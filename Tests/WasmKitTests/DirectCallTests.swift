import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// A call to a function of the same instance is linked to the address of the
/// callee's code, and enters it with what the three slots before the code say.
@Suite struct DirectCallTests {
    private static func instantiate(_ wat: String, threadingModel: EngineConfiguration.ThreadingModel) throws -> Instance {
        let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
        return try instantiateWat(wat, in: store)
    }

    private static func isLinkedDirectly(_ function: InternalFunction, threadingModel: EngineConfiguration.ThreadingModel) -> Bool {
        guard let sequence = function.wasm.code.instructionSequence else { return false }
        let heads = [
            Instruction.directCall(.init(rawCallee: 0, arguments: .zero, spAddend: .zero)),
            Instruction.directCopyCall(.init(source: .zero, dest: .zero, rawCallee: 0, arguments: .zero, spAddend: .zero)),
            Instruction.directCopy2Call(
                .init(source0: .zero, dest0: .zero, source1: .zero, dest1: .zero, rawCallee: 0, arguments: .zero, spAddend: .zero)),
        ].map { $0.headSlot(threadingModel: threadingModel) }
        var cursor = sequence.baseAddress
        let end = cursor + sequence.instructions.count
        while cursor < end {
            if heads.contains(cursor.pointee) { return true }
            _ = Instruction.load(from: &cursor, threadingModel: threadingModel)
        }
        return false
    }

    /// The frame image is copied in pieces whose sizes depend on its length.
    /// Every local of every length has to come out as its default value, and
    /// every constant as itself, on a stack that held something else.
    @Test(arguments: testedThreadingModels)
    func frameImagesOfEverySize(threadingModel: EngineConfiguration.ThreadingModel) throws {
        // In slots: around each power of two up to the largest image a direct
        // call copies, and beyond it.
        let counts = [0, 1, 2, 3, 4, 5, 7, 8, 9, 12, 15, 16, 17, 24, 31, 32, 33, 48, 61, 62, 63, 64, 65, 66, 100, 200]
        var functions = ""
        for count in counts {
            let locals = count == 0 ? "" : "(local " + Array(repeating: "i64", count: count).joined(separator: " ") + ")"
            // The sum of all locals, each shifted so that a wrong slot shows, plus the parameter.
            var body = "local.get 0\n"
            for local in 0..<count {
                body += "(i64.add (i64.mul (local.get \(local + 1)) (i64.const \(local + 3))))\n"
            }
            functions += """
                (func $callee\(count) (param i64) (result i64) \(locals)
                \(body))
                (func (export "call\(count)") (param i64) (result i64)
                  call $dirty
                  (call $callee\(count) (local.get 0)))

                """
        }
        let dirty = (0..<260).map { "(local.set \($0) (i64.const -1))" }.joined(separator: "\n")
        let wat = """
            (module
              (func $dirty (local \(Array(repeating: "i64", count: 260).joined(separator: " ")))
            \(dirty))
            \(functions))
            """
        let instance = try Self.instantiate(wat, threadingModel: threadingModel)
        for count in counts {
            let call = try #require(instance.exports[function: "call\(count)"])
            // Twice: the first call links the call instruction.
            for argument: UInt64 in [5, 0x1234_5678_9abc_def0] {
                #expect(try call([.i64(argument)]) == [.i64(argument)], "\(count) locals")
            }
        }
    }

    @Test(arguments: testedThreadingModels)
    func constantsInFrameImages(threadingModel: EngineConfiguration.ThreadingModel) throws {
        // Constants too large for an immediate operand get frame slots, which
        // the image fills.
        let wat = """
            (module
              (func $dirty (local i64 i64 i64 i64 i64 i64 i64 i64 i64 i64 i64 i64 i64 i64 i64 i64)
                \((0..<16).map { "(local.set \($0) (i64.const -1))" }.joined(separator: " ")))
              (func $mix (param i64 f64) (result i64) (local i64 f64)
                (local.set 2 (i64.xor (local.get 0) (i64.const 0x0123456789abcdef)))
                (local.set 3 (f64.add (local.get 1) (f64.const 1.5e300)))
                (i64.add
                  (i64.mul (local.get 2) (i64.const 0x7fffffff12345679))
                  (i64.reinterpret_f64 (f64.mul (local.get 3) (f64.const -2.25e-300)))))
              (func (export "run") (param i64 f64) (result i64)
                call $dirty
                (call $mix (local.get 0) (local.get 1))))
            """
        let instance = try Self.instantiate(wat, threadingModel: threadingModel)
        let run = try #require(instance.exports[function: "run"])
        func expected(_ a: UInt64, _ b: Double) -> UInt64 {
            ((a ^ 0x0123_4567_89ab_cdef) &* 0x7fff_ffff_1234_5679) &+ ((b + 1.5e300) * -2.25e-300).bitPattern
        }
        for (a, b) in [(0, 0), (1, -1), (UInt64.max, 3.5e299)] as [(UInt64, Double)] {
            #expect(try run([.i64(a), .f64(b.bitPattern)]) == [.i64(expected(a, b))])
            #expect(try run([.i64(a), .f64(b.bitPattern)]) == [.i64(expected(a, b))])
        }
    }

    /// A linked call holds the address of the callee's code. When the function
    /// gets other code, the call has to run that.
    @Test(arguments: testedThreadingModels)
    func replacedCodeIsCalled(threadingModel: EngineConfiguration.ThreadingModel) throws {
        let wat = """
            (module
              (func $target (param i32) (result i32) (i32.add (local.get 0) (i32.const 1)))
              (func $other (param i32) (result i32) (i32.mul (local.get 0) (i32.const 10)))
              (func (export "viaCall") (param i32) (result i32) (call $target (local.get 0)))
              (func (export "viaCopyCall") (param i32 i32) (result i32) (call $target (local.get 1)))
              (func (export "other") (param i32) (result i32) (call $other (local.get 0))))
            """
        let instance = try Self.instantiate(wat, threadingModel: threadingModel)
        let viaCall = try #require(instance.exports[function: "viaCall"])
        let viaCopyCall = try #require(instance.exports[function: "viaCopyCall"])
        let other = try #require(instance.exports[function: "other"])
        #expect(try viaCall([.i32(4)]) == [.i32(5)])
        #expect(try viaCopyCall([.i32(0), .i32(6)]) == [.i32(7)])
        #expect(try other([.i32(4)]) == [.i32(40)])
        let functions = instance.handle.functions
        #expect(Self.isLinkedDirectly(functions[2], threadingModel: threadingModel))
        #expect(Self.isLinkedDirectly(functions[3], threadingModel: threadingModel))

        // Both have the type (i32) -> i32 and frames of the same layout.
        let replacement = try #require(functions[1].wasm.code.instructionSequence)
        let original = try #require(functions[0].wasm.code.instructionSequence)
        functions[0].wasm.withValue { $0.code = .compiled(replacement) }
        #expect(try viaCall([.i32(4)]) == [.i32(40)])
        #expect(try viaCopyCall([.i32(0), .i32(6)]) == [.i32(60)])
        #expect(try viaCall([.i32(5)]) == [.i32(50)])
        // The other function still has its code.
        #expect(try other([.i32(7)]) == [.i32(70)])

        // Code that was replaced is not called again through its address, even
        // when the function gets it back.
        functions[0].wasm.withValue { $0.code = .compiled(original) }
        #expect(try viaCall([.i32(4)]) == [.i32(5)])
        #expect(try viaCopyCall([.i32(0), .i32(6)]) == [.i32(7)])
    }

    /// Running out of stack in a linked call traps as in the first one, and
    /// the instance can be called again.
    @Test(arguments: testedThreadingModels)
    func stackExhaustion(threadingModel: EngineConfiguration.ThreadingModel) throws {
        let wat = """
            (module
              (func $down (param i32) (result i32)
                (if (result i32) (i32.eqz (local.get 0))
                  (then (i32.const 0))
                  (else (i32.add (call $down (i32.sub (local.get 0) (i32.const 1))) (i32.const 1)))))
              (func (export "down") (param i32) (result i32) (call $down (local.get 0))))
            """
        let instance = try Self.instantiate(wat, threadingModel: threadingModel)
        let down = try #require(instance.exports[function: "down"])
        #expect(try down([.i32(100)]) == [.i32(100)])
        for _ in 0..<2 {
            #expect(throws: Trap.self) { try down([.i32(100_000_000)]) }
            #expect(try down([.i32(1000)]) == [.i32(1000)])
        }
    }
}
