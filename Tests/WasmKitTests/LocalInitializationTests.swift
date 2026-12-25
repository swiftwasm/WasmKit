import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// A local reads as its default value until it is written, whatever the frame
/// was used for before. Every case here runs on a stack that another function
/// has just filled with non-zero values, so a local that a call did not
/// initialise shows up as garbage instead of its default value.
@Suite struct LocalInitializationTests {
    /// Declares `count` locals of `type`.
    private static func locals(_ count: Int, _ type: String = "i64") -> String {
        "(local " + Array(repeating: type, count: count).joined(separator: " ") + ")"
    }

    /// A function that leaves `count` non-zero slots behind in its frame.
    private static func dirty(_ count: Int) -> String {
        let sets = (0..<count).map { "(local.set \($0) (i64.const -1))" }.joined(separator: "\n")
        return "(func $dirty \(locals(count))\n\(sets))"
    }

    /// Runs `export` of `module` on a dirtied stack.
    private static func run(
        _ functions: String, _ export: String, _ arguments: [Value] = [], dirtySlots: Int = 64,
        threadingModel: EngineConfiguration.ThreadingModel, nativeRegions: Bool
    ) throws -> [Value] {
        var configuration = EngineConfiguration(threadingModel: threadingModel)
        configuration.nativeRegions = nativeRegions
        let store = Store(engine: Engine(configuration: configuration))
        let instance = try instantiateWat(
            """
            (module
              (tag $e (param i32))
              (func $throw (param i32) (throw $e (local.get 0)))
              (func $nop)
              \(dirty(dirtySlots))
              \(functions))
            """, in: store)
        let function = try #require(instance.exports[function: export])
        return try function(arguments)
    }

    static let configurations: [(EngineConfiguration.ThreadingModel, Bool)] =
        testedThreadingModels.flatMap { model in [(model, false), (model, true)] }

    @Test(arguments: configurations)
    func straightLine(threadingModel: EngineConfiguration.ThreadingModel, nativeRegions: Bool) throws {
        let functions = """
            (func $f (param i64) (result i64 i64 i32 f64) (local i64 i64 i32 f64)
              (local.set 2 (i64.const 5))
              local.get 1 local.get 2 local.get 3 local.get 4)
            (func (export "run") (param i64) (result i64 i64 i32 f64)
              call $dirty (call $f (local.get 0)))
            (func $tee (result i32 i32) (local i32 i32)
              (drop (local.tee 0 (i32.const 9)))
              local.get 0 local.get 1)
            (func (export "tee") (result i32 i32) call $dirty call $tee)
            """
        #expect(
            try Self.run(functions, "run", [.i64(3)], threadingModel: threadingModel, nativeRegions: nativeRegions)
                == [.i64(0), .i64(5), .i32(0), .f64(0)])
        #expect(try Self.run(functions, "tee", threadingModel: threadingModel, nativeRegions: nativeRegions) == [.i32(9), .i32(0)])
    }

    @Test(arguments: configurations)
    func conditionalArms(threadingModel: EngineConfiguration.ThreadingModel, nativeRegions: Bool) throws {
        let functions = """
            ;; Written in the `then` arm only.
            (func $then (param i32) (result i64) (local i64)
              (if (local.get 0) (then (local.set 1 (i64.const 7))))
              local.get 1)
            (func (export "then") (param i32) (result i64) call $dirty (call $then (local.get 0)))
            ;; Written in the `else` arm only.
            (func $else (param i32) (result i64) (local i64)
              (if (local.get 0) (then nop) (else (local.set 1 (i64.const 7))))
              local.get 1)
            (func (export "else") (param i32) (result i64) call $dirty (call $else (local.get 0)))
            ;; Written in both arms, but the `then` arm may leave before its write.
            (func $leave (param i32 i32) (result i64) (local i64)
              (block
                (if (local.get 0)
                  (then (br_if 1 (local.get 1)) (local.set 2 (i64.const 7)))
                  (else (local.set 2 (i64.const 8)))))
              local.get 2)
            (func (export "leave") (param i32 i32) (result i64) call $dirty (call $leave (local.get 0) (local.get 1)))
            ;; Written in both arms: no initialisation needed, and none must be missed.
            (func $both (param i32) (result i64) (local i64)
              (if (local.get 0) (then (local.set 1 (i64.const 7))) (else (local.set 1 (i64.const 8))))
              local.get 1)
            (func (export "both") (param i32) (result i64) call $dirty (call $both (local.get 0)))
            ;; An arm that ends unreachable does not count against the other one.
            (func $dead (param i32) (result i64) (local i64 i64)
              (block
                (if (local.get 0)
                  (then (local.set 1 (i64.const 7)) (br 1) (local.set 2 (i64.const 1)))
                  (else (local.set 1 (i64.const 8)))))
              (i64.add (local.get 1) (local.get 2)))
            (func (export "dead") (param i32) (result i64) call $dirty (call $dead (local.get 0)))
            """
        func run(_ name: String, _ arguments: [Value]) throws -> [Value] {
            try Self.run(functions, name, arguments, threadingModel: threadingModel, nativeRegions: nativeRegions)
        }
        #expect(try run("then", [.i32(0)]) == [.i64(0)])
        #expect(try run("then", [.i32(1)]) == [.i64(7)])
        #expect(try run("else", [.i32(0)]) == [.i64(7)])
        #expect(try run("else", [.i32(1)]) == [.i64(0)])
        #expect(try run("leave", [.i32(1), .i32(1)]) == [.i64(0)])
        #expect(try run("leave", [.i32(1), .i32(0)]) == [.i64(7)])
        #expect(try run("leave", [.i32(0), .i32(1)]) == [.i64(8)])
        #expect(try run("both", [.i32(0)]) == [.i64(8)])
        #expect(try run("both", [.i32(1)]) == [.i64(7)])
        #expect(try run("dead", [.i32(0)]) == [.i64(8)])
        #expect(try run("dead", [.i32(1)]) == [.i64(7)])
    }

    @Test(arguments: configurations)
    func loops(threadingModel: EngineConfiguration.ThreadingModel, nativeRegions: Bool) throws {
        let functions = """
            ;; The first iteration reads what later iterations wrote.
            (func $carried (param i32) (result i64) (local i64 i64)
              (loop
                (local.set 2 (i64.add (local.get 2) (local.get 1)))
                (local.set 1 (i64.const 5))
                (br_if 0 (local.tee 0 (i32.sub (local.get 0) (i32.const 1)))))
              local.get 2)
            (func (export "carried") (param i32) (result i64) call $dirty (call $carried (local.get 0)))
            ;; Left before the write on the first iteration.
            (func $early (param i32) (result i64) (local i64)
              (block
                (loop
                  (br_if 1 (i32.eqz (local.get 0)))
                  (local.set 1 (i64.const 5))
                  (local.set 0 (i32.sub (local.get 0) (i32.const 1)))
                  (br 0)))
              local.get 1)
            (func (export "early") (param i32) (result i64) call $dirty (call $early (local.get 0)))
            ;; Written before the loop: every iteration may read it.
            (func $before (param i32) (result i64) (local i64 i64)
              (local.set 1 (i64.const 3))
              (loop
                (local.set 2 (i64.add (local.get 2) (local.get 1)))
                (br_if 0 (local.tee 0 (i32.sub (local.get 0) (i32.const 1)))))
              local.get 2)
            (func (export "before") (param i32) (result i64) call $dirty (call $before (local.get 0)))
            """
        func run(_ name: String, _ argument: Int32) throws -> [Value] {
            try Self.run(functions, name, [.i32(UInt32(bitPattern: argument))], threadingModel: threadingModel, nativeRegions: nativeRegions)
        }
        #expect(try run("carried", 1) == [.i64(0)])
        #expect(try run("carried", 4) == [.i64(15)])
        #expect(try run("early", 0) == [.i64(0)])
        #expect(try run("early", 2) == [.i64(5)])
        #expect(try run("before", 3) == [.i64(9)])
    }

    @Test(arguments: configurations)
    func branchTables(threadingModel: EngineConfiguration.ThreadingModel, nativeRegions: Bool) throws {
        let functions = """
            ;; Case 0 writes local 1, case 1 writes local 2, the default writes neither,
            ;; and every case falls into the same end.
            (func $table (param i32) (result i64 i64 i64) (local i64 i64 i64)
              (local.set 3 (i64.const 1))
              (block $end
                (block $default
                  (block $one
                    (block $zero
                      (br_table $zero $one $default (local.get 0)))
                    (local.set 1 (i64.const 10))
                    (br $end))
                  (local.set 2 (i64.const 20))
                  (br $end)))
              local.get 1 local.get 2 local.get 3)
            (func (export "table") (param i32) (result i64 i64 i64) call $dirty (call $table (local.get 0)))
            ;; Written before a table whose targets all read it.
            (func $written (param i32) (result i64) (local i64 i64)
              (block $end
                (block $a
                  (block $b
                    (local.set 1 (i64.const 4))
                    (br_table $a $b $end (local.get 0)))
                  (local.set 2 (i64.const 100)))
                (local.set 1 (i64.add (local.get 1) (i64.const 1))))
              (i64.add (local.get 1) (local.get 2)))
            (func (export "written") (param i32) (result i64) call $dirty (call $written (local.get 0)))
            """
        func run(_ name: String, _ argument: UInt32) throws -> [Value] {
            try Self.run(functions, name, [.i32(argument)], threadingModel: threadingModel, nativeRegions: nativeRegions)
        }
        #expect(try run("table", 0) == [.i64(10), .i64(0), .i64(1)])
        #expect(try run("table", 1) == [.i64(0), .i64(20), .i64(1)])
        #expect(try run("table", 2) == [.i64(0), .i64(0), .i64(1)])
        #expect(try run("table", 9) == [.i64(0), .i64(0), .i64(1)])
        #expect(try run("written", 0) == [.i64(5)])
        #expect(try run("written", 1) == [.i64(105)])
        #expect(try run("written", 2) == [.i64(4)])
    }

    @Test(arguments: configurations)
    func exceptions(threadingModel: EngineConfiguration.ThreadingModel, nativeRegions: Bool) throws {
        let functions = """
            ;; A throw may leave the body before either write or between them.
            (func $caught (param i32) (result i64 i64) (local i64 i64)
              (block $handler (result i32)
                (try_table (catch $e $handler)
                  (if (i32.eq (local.get 0) (i32.const 1)) (then (call $throw (i32.const 1))))
                  (local.set 1 (i64.const 5))
                  (if (i32.eq (local.get 0) (i32.const 2)) (then (call $throw (i32.const 2))))
                  (local.set 2 (i64.const 6)))
                (i32.const 0))
              drop
              local.get 1 local.get 2)
            (func (export "caught") (param i32) (result i64 i64) call $dirty (call $caught (local.get 0)))
            ;; Written before the body: the handler may rely on it.
            (func $kept (param i32) (result i64) (local i64)
              (local.set 1 (i64.const 3))
              (block $handler
                (try_table (catch_all $handler)
                  (if (local.get 0) (then (call $throw (i32.const 1))))
                  (local.set 1 (i64.const 4))))
              local.get 1)
            (func (export "kept") (param i32) (result i64) call $dirty (call $kept (local.get 0)))
            """
        func run(_ name: String, _ argument: UInt32) throws -> [Value] {
            try Self.run(functions, name, [.i32(argument)], threadingModel: threadingModel, nativeRegions: nativeRegions)
        }
        #expect(try run("caught", 0) == [.i64(5), .i64(6)])
        #expect(try run("caught", 1) == [.i64(0), .i64(0)])
        #expect(try run("caught", 2) == [.i64(5), .i64(0)])
        #expect(try run("kept", 0) == [.i64(4)])
        #expect(try run("kept", 1) == [.i64(3)])
    }

    /// More locals than the translator tracks, and enough unwritten ones that
    /// the frame image has to reach them.
    @Test(arguments: configurations)
    func manyLocals(threadingModel: EngineConfiguration.ThreadingModel, nativeRegions: Bool) throws {
        let count = 300
        // Local 0 is the parameter. Even locals are written when the parameter is non-zero.
        let writes = stride(from: 2, through: count, by: 2).map { "(local.set \($0) (i64.const \($0)))" }.joined(separator: " ")
        let sum = (1...count).reduce("(i64.const 0)") { "(i64.add \($0) (local.get \($1)))" }
        let functions = """
            (func $many (param i32) (result i64) \(Self.locals(count))
              (if (local.get 0) (then \(writes)))
              \(sum))
            (func (export "many") (param i32) (result i64) call $dirty (call $many (local.get 0)))
            ;; Only one of the untracked locals is read, and nothing writes it.
            (func $last (result i64) \(Self.locals(count))
              (local.set 0 (i64.const 1))
              (i64.add (local.get 0) (local.get \(count - 1))))
            (func (export "last") (result i64) call $dirty call $last)
            ;; A tracked and an untracked local, both written on every path.
            (func $written (result i64) \(Self.locals(count))
              (local.set 3 (i64.const 1))
              (local.set \(count - 2) (i64.const 2))
              (i64.add (local.get 3) (local.get \(count - 2))))
            (func (export "written") (result i64) call $dirty call $written)
            """
        func run(_ name: String, _ arguments: [Value] = []) throws -> [Value] {
            try Self.run(functions, name, arguments, dirtySlots: 700, threadingModel: threadingModel, nativeRegions: nativeRegions)
        }
        let evenSum = UInt64(stride(from: 2, through: count, by: 2).reduce(0, +))
        #expect(try run("many", [.i32(0)]) == [.i64(0)])
        #expect(try run("many", [.i32(1)]) == [.i64(evenSum)])
        #expect(try run("last") == [.i64(1)])
        #expect(try run("written") == [.i64(3)])
    }

    @Test(arguments: configurations)
    func referencesAndVectors(threadingModel: EngineConfiguration.ThreadingModel, nativeRegions: Bool) throws {
        let functions = """
            (func $null (param i32) (result i32 i32) (local funcref externref)
              (if (local.get 0) (then (local.set 1 (ref.func $nop))))
              (ref.is_null (local.get 1)) (ref.is_null (local.get 2)))
            (elem declare func $nop)
            (func (export "null") (param i32) (result i32 i32) call $dirty (call $null (local.get 0)))
            (func $mixed (result i32 i64 f32 f64) (local i32 i64 f32 f64)
              local.get 0 local.get 1 local.get 2 local.get 3)
            (func (export "mixed") (result i32 i64 f32 f64) call $dirty call $mixed)
            """
        func run(_ name: String, _ arguments: [Value] = []) throws -> [Value] {
            try Self.run(functions, name, arguments, threadingModel: threadingModel, nativeRegions: nativeRegions)
        }
        #expect(try run("null", [.i32(0)]) == [.i32(1), .i32(1)])
        #expect(try run("null", [.i32(1)]) == [.i32(0), .i32(1)])
        #expect(try run("mixed") == [.i32(0), .i64(0), .f32(0), .f64(0)])
    }
}
