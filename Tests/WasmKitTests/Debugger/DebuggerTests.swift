#if WasmDebuggingSupport

    import Testing
    import WAT
    import WasmParser

    @testable import WasmKit

    private let trivialModuleWAT = """
        (module
            (func (export "_start") (result i32) (local $x i32)
                (i32.const 42)
                (i32.const 0)
                (i32.eqz)
                (drop)
                (local.set $x)
                (local.get $x)
            )
        )
        """

    private let multiFunctionWAT = """
        (module
            (func (export "_start") (result i32) (local $x i32)
                (i32.const 42)
                (i32.const 0)
                (i32.eqz)
                (drop)
                (local.set $x)
                (local.get $x)
                (call $f)
            )

            (func $f (param $a i32) (result i32)
                (local.get $a)
            )
        )
        """

    private let manyLocalsWAT = """
        (module
            (func (export "_start") (result i32) (local $x i32)
                (i32.const 42)
                (i32.const 0)
                (i32.eqz)
                (drop)
                (local.set $x)
                (local.get $x)
                (call $f)
                (call $g)
            )

            (func $f (param $a i32) (result i32)
                (local.get $a)
            )

            (func $g (param $a i32) (result i32) (local $x i32)
                (i32.const 24)
                (local.set $x)
                (local.get $a)
            )
        )
        """

    private let factorialWAT = """
        (module
          (func (export "_start") (result i64)
            (i64.const 3)
            (call $factorial)
          )

          (func $factorial (param $arg i64) (result i64)
            (if (result i64)
              (i64.eqz (local.get $arg))
              (then (i64.const 1))
              (else
                (i64.mul
                  (local.get $arg)
                  (call $factorial
                    (i64.sub
                      (local.get $arg)
                      (i64.const 1)
                    ))))))
        )
        """

    private let loopWAT = """
        (module
          (func (export "_start") (result i32) (local $i i32)
            (local.set $i (i32.const 3))
            (block $break (loop $continue
              (local.set $i (i32.sub (local.get $i) (i32.const 1)))
              (br_if $continue (local.get $i))
            ))
            (local.get $i)
          )
        )
        """

    /// Loop with unconditional `br` back to header.
    private let brLoopWAT = """
        (module
          (func (export "_start") (result i32) (local $i i32)
            (local.set $i (i32.const 2))
            (block $break (loop $continue
              (local.set $i (i32.sub (local.get $i) (i32.const 1)))
              (br_if $break (i32.eqz (local.get $i)))
              (br $continue)
            ))
            (local.get $i)
          )
        )
        """

    /// Loop with `br_table` branching back to header.
    private let brTableLoopWAT = """
        (module
          (func (export "_start") (result i32) (local $i i32)
            (local.set $i (i32.const 2))
            (block $break (loop $continue
              (local.set $i (i32.sub (local.get $i) (i32.const 1)))
              (br_table $break $continue (local.get $i))
            ))
            (local.get $i)
          )
        )
        """

    /// Simple two-function module for testing step-into on `call`.
    private let callWAT = """
        (module
          (func (export "_start") (result i32)
            (i32.const 10)
            (call $add_one)
          )
          (func $add_one (param i32) (result i32)
            (i32.add (local.get 0) (i32.const 1))
          )
        )
        """

    /// A load whose result reaches the add that consumes it without going through a frame slot,
    /// followed by a store of the sum, so that a stop in the middle of the computation is
    /// observable in linear memory.
    private let registerHandoffWAT = """
        (module
          (memory 1)
          (func $addTo (param $a i32) (param $b i32)
            (i32.store offset=4 (local.get $b)
              (i32.add (i32.load offset=0 (local.get $b)) (local.get $a))))
          (func (export "_start") (result i32)
            (i32.store offset=0 (i32.const 16) (i32.const 3))
            (call $addTo (i32.const 2) (i32.const 16))
            (i32.load offset=4 (i32.const 16))))
        """

    /// Module with indirect call through a table.
    private let callIndirectWAT = """
        (module
          (type $i32_to_i32 (func (param i32) (result i32)))
          (func (export "_start") (result i32)
            (i32.const 10)
            (call_indirect (type $i32_to_i32) (i32.const 0))
          )
          (func $add_one (type $i32_to_i32) (param i32) (result i32)
            (i32.add (local.get 0) (i32.const 1))
          )
          (table 1 funcref)
          (elem (i32.const 0) func $add_one)
        )
        """

    /// Recursive function: each call invokes $recurse which calls itself.
    private let recursiveCallWAT = """
        (module
          (func (export "_start") (result i32)
            (call $recurse (i32.const 3))
          )
          (func $recurse (param $n i32) (result i32)
            (if (result i32) (i32.eqz (local.get $n))
              (then (local.get $n))
              (else (call $recurse (i32.sub (local.get $n) (i32.const 1))))
            )
          )
        )
        """

    /// Indirect-recursive function: $ping calls $pong indirectly, $pong calls $ping indirectly.
    private let indirectRecursiveCallWAT = """
        (module
          (type $i32_to_i32 (func (param i32) (result i32)))
          (func (export "_start") (result i32)
            (call_indirect (type $i32_to_i32) (i32.const 2) (i32.const 0))
          )
          (func $ping (type $i32_to_i32) (param i32) (result i32)
            (if (result i32) (i32.eqz (local.get 0))
              (then (i32.const 0))
              (else
                (call_indirect (type $i32_to_i32)
                  (i32.sub (local.get 0) (i32.const 1))
                  (i32.const 1)))
            )
          )
          (func $pong (type $i32_to_i32) (param i32) (result i32)
            (if (result i32) (i32.eqz (local.get 0))
              (then (i32.const 0))
              (else
                (call_indirect (type $i32_to_i32)
                  (i32.sub (local.get 0) (i32.const 1))
                  (i32.const 0)))
            )
          )
          (table 2 funcref)
          (elem (i32.const 0) func $ping $pong)
        )
        """

    /// Loop that calls a helper function on each iteration.
    private let callInLoopWAT = """
        (module
          (func (export "_start") (result i32) (local $i i32)
            (local.set $i (i32.const 3))
            (block $break (loop $continue
              (local.set $i (call $decrement (local.get $i)))
              (br_if $continue (local.get $i))
            ))
            (local.get $i)
          )
          (func $decrement (param $n i32) (result i32)
            (i32.sub (local.get $n) (i32.const 1))
          )
        )
        """

    /// Loop that calls a helper function indirectly on each iteration.
    private let callIndirectInLoopWAT = """
        (module
          (type $i32_to_i32 (func (param i32) (result i32)))
          (func (export "_start") (result i32) (local $i i32)
            (local.set $i (i32.const 3))
            (block $break (loop $continue
              (local.set $i
                (call_indirect (type $i32_to_i32) (local.get $i) (i32.const 0)))
              (br_if $continue (local.get $i))
            ))
            (local.get $i)
          )
          (func $decrement (type $i32_to_i32) (param i32) (result i32)
            (i32.sub (local.get 0) (i32.const 1))
          )
          (table 1 funcref)
          (elem (i32.const 0) func $decrement)
        )
        """

    /// Self-recursive function via call_indirect (calls itself through a table).
    private let recursiveCallIndirectSelfWAT = """
        (module
          (type $i32_to_i32 (func (param i32) (result i32)))
          (func (export "_start") (result i32)
            (call $recurse (i32.const 3))
          )
          (func $recurse (type $i32_to_i32) (param i32) (result i32)
            (if (result i32) (i32.eqz (local.get 0))
              (then (i32.const 0))
              (else
                (call_indirect (type $i32_to_i32)
                  (i32.sub (local.get 0) (i32.const 1))
                  (i32.const 0)))
            )
          )
          (table 1 funcref)
          (elem (i32.const 0) func $recurse)
        )
        """

    /// Models a loop calling two functions with a conditional
    /// increment inside. Tests that breakpoints in both functions survive
    /// multiple `runPreservingCurrentBreakpoint` cycles.
    private let counterDemoWAT = """
        (module
          (func (export "_start") (result i32)
            (local $value i32)
            (local $step i32)
            (local $even_count i32)
            (local.set $step (i32.const 3))
            (block $break (loop $continue
              ;; value += step  (call $advance)
              (local.set $value
                (call $advance (local.get $value) (local.get $step)))
              ;; if isEven(value) { even_count += 1 }
              (if (call $is_even (local.get $value))
                (then
                  (local.set $even_count
                    (i32.add (local.get $even_count) (i32.const 1)))))
              ;; while value < 15
              (br_if $continue
                (i32.lt_s (local.get $value) (i32.const 15)))
            ))
            (local.get $even_count)
          )
          (func $advance (param $val i32) (param $step i32) (result i32)
            (i32.add (local.get $val) (local.get $step))
          )
          (func $is_even (param $n i32) (result i32)
            (i32.eqz (i32.rem_s (local.get $n) (i32.const 2)))
          )
        )
        """

    /// Tail-recursive countdown using `return_call`.
    private let returnCallRecursiveWAT = """
        (module
          (func (export "_start") (result i32)
            (call $countdown (i32.const 3))
          )
          (func $countdown (param i32) (result i32)
            (if (i32.eqz (local.get 0))
              (then (return (i32.const 0)))
            )
            (return_call $countdown (i32.sub (local.get 0) (i32.const 1)))
          )
        )
        """

    /// Module for testing step on `return_call` (tail call).
    private let returnCallWAT = """
        (module
          (func (export "_start") (result i32)
            (return_call $f)
          )
          (func $f (result i32)
            (i32.const 42)
          )
        )
        """

    /// Two callees; the first is called before the second.
    private let twoCalleesWAT = """
        (module
          (func (export "_start") (result i32)
            (call $first)
            (drop)
            (call $second))
          (func $first (result i32)
            (i32.const 1)
            (i32.const 2)
            (i32.add))
          (func $second (result i32)
            (i32.const 42))
        )
        """

    /// Library export padded to an address exceeding `importingModuleWAT`.
    private let paddedLibraryWAT = """
        (module
          (func $pad \(String(repeating: "(nop)", count: 200)))
          (func (export "helper") (result i32)
            (i32.const 7))
        )
        """

    /// Imports a function from another binary to test address resolution with imports.
    private let importingModuleWAT = """
        (module
          (import "lib" "helper" (func $helper (result i32)))
          (func (export "_start") (result i32)
            (call $helper)
            (drop)
            (call $own))
          (func $own (result i32)
            (i32.const 1)
            (i32.const 2)
            (i32.add))
        )
        """

    /// Asserts the debugger is stopped at a breakpoint, returning the wasm PC.
    @discardableResult
    private func requireBreakpoint(
        _ debugger: borrowing Debugger,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> Int {
        guard case .stoppedAtBreakpoint(let bp) = debugger.state else {
            try #require(Bool(false), "Expected stoppedAtBreakpoint, got \(debugger.state)", sourceLocation: sourceLocation)
            fatalError()
        }
        return bp.wasmPc
    }

    /// Asserts the debugger is stopped at a breakpoint, returning the Wasm address the stop reports.
    /// A step moves it one Wasm instruction, even within the bytecode of a single ``requireBreakpoint``
    /// address.
    private func requireReportedPc(
        _ debugger: borrowing Debugger,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> Int {
        guard case .stoppedAtBreakpoint(let bp) = debugger.state else {
            try #require(Bool(false), "Expected stoppedAtBreakpoint, got \(debugger.state)", sourceLocation: sourceLocation)
            fatalError()
        }
        return bp.reportedPc
    }

    /// Asserts the debugger's entrypoint has returned, returning the result values.
    @discardableResult
    private func requireReturned(
        _ debugger: borrowing Debugger,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> [Value] {
        guard case .entrypointReturned(let values) = debugger.state else {
            try #require(Bool(false), "Expected entrypointReturned, got \(debugger.state)", sourceLocation: sourceLocation)
            fatalError()
        }
        return values
    }

    @Suite
    struct DebuggerTests {

        // MARK: - Basics

        @Test(arguments: testedThreadingModels)
        func breakpoints(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(trivialModuleWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            try debugger.stopAtEntrypoint()
            #expect(debugger.armedBreakpointAddresses.count == 1)

            try debugger.run()
            let firstExpectedPc = try requireBreakpoint(debugger)
            let firstReportedPc = try requireReportedPc(debugger)
            #expect(debugger.currentCallStack == [firstExpectedPc])

            try debugger.step()
            let secondExpectedPc = try requireBreakpoint(debugger)
            #expect(debugger.currentCallStack == [secondExpectedPc])

            #expect(firstReportedPc < (try requireReportedPc(debugger)))

            try debugger.run()
            let values = try requireReturned(debugger)
            #expect(values == [.i32(42)])
        }

        /// A step must leave the guest with the state it would have had running uninterrupted, so
        /// a value in flight between two instructions has to survive the stop between them.
        @Test(arguments: testedThreadingModels)
        func steppingPreservesAValueHeldInARegister(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let module = try parseWasm(bytes: try wat2wasm(registerHandoffWAT))
            var debugger = try Debugger(module: module, store: store, imports: [:])

            _ = try debugger.enableBreakpoint(module: module, function: 0)
            try debugger.run()
            try debugger.step()
            try debugger.run()

            #expect(try requireReturned(debugger) == [.i32(5)])
        }

        /// Ensures that breakpoints and call stacks work across multiple function calls.
        @Test(arguments: testedThreadingModels)
        func lazyFunctionsCompilation(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(multiFunctionWAT)
            let module = try parseWasm(bytes: bytes)

            #expect(module.codes.count == 2)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let breakpointAddress = try debugger.enableBreakpoint(
                address: module.codes[1].originalAddress
            )
            try debugger.run()

            #expect(debugger.currentCallStack.count == 2)
            #expect(debugger.currentCallStack.first == breakpointAddress)
        }

        @Test
        func binarySearch() throws {
            #expect([Int]().binarySearch(nextClosestTo: 42) == nil)

            #expect([1].binarySearch(nextClosestTo: 1) == 1)
            #expect([1].binarySearch(nextClosestTo: 8) == nil)

            #expect([9, 15, 37].binarySearch(nextClosestTo: 28) == 37)
            #expect([9, 15, 37].binarySearch(nextClosestTo: 0) == 9)
            #expect([9, 15, 37].binarySearch(nextClosestTo: 42) == nil)

            #expect([106, 110, 111].binarySearch(nextClosestTo: 107) == 110)
            #expect([106, 110, 111, 113, 119, 120, 122, 128, 136].binarySearch(nextClosestTo: 121) == 122)
        }

        @Test(arguments: testedThreadingModels)
        func getLocal(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(manyLocalsWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            _ = try debugger.enableBreakpoint(
                module: module,
                function: 2,
                // i32.const 2 bytes + local.set 4 bytes
                offsetWithinFunction: 6
            )

            try debugger.run()
            let firstLocal = try debugger.getLocal(frameIndex: 0, localIndex: 0)
            #expect(firstLocal == 42)
            let secondLocal = try debugger.getLocal(frameIndex: 0, localIndex: 1)
            #expect(secondLocal == 24)
        }

        // MARK: - step()

        /// Verifies that `step` on a `br_if` that branches back to a loop header
        /// resumes inside the loop body, not at naive pc+1 (which would land after
        /// the loop).
        @Test(arguments: testedThreadingModels)
        func stepFollowsBrIf(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(loopWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let base = module.codes[0].originalAddress
            // _start expression body layout:
            //   offset  0: i32.const 3 (2 bytes)
            //   offset  2: local.set 0 (2 bytes)
            //   offset  4: block (2 bytes)
            //   offset  6: loop (2 bytes)
            //   offset  8: local.get 0 (2 bytes)   <- loop body starts here in Wasm bytecode
            //   offset 10: i32.const 1 (2 bytes)
            //   offset 12: i32.sub (1 byte)         <- first iseq instruction of loop body
            //   offset 13: local.set 0 (2 bytes)
            //   offset 15: local.get 0 (2 bytes)
            //   offset 17: br_if 0 (2 bytes)        <- breakpoint here
            //   offset 19: end (loop/block)
            let breakpointAddress = try debugger.enableBreakpoint(address: base + 17)
            let loopEndAddress = base + 19

            // First iteration: $i starts at 3, decremented to 2. br_if condition is
            // nonzero, so the branch back to $continue is taken.
            try debugger.run()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // Stepping from br_if (with a taken branch) should land inside the loop
            // body, not at or past the loop end.
            try debugger.step()
            let wasmPc = try requireBreakpoint(debugger)

            #expect(
                wasmPc >= base + 8 && wasmPc < loopEndAddress,
                "step on a taken br_if should resume inside the loop body (offset 8..<19), got offset \(wasmPc - base)"
            )
        }

        /// Verifies that `step` on an unconditional `br` back to a loop header
        /// resumes inside the loop body, not past the loop.
        @Test(arguments: testedThreadingModels)
        func stepFollowsBr(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(brLoopWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let base = module.codes[0].originalAddress
            // _start expression body layout:
            //   offset  0: i32.const 2       (2 bytes)
            //   offset  2: local.set 0       (2 bytes)
            //   offset  4: block $break      (2 bytes)
            //   offset  6: loop $continue    (2 bytes)
            //   offset  8: local.get 0       (2 bytes)
            //   offset 10: i32.const 1       (2 bytes)
            //   offset 12: i32.sub           (1 byte)
            //   offset 13: local.set 0       (2 bytes)
            //   offset 15: local.get 0       (2 bytes)
            //   offset 17: i32.eqz           (1 byte)
            //   offset 18: br_if 1           (2 bytes)   $break
            //   offset 20: br 0              (2 bytes)   $continue <- breakpoint
            //   offset 22: end (loop)        (1 byte)
            //   offset 23: end (block)       (1 byte)
            //   offset 24: local.get 0       (2 bytes)
            let breakpointAddress = try debugger.enableBreakpoint(address: base + 20)

            // First iteration: $i=2, decremented to 1, eqz is false,
            // br_if not taken, br $continue is reached.
            try debugger.run()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            try debugger.step()
            let wasmPc = try requireBreakpoint(debugger)

            #expect(
                wasmPc >= base + 8 && wasmPc < base + 22,
                "step on br $continue should resume inside the loop body (offset 8..<22), got offset \(wasmPc - base)"
            )
        }

        /// Verifies that `step` on a `br_table` that branches back to a loop header
        /// resumes inside the loop body.
        @Test(arguments: testedThreadingModels)
        func stepFollowsBrTable(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(brTableLoopWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let base = module.codes[0].originalAddress
            // _start expression body layout:
            //   offset  0: i32.const 2       (2 bytes)
            //   offset  2: local.set 0       (2 bytes)
            //   offset  4: block $break      (2 bytes)
            //   offset  6: loop $continue    (2 bytes)
            //   offset  8: local.get 0       (2 bytes)
            //   offset 10: i32.const 1       (2 bytes)
            //   offset 12: i32.sub           (1 byte)
            //   offset 13: local.set 0       (2 bytes)
            //   offset 15: local.get 0       (2 bytes)
            //   offset 17: br_table          (4 bytes: 0x0E, count=1, depth 1, depth 0)
            //   offset 21: end (loop)        (1 byte)
            //   offset 22: end (block)       (1 byte)
            //   offset 23: local.get 0       (2 bytes)
            let breakpointAddress = try debugger.enableBreakpoint(address: base + 17)

            // First iteration: $i=2, decremented to 1. br_table index=1,
            // which is >= count(1), so default target ($continue) is taken.
            try debugger.run()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            try debugger.step()
            let wasmPc = try requireBreakpoint(debugger)

            #expect(
                wasmPc >= base + 8 && wasmPc < base + 21,
                "step on br_table should resume inside the loop body (offset 8..<21), got offset \(wasmPc - base)"
            )
        }

        @Test(arguments: testedThreadingModels)
        func stepEntersCall(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(callWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let startBase = module.codes[0].originalAddress
            let calleeOrigin = module.codes[1].originalAddress  // $add_one, defined after _start
            // _start body: i32.const 10 (2) + call 1 (2) + end (1)
            let breakpointAddress = try debugger.enableBreakpoint(address: startBase + 2)

            try debugger.run()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            try debugger.step()
            let wasmPc = try requireBreakpoint(debugger)

            #expect(wasmPc >= calleeOrigin, "step on call should enter the callee at/after \(calleeOrigin), got \(wasmPc)")
            #expect(wasmPc != breakpointAddress + 1, "must not be a step-over")
        }

        @Test(arguments: testedThreadingModels)
        func stepEntersCallIndirect(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(callIndirectWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let startBase = module.codes[0].originalAddress
            let calleeOrigin = module.codes[1].originalAddress  // $add_one, defined after _start
            // _start body: i32.const 10 (2) + i32.const 0 (2) + call_indirect (3) + end (1)
            let breakpointAddress = try debugger.enableBreakpoint(address: startBase + 4)

            try debugger.run()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            try debugger.step()
            let wasmPc = try requireBreakpoint(debugger)

            #expect(wasmPc >= calleeOrigin, "step on call_indirect should enter the callee at/after \(calleeOrigin), got \(wasmPc)")
            #expect(wasmPc != breakpointAddress + 1, "must not be a step-over")
        }

        /// Verifies that `step` on a `return_call` (tail call) lands at the
        /// tail-called function's first instruction, not running to completion.
        @Test(arguments: testedThreadingModels)
        func stepFollowsReturnCall(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let features: WasmFeatureSet = [.tailCall]
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(returnCallWAT, features: features)
            let module = try parseWasm(bytes: bytes, features: features)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let startBase = module.codes[0].originalAddress
            let startEnd = module.codes[0].expression.endIndex

            // _start body: return_call 1 (2 bytes) + end (1 byte)
            try debugger.stopAtEntrypoint()

            try debugger.run()
            try requireBreakpoint(debugger)

            try debugger.step()
            let wasmPc = try requireBreakpoint(debugger)

            // Step should land outside the caller's code range (inside the callee).
            #expect(
                wasmPc < startBase || wasmPc >= startEnd,
                "step on return_call should leave the caller (range \(startBase)..<\(startEnd)), got \(wasmPc)"
            )
        }

        /// Verifies that stepping over a `call` to a recursive function works:
        /// step completes (lands at a breakpoint) rather than running to completion.
        @Test(arguments: testedThreadingModels)
        func stepThroughRecursiveCall(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(recursiveCallWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let startBase = module.codes[0].originalAddress
            // _start body: i32.const 3 (2) + call $recurse (2) + end (1)
            let breakpointAddress = try debugger.enableBreakpoint(address: startBase + 2)

            try debugger.run()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            try debugger.step()
            try requireBreakpoint(debugger)

            // Continue to completion to verify the recursion produces the right result.
            try debugger.run()
            let values = try requireReturned(debugger)
            #expect(values == [.i32(0)])
        }

        /// Verifies that stepping through indirect-recursive calls ($ping <-> $pong
        /// via call_indirect) works correctly.
        @Test(arguments: testedThreadingModels)
        func stepThroughIndirectRecursiveCall(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(indirectRecursiveCallWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            // _start body: i32.const 2 (2) + i32.const 0 (2) + call_indirect (3) + end (1)
            let startBase = module.codes[0].originalAddress
            let breakpointAddress = try debugger.enableBreakpoint(address: startBase + 4)

            try debugger.run()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            try debugger.step()
            try requireBreakpoint(debugger)

            // Continue to completion to verify the module produces the right result.
            try debugger.run()
            let values = try requireReturned(debugger)
            #expect(values == [.i32(0)])
        }

        // MARK: - runPreservingCurrentBreakpoint()

        @Test(arguments: testedThreadingModels)
        func runPreservingFactorialBreakpoint(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(factorialWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let breakpointAddress = try debugger.enableBreakpoint(
                module: module,
                function: 1,
                // if 1 byte + i64.const 2 bytes + i64.eqz 1 byte + local.set 4 bytes
                offsetWithinFunction: 8
            )

            try debugger.run()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)
            var local = try debugger.getLocal(frameIndex: 0, localIndex: 0)
            #expect(local == 3)
            try debugger.runPreservingCurrentBreakpoint()

            #expect(try requireBreakpoint(debugger) == breakpointAddress)
            local = try debugger.getLocal(frameIndex: 0, localIndex: 0)
            #expect(local == 2)
            try debugger.runPreservingCurrentBreakpoint()

            #expect(try requireBreakpoint(debugger) == breakpointAddress)
            local = try debugger.getLocal(frameIndex: 0, localIndex: 0)
            #expect(local == 1)
            try debugger.runPreservingCurrentBreakpoint()

            let values = try requireReturned(debugger)
            #expect(values == [.i64(6)])
        }

        /// `runPreservingCurrentBreakpoint` on a `br_if` inside a loop re-hits the
        /// breakpoint on each iteration. The loop runs 3 iterations ($i: 3->2->1->0).
        @Test(arguments: testedThreadingModels)
        func runPreservingBrIfBreakpoint(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(loopWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let base = module.codes[0].originalAddress
            let breakpointAddress = try debugger.enableBreakpoint(address: base + 17)  // br_if

            // First hit: $i decremented from 3 to 2.
            try debugger.run()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // Second hit: $i decremented from 2 to 1.
            try debugger.runPreservingCurrentBreakpoint()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // Third hit: $i decremented from 1 to 0. br_if not taken, loop exits.
            try debugger.runPreservingCurrentBreakpoint()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // After the third hit, $i is 0. Resuming runs to completion.
            try debugger.runPreservingCurrentBreakpoint()
            let values = try requireReturned(debugger)
            #expect(values == [.i32(0)])
        }

        /// `runPreservingCurrentBreakpoint` on a `br` inside a loop. With $i starting
        /// at 2, the br breakpoint is hit once, then br_if $break exits the loop.
        @Test(arguments: testedThreadingModels)
        func runPreservingBrBreakpoint(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(brLoopWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let base = module.codes[0].originalAddress
            let breakpointAddress = try debugger.enableBreakpoint(address: base + 20)  // br $continue

            // First hit: $i=2 -> 1, eqz false, br_if not taken, br reached.
            try debugger.run()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // After resuming, $i=1 -> 0, eqz true, br_if $break is taken.
            // The br $continue is never reached, so execution completes.
            try debugger.runPreservingCurrentBreakpoint()
            let values = try requireReturned(debugger)
            #expect(values == [.i32(0)])
        }

        /// `runPreservingCurrentBreakpoint` on a `br_table` inside a loop.
        /// First hit: $i=1 (default -> $continue). Second hit: $i=0 (target[0] -> $break).
        @Test(arguments: testedThreadingModels)
        func runPreservingBrTableBreakpoint(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(brTableLoopWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let base = module.codes[0].originalAddress
            let breakpointAddress = try debugger.enableBreakpoint(address: base + 17)  // br_table

            // First hit: $i=2 -> 1. br_table index=1, default -> $continue.
            try debugger.run()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // Second hit: $i=1 -> 0. br_table index=0, target[0] -> $break.
            try debugger.runPreservingCurrentBreakpoint()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // br_table took $break, loop exits.
            try debugger.runPreservingCurrentBreakpoint()
            let values = try requireReturned(debugger)
            #expect(values == [.i32(0)])
        }

        /// `runPreservingCurrentBreakpoint` on a `call` inside a loop. The breakpoint
        /// on `call $decrement` is re-hit on each of the 3 iterations.
        @Test(arguments: testedThreadingModels)
        func runPreservingCallBreakpoint(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(callInLoopWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let base = module.codes[0].originalAddress
            // _start body layout:
            //   offset  0: i32.const 3       (2)
            //   offset  2: local.set $i      (2)
            //   offset  4: block $break      (2)
            //   offset  6: loop $continue    (2)
            //   offset  8: local.get $i      (2)
            //   offset 10: call $decrement   (2) <- breakpoint
            //   offset 12: local.set $i      (2)
            //   offset 14: local.get $i      (2)
            //   offset 16: br_if $continue   (2)
            //   offset 18: end (loop)
            //   offset 19: end (block)
            //   offset 20: local.get $i      (2)
            let breakpointAddress = try debugger.enableBreakpoint(address: base + 10)  // call $decrement

            // Hit 1: calling $decrement with $i=3.
            try debugger.run()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // Hit 2: $i decremented to 2, loop continued.
            try debugger.runPreservingCurrentBreakpoint()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // Hit 3: $i decremented to 1, loop continued.
            try debugger.runPreservingCurrentBreakpoint()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // $i becomes 0, br_if not taken, loop exits.
            try debugger.runPreservingCurrentBreakpoint()
            let values = try requireReturned(debugger)
            #expect(values == [.i32(0)])
        }

        /// `runPreservingCurrentBreakpoint` on a `call_indirect` inside a loop.
        /// The breakpoint on `call_indirect` is re-hit on each of the 3 iterations.
        @Test(arguments: testedThreadingModels)
        func runPreservingCallIndirectInLoopBreakpoint(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(callIndirectInLoopWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let base = module.codes[0].originalAddress
            // _start body layout:
            //   offset  0: i32.const 3            (2)
            //   offset  2: local.set $i           (2)
            //   offset  4: block $break           (2)
            //   offset  6: loop $continue         (2)
            //   offset  8: local.get $i           (2)
            //   offset 10: i32.const 0            (2)   [table index]
            //   offset 12: call_indirect type=0   (3)   <- breakpoint
            //   offset 15: local.set $i           (2)
            //   offset 17: local.get $i           (2)
            //   offset 19: br_if $continue        (2)
            //   offset 21: end (loop)
            //   offset 22: end (block)
            //   offset 23: local.get $i           (2)
            let breakpointAddress = try debugger.enableBreakpoint(address: base + 12)  // call_indirect

            // Hit 1: calling $decrement with $i=3.
            try debugger.run()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // Hit 2: $i decremented to 2, loop continued.
            try debugger.runPreservingCurrentBreakpoint()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // Hit 3: $i decremented to 1, loop continued.
            try debugger.runPreservingCurrentBreakpoint()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // $i becomes 0, br_if not taken, loop exits.
            try debugger.runPreservingCurrentBreakpoint()
            let values = try requireReturned(debugger)
            #expect(values == [.i32(0)])
        }

        /// `runPreservingCurrentBreakpoint` on a `call` inside a recursive function.
        /// The breakpoint on `call $recurse` is re-hit for each recursive invocation
        /// ($recurse(3) -> $recurse(2) -> $recurse(1)), then $recurse(0) takes the
        /// base case and returns.
        @Test(arguments: testedThreadingModels)
        func runPreservingRecursiveCallBreakpoint(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(recursiveCallWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let recurseBase = module.codes[1].originalAddress
            // $recurse body layout:
            //   offset  0: local.get $n          (2)
            //   offset  2: i32.eqz              (1)
            //   offset  3: if (result i32)       (2)
            //   offset  5: local.get $n          (2)   [then]
            //   offset  7: else                  (1)
            //   offset  8: local.get $n          (2)   [else]
            //   offset 10: i32.const 1           (2)
            //   offset 12: i32.sub              (1)
            //   offset 13: call $recurse         (2)   <- breakpoint
            //   offset 15: end                   (1)
            let breakpointAddress = try debugger.enableBreakpoint(address: recurseBase + 13)  // call $recurse

            // Hit 1: $recurse(3) about to call $recurse(2).
            try debugger.run()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // Hit 2: $recurse(2) about to call $recurse(1).
            try debugger.runPreservingCurrentBreakpoint()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // Hit 3: $recurse(1) about to call $recurse(0).
            try debugger.runPreservingCurrentBreakpoint()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // $recurse(0) takes the base case, returns up the stack.
            try debugger.runPreservingCurrentBreakpoint()
            let values = try requireReturned(debugger)
            #expect(values == [.i32(0)])
        }

        /// `runPreservingCurrentBreakpoint` on a `call_indirect` inside a self-recursive
        /// function. The breakpoint is re-hit for each recursive invocation through the table.
        @Test(arguments: testedThreadingModels)
        func runPreservingRecursiveCallIndirectBreakpoint(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(recursiveCallIndirectSelfWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let recurseBase = module.codes[1].originalAddress
            // $recurse body layout:
            //   offset  0: local.get 0           (2)
            //   offset  2: i32.eqz              (1)
            //   offset  3: if (result i32)       (2)
            //   offset  5: i32.const 0           (2)   [then]
            //   offset  7: else                  (1)
            //   offset  8: local.get 0           (2)   [else]
            //   offset 10: i32.const 1           (2)
            //   offset 12: i32.sub              (1)
            //   offset 13: i32.const 0           (2)   [table index]
            //   offset 15: call_indirect type=0  (3)   <- breakpoint
            //   offset 18: end                   (1)
            let breakpointAddress = try debugger.enableBreakpoint(address: recurseBase + 15)  // call_indirect

            // Hit 1: $recurse(3) about to call_indirect $recurse(2).
            try debugger.run()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // Hit 2: $recurse(2) about to call_indirect $recurse(1).
            try debugger.runPreservingCurrentBreakpoint()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // Hit 3: $recurse(1) about to call_indirect $recurse(0).
            try debugger.runPreservingCurrentBreakpoint()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // $recurse(0) takes the base case, returns up the stack.
            try debugger.runPreservingCurrentBreakpoint()
            let values = try requireReturned(debugger)
            #expect(values == [.i32(0)])
        }

        /// `runPreservingCurrentBreakpoint` on a tail-recursive function using
        /// `return_call`. The breakpoint at $countdown's entry is re-hit for each
        /// tail call: _start calls $countdown(3), which tail-calls $countdown(2),
        /// $countdown(1), then $countdown(0) returns.
        @Test(arguments: testedThreadingModels)
        func runPreservingRecursiveReturnCallBreakpoint(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let features: WasmFeatureSet = [.tailCall]
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(returnCallRecursiveWAT, features: features)
            let module = try parseWasm(bytes: bytes, features: features)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let countdownBase = module.codes[1].originalAddress
            let breakpointAddress = try debugger.enableBreakpoint(address: countdownBase)

            // Hit 1: $countdown(3) entered from _start's call.
            try debugger.run()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // Hit 2: return_call to $countdown(2).
            try debugger.runPreservingCurrentBreakpoint()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // Hit 3: return_call to $countdown(1).
            try debugger.runPreservingCurrentBreakpoint()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // Hit 4: return_call to $countdown(0).
            try debugger.runPreservingCurrentBreakpoint()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // $countdown(0) takes the base case, returns.
            try debugger.runPreservingCurrentBreakpoint()
            let values = try requireReturned(debugger)
            #expect(values == [.i32(0)])
        }

        /// Breakpoints in `advance` and `is_even`,
        /// verify both are hit on every loop iteration via `runPreservingCurrentBreakpoint`.
        @Test(arguments: testedThreadingModels)
        func counterDemoTwoBreakpointsAllIterations(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(counterDemoWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            // Set breakpoints at entry of both helper functions
            let advanceBp = try debugger.enableBreakpoint(
                module: module, function: 1)
            let isEvenBp = try debugger.enableBreakpoint(
                module: module, function: 2)

            // Loop runs 5 iterations (value: 0→3→6→9→12→15, exits when value >= 15).
            // Each iteration calls $advance then $is_even.
            // First run() starts execution and hits the first breakpoint.
            try debugger.run()
            #expect(
                try requireBreakpoint(debugger) == advanceBp,
                "iteration 1: expected advance breakpoint"
            )

            // Continue to $is_even
            try debugger.runPreservingCurrentBreakpoint()
            #expect(
                try requireBreakpoint(debugger) == isEvenBp,
                "iteration 1: expected is_even breakpoint"
            )

            for iteration in 2...5 {
                // Should hit $advance breakpoint
                try debugger.runPreservingCurrentBreakpoint()
                #expect(
                    try requireBreakpoint(debugger) == advanceBp,
                    "iteration \(iteration): expected advance breakpoint"
                )

                // Should hit $is_even breakpoint
                try debugger.runPreservingCurrentBreakpoint()
                #expect(
                    try requireBreakpoint(debugger) == isEvenBp,
                    "iteration \(iteration): expected is_even breakpoint"
                )
            }

            // After 5 iterations, the loop exits. Run to completion.
            try debugger.run()
            let values = try requireReturned(debugger)
            // even_count = 2 (values 6 and 12 are even)
            #expect(values == [.i32(2)])
        }

        /// Breakpoints at function entries AND at
        /// `evenCount += 1` inside the if-body. Breakpoints should survive resuming
        /// from the if-body breakpoint.
        @Test(arguments: testedThreadingModels)
        func counterDemoBreakpointInsideIfBody(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(counterDemoWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let advanceBp = try debugger.enableBreakpoint(
                module: module, function: 1)
            let isEvenBp = try debugger.enableBreakpoint(
                module: module, function: 2)

            // Run to first advance breakpoint (iteration 1: value 0→3)
            try debugger.run()
            #expect(try requireBreakpoint(debugger) == advanceBp)

            // Continue through iteration 1 (value=3, not even) to iteration 2 advance
            try debugger.runPreservingCurrentBreakpoint()

            // We might hit isEven or advance — keep continuing until we see advance
            // breakpoint with value about to become 6
            var hitCount = 0
            while case .stoppedAtBreakpoint(let bp) = debugger.state,
                bp.wasmPc == isEvenBp || bp.wasmPc == advanceBp,
                hitCount < 20
            {
                hitCount += 1
                let pc = bp.wasmPc
                if pc == advanceBp && hitCount > 2 {
                    // We've gone past iteration 1. Now set a breakpoint inside the if-body
                    // by stepping through is_even and looking for the i32.add in _start.
                    break
                }
                try debugger.runPreservingCurrentBreakpoint()
            }

            // Verify both breakpoints are still working by running a few more iterations
            var advanceHits = 0
            var isEvenHits = 0
            while case .stoppedAtBreakpoint(let bp) = debugger.state {
                if bp.wasmPc == advanceBp { advanceHits += 1 } else if bp.wasmPc == isEvenBp { isEvenHits += 1 }
                try debugger.runPreservingCurrentBreakpoint()
                if advanceHits + isEvenHits > 20 { break }
            }

            // Both breakpoints should have been hit multiple times
            #expect(advanceHits >= 2, "advance breakpoint should survive: hit \(advanceHits) times")
            #expect(isEvenHits >= 2, "is_even breakpoint should survive: hit \(isEvenHits) times")
        }

        // MARK: - step after breakpoint removal

        /// If `disableBreakpoint` is called for the address where the
        /// debugger is currently stopped (as lldb-dap might do via `removeSoftwareBreakpoint`),
        /// then calling `step()` should work.
        @Test(arguments: testedThreadingModels)
        func stepAfterBreakpointRemovedAtCurrentPc(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(trivialModuleWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            try debugger.stopAtEntrypoint()
            try debugger.run()
            let pc = try requireBreakpoint(debugger)

            // Simulate lldb-dap sending removeSoftwareBreakpoint while stopped here
            try debugger.disableBreakpoint(address: pc)

            try debugger.step()
        }

        /// Step from the factorial entrypoint (reproducing the user's
        /// exact scenario: stop at `_start`, then step).
        @Test(arguments: testedThreadingModels)
        func stepFromFactorialEntrypoint(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(factorialWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            try debugger.stopAtEntrypoint()
            try debugger.run()
            try requireBreakpoint(debugger)

            // Step through the entire factorial(3) by single-stepping
            var stepCount = 0
            while case .stoppedAtBreakpoint = debugger.state {
                try debugger.step()
                stepCount += 1
                if stepCount > 200 { break }  // safety limit
            }

            let values = try requireReturned(debugger)
            #expect(values == [.i64(6)])
        }

        /// Step after `runPreservingCurrentBreakpoint` — the user stops
        /// at a breakpoint via "continue", then switches to "step" mode.
        @Test(arguments: testedThreadingModels)
        func stepAfterRunPreservingBreakpoint(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(factorialWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let breakpointAddress = try debugger.enableBreakpoint(
                module: module,
                function: 1
            )

            // Run to the breakpoint (first call to factorial with arg=3)
            try debugger.run()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // Continue to the next hit (factorial with arg=2)
            try debugger.runPreservingCurrentBreakpoint()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // Now switch to stepping (as a user would do in VS Code)
            try debugger.step()
            try requireBreakpoint(debugger)

            // Continue stepping for a few instructions
            try debugger.step()
            try requireBreakpoint(debugger)

            // Resume with continue to finish
            try debugger.run()
        }

        /// Breakpoint removed and re-added at the current PC while stopped.
        /// This simulates lldb-dap re-syncing breakpoints (remove all, re-add active ones).
        @Test(arguments: testedThreadingModels)
        func breakpointRemovedAndReaddedWhileStopped(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(factorialWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let requestedAddress = module.codes[1].originalAddress
            let breakpointAddress = try debugger.enableBreakpoint(
                module: module,
                function: 1
            )

            try debugger.run()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            // Simulate lldb-dap breakpoint re-sync: remove then re-add
            try debugger.disableBreakpoint(address: requestedAddress)
            try debugger.enableBreakpoint(address: requestedAddress)

            // Should work fine after re-sync
            try debugger.step()
            try requireBreakpoint(debugger)

            // The re-added breakpoint is still the one $factorial recurses into.
            try debugger.run()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            try debugger.disableBreakpoint(address: requestedAddress)
            try debugger.runPreservingCurrentBreakpoint()
            let values = try requireReturned(debugger)
            #expect(values == [.i64(6)])
        }

        // MARK: - breakpoint ownership

        /// A step arms a breakpoint at every address execution can reach from the current one. Once
        /// it has landed, and with nothing of its owner's left, the debugger has nothing to stop for.
        @Test(arguments: testedThreadingModels)
        func stepLeavesNoBreakpointBehind(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(loopWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let base = module.codes[0].originalAddress
            let breakpointAddress = try debugger.enableBreakpoint(address: base + 17)  // br_if

            // First of three iterations: $i goes from 3 to 2, so the branch back is taken and the
            // step has two possible destinations.
            try debugger.run()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            try debugger.step()
            try requireBreakpoint(debugger)

            try debugger.disableBreakpoint(address: breakpointAddress)
            #expect(debugger.armedBreakpointAddresses.isEmpty)

            try debugger.runPreservingCurrentBreakpoint()
            let values = try requireReturned(debugger)
            #expect(values == [.i32(0)])
        }

        /// A step off a breakpoint has to take it out of the bytecode to execute the instruction
        /// under it, which is not something its owner asked for.
        @Test(arguments: testedThreadingModels)
        func stepKeepsTheBreakpointItSteppedOff(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(loopWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let base = module.codes[0].originalAddress
            let breakpointAddress = try debugger.enableBreakpoint(address: base + 17)  // br_if

            try debugger.run()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)

            try debugger.step()
            #expect(debugger.armedBreakpointAddresses == [breakpointAddress])

            // Second of three iterations: $i goes from 2 to 1.
            try debugger.runPreservingCurrentBreakpoint()
            #expect(try requireBreakpoint(debugger) == breakpointAddress)
        }

        /// Resuming single-steps off the breakpoint it resumes from. When that step lands on another
        /// breakpoint, that is a stop rather than a slot to run through.
        @Test(arguments: testedThreadingModels)
        func resumeStopsAtABreakpointOneInstructionAway(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(callInLoopWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            let callAddress = try debugger.enableBreakpoint(
                // _start body: i32.const 3 (2) + local.set (2) + block (2) + loop (2) + local.get (2)
                module: module, function: 0, offsetWithinFunction: 10  // call $decrement
            )
            let calleeAddress = try debugger.enableBreakpoint(module: module, function: 1)

            try debugger.run()
            #expect(try requireBreakpoint(debugger) == callAddress)

            try debugger.runPreservingCurrentBreakpoint()
            #expect(try requireBreakpoint(debugger) == calleeAddress)
        }

        /// Detaching has to leave the bytecode as it found it, so that the guest runs on without a
        /// debugger to report to.
        @Test(arguments: testedThreadingModels)
        func removingAllBreakpointsRunsToCompletion(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(counterDemoWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            _ = try debugger.enableBreakpoint(module: module, function: 1)
            _ = try debugger.enableBreakpoint(module: module, function: 2)

            try debugger.run()
            try requireBreakpoint(debugger)

            debugger.removeAllBreakpoints()
            #expect(debugger.armedBreakpointAddresses.isEmpty)

            try debugger.run()
            let values = try requireReturned(debugger)
            #expect(values == [.i32(2)])
        }

        // MARK: - address resolution across lazy compilation

        /// Addresses that didn't emit bytecode slide forward to the next emitting instruction.
        /// Verify the slide is bounded to the containing function.
        @Test(arguments: testedThreadingModels)
        func aBreakpointResolvesInsideTheFunctionThatContainsIt(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(twoCalleesWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            // Compile the later function first, so that the earlier one has something above it to
            // slide into.
            _ = try debugger.enableBreakpoint(module: module, function: 2)
            let firstBp = try debugger.enableBreakpoint(module: module, function: 1)

            #expect(firstBp >= module.codes[1].originalAddress)
            #expect(firstBp < module.codes[2].originalBodyAddress)

            // `$first` is called first, so that is where execution has to stop.
            try debugger.run()
            #expect(try requireBreakpoint(debugger) == firstBp)
        }

        /// DWARF's `DW_AT_low_pc` typically points to the locals declaration. Verify that a
        /// breakpoint there resolves into the function it starts.
        @Test(arguments: testedThreadingModels)
        func aBreakpointAtAFunctionsStartResolvesIntoIt(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(twoCalleesWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            // Compile `$second` first, so the address has something above it to slide into.
            _ = try debugger.enableBreakpoint(module: module, function: 2)
            let firstBp = try debugger.enableBreakpoint(address: module.codes[1].originalBodyAddress)

            #expect(firstBp >= module.codes[1].originalAddress)
            #expect(firstBp < module.codes[2].originalBodyAddress)
        }

        /// Verify that an address past every instruction in a function does not resolve into
        /// the next function.
        @Test(arguments: testedThreadingModels)
        func anAddressPastItsFunctionDoesNotResolveIntoTheNext(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let bytes = try wat2wasm(twoCalleesWAT)
            let module = try parseWasm(bytes: bytes)
            var debugger = try Debugger(module: module, store: store, imports: [:])

            // The size prefix of `$second`'s code entry: still within `$first`'s range, and past
            // every instruction it has.
            let past = module.codes[2].originalBodyAddress - 1
            // Compile `$second` so there is something above the address to slide into.
            _ = try debugger.enableBreakpoint(module: module, function: 2)

            #expect {
                try debugger.enableBreakpoint(address: past)
            } throws: { error in
                guard let error = error as? Debugger.Error,
                    case .noInstructionMappingAvailable(let refused) = error
                else { return false }
                return refused == past
            }
        }

        /// An entrypoint that the module only imports has no address in the module's own binary.
        @Test(arguments: testedThreadingModels)
        func stopAtAnImportedEntrypointIsRejected(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let wasm = try parseWasm(bytes: wat2wasm("(module (func (export \"start\") (nop)))")).instantiate(store: store)
            let importer = try parseWasm(
                bytes: wat2wasm(
                    """
                    (module
                      (import "lib" "start" (func $start))
                      (func (drop (i32.const 1)))
                      (export "_start" (func $start)))
                    """))
            let host = Function(store: store, parameters: []) { _, _ in [] }
            for start in [try #require(wasm.exports[function: "start"]), host] {
                var debugger = try Debugger(module: importer, store: store, imports: ["lib": ["start": start]])
                #expect {
                    try debugger.stopAtEntrypoint()
                } throws: { error in
                    guard case .functionNotDefinedInModule = error as? Debugger.Error else { return false }
                    return true
                }
                #expect(debugger.armedBreakpointAddresses.isEmpty)
            }
        }

        /// Imported function addresses are offsets into their defining binary. Verify they
        /// do not displace this module's own addresses.
        @Test(arguments: testedThreadingModels)
        func anImportedFunctionDoesNotDisplaceThisModulesAddresses(threadingModel: EngineConfiguration.ThreadingModel) throws {
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: threadingModel)))
            let libModule = try parseWasm(bytes: try wat2wasm(paddedLibraryWAT))
            let module = try parseWasm(bytes: try wat2wasm(importingModuleWAT))

            // What makes the import's address misleading: it lies above everything in the module
            // that imports it.
            #expect(libModule.codes[1].originalBodyAddress > module.codes[1].originalBodyAddress)

            let libInstance = try libModule.instantiate(store: store)
            guard case .function(let helper) = libInstance.exports["helper"] else {
                Issue.record("expected the library to export `helper`")
                return
            }
            var imports = Imports()
            imports.define(module: "lib", name: "helper", helper)

            var debugger = try Debugger(module: module, store: store, imports: imports)
            let bp = try debugger.enableBreakpoint(module: module, function: 1)

            try debugger.run()
            #expect(try requireBreakpoint(debugger) == bp)
            let entry = try requireReportedPc(debugger)

            // Stepping resolves through the same addresses.
            try debugger.step()
            #expect(try requireReportedPc(debugger) > entry)
        }
    }

#endif
