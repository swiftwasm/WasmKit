#if JavaScriptCoreBackend && canImport(JavaScriptCore)

    import Foundation
    import Testing
    import WAT
    import WasmParser

    @testable import WasmKit

    @Suite
    struct JavaScriptCoreTrapTests {

        static var patchedJavaScriptCore: Bool {
            ProcessInfo.processInfo.environment["WASMKIT_PATCHED_JSC"] != nil
        }

        private func expectTrap(
            _ wat: String,
            _ expected: TrapReason,
            invoking name: String = "run",
            _ arguments: [Value] = [],
            features: WasmFeatureSet = .default,
            sourceLocation: SourceLocation = #_sourceLocation
        ) throws {
            let engine = Engine(
                configuration: EngineConfiguration(
                    features: features, executionBackend: .javaScriptCore))
            let store = Store(engine: engine)
            let module = try parseWasm(bytes: wat2wasm(wat, features: features), engine: engine, features: features)
            let instance = try module.instantiate(store: store)
            let function = try #require(
                instance.exports[function: name], sourceLocation: sourceLocation)
            do {
                _ = try function(arguments)
                Issue.record(
                    "expected a trap (\(expected)), but the call returned",
                    sourceLocation: sourceLocation)
            } catch let trap as Trap {
                #expect(trap.reason.description == expected.description, sourceLocation: sourceLocation)
            }
        }

        private static let functionReferences: WasmFeatureSet = WasmFeatureSet.default.union(.functionReferences)
        private static let threads: WasmFeatureSet = WasmFeatureSet.default.union(.threads)

        @Test
        func unalignedAtomicAccessTraps() throws {
            let module = """
                (module
                  (memory 1)
                  (func (export "load") (result i32) (i32.atomic.load (i32.const 1)))
                  (func (export "store") (i32.atomic.store (i32.const 1) (i32.const 0)))
                )
                """
            for name in ["load", "store"] {
                try expectTrap(module, .unalignedAtomic, invoking: name, features: Self.threads)
            }
        }

        @Test
        func throwingNullExceptionReferenceTraps() throws {
            try expectTrap(
                """
                (module
                  (func (export "run") (throw_ref (ref.null exn))))
                """, .nullReference)
        }

        @Test
        func unreachableTraps() throws {
            try expectTrap(
                """
                (module (func (export "run") (unreachable)))
                """, .unreachable)
        }

        @Test
        func everyMemoryAccessOutOfBoundsTraps() throws {
            let module = """
                (module
                  (memory 1)
                  (data $d "abcd")
                  (func (export "load") (result i32) (i32.load (i32.const 0x7fff0000)))
                  (func (export "store") (i32.store (i32.const 0x7fff0000) (i32.const 1)))
                  (func (export "fill") (memory.fill (i32.const 65530) (i32.const 0) (i32.const 100)))
                  (func (export "copy") (memory.copy (i32.const 65530) (i32.const 0) (i32.const 100)))
                  (func (export "init") (memory.init $d (i32.const 65530) (i32.const 0) (i32.const 100)))
                )
                """
            for name in ["load", "store", "fill", "copy", "init"] {
                try expectTrap(module, .memoryOutOfBounds, invoking: name)
            }
        }

        @Test
        func dividingByZeroTraps() throws {
            let module = """
                (module
                  (func (export "div") (result i32) (i32.div_s (i32.const 1) (i32.const 0)))
                  (func (export "rem") (result i32) (i32.rem_s (i32.const 1) (i32.const 0)))
                  (func (export "div64") (result i64) (i64.div_u (i64.const 1) (i64.const 0)))
                )
                """
            for name in ["div", "rem", "div64"] {
                try expectTrap(module, .integerDividedByZero, invoking: name)
            }
        }

        @Test
        func dividingMostNegativeIntegerByMinusOneTraps() throws {
            try expectTrap(
                """
                (module
                  (func (export "run") (result i32)
                    (i32.div_s (i32.const 0x80000000) (i32.const -1))))
                """, .integerOverflow)
        }

        private typealias Truncation = (
            op: String, result: String, operand: String, aboveMax: String, belowMin: String
        )

        private static let truncations: [Truncation] = [
            ("i32.trunc_f32_s", "i32", "f32", "1e30", "-1e30"),
            ("i32.trunc_f32_u", "i32", "f32", "1e30", "-1.0"),
            ("i32.trunc_f64_s", "i32", "f64", "1e300", "-1e300"),
            ("i32.trunc_f64_u", "i32", "f64", "1e300", "-1.0"),
            ("i64.trunc_f32_s", "i64", "f32", "1e30", "-1e30"),
            ("i64.trunc_f32_u", "i64", "f32", "1e30", "-1.0"),
            ("i64.trunc_f64_s", "i64", "f64", "1e300", "-1e300"),
            ("i64.trunc_f64_u", "i64", "f64", "1e300", "-1.0"),
        ]

        @Test
        func truncatingOutOfRangeFloatTraps() throws {
            try withKnownIssue("JavaScriptCore reports this as an out-of-bounds truncation") {
                for t in Self.truncations {
                    let module = """
                        (module
                          (func (export "over") (result \(t.result)) (\(t.op) (\(t.operand).const \(t.aboveMax))))
                          (func (export "under") (result \(t.result)) (\(t.op) (\(t.operand).const \(t.belowMin)))))
                        """
                    try expectTrap(module, .integerOverflow, invoking: "over")
                    try expectTrap(module, .integerOverflow, invoking: "under")
                }
            } when: {
                !Self.patchedJavaScriptCore
            }
        }

        @Test
        func truncatingNaNTraps() throws {
            try withKnownIssue("JavaScriptCore reports this as an out-of-bounds truncation") {
                for t in Self.truncations {
                    try expectTrap(
                        """
                        (module
                          (func (export "run") (result \(t.result)) (\(t.op) (\(t.operand).const nan))))
                        """, .invalidConversionToInteger)
                }
            } when: {
                !Self.patchedJavaScriptCore
            }
        }

        @Test
        func everyTableAccessOutOfBoundsTraps() throws {
            let module = """
                (module
                  (type $ret (func (result i32)))
                  (func $one (result i32) (i32.const 1))
                  (table $t 2 funcref)
                  (elem $e func $one)
                  (func (export "get") (drop (table.get $t (i32.const 5))))
                  (func (export "set") (table.set $t (i32.const 5) (ref.null func)))
                  (func (export "fill") (table.fill $t (i32.const 1) (ref.null func) (i32.const 5)))
                  (func (export "copy") (table.copy $t $t (i32.const 0) (i32.const 0) (i32.const 5)))
                  (func (export "init") (table.init $t $e (i32.const 0) (i32.const 0) (i32.const 5)))
                  (func (export "call") (result i32) (call_indirect $t (type $ret) (i32.const 9)))
                )
                """
            for name in ["get", "set", "fill", "copy", "init", "call"] {
                try expectTrap(module, .tableOutOfBounds(-1), invoking: name)
            }
        }

        @Test
        func callingThroughNullTableEntryTraps() throws {
            try withKnownIssue("JavaScriptCore reports a null entry as a signature mismatch") {
                try expectTrap(
                    """
                    (module
                      (type $ret (func (result i32)))
                      (table $t 2 funcref)
                      (func (export "run") (result i32) (call_indirect $t (type $ret) (i32.const 1))))
                    """, .indirectCallToNull(-1))
            } when: {
                !Self.patchedJavaScriptCore
            }
        }

        @Test
        func callingThroughMismatchedSignatureTraps() throws {
            let empty = FunctionType(parameters: [], results: [])
            try expectTrap(
                """
                (module
                  (type $ret (func (result i32)))
                  (func $void)
                  (table $t 1 funcref)
                  (elem (i32.const 0) $void)
                  (func (export "run") (result i32) (call_indirect $t (type $ret) (i32.const 0))))
                """, .typeMismatchCall(actual: empty, expected: empty))
        }

        @Test
        func exhaustingStackTraps() throws {
            try expectTrap(
                """
                (module
                  (func $recurse (result i32) (i32.add (call $recurse) (i32.const 1)))
                  (func (export "run") (result i32) (call $recurse)))
                """, .callStackExhausted)
        }

        @Test
        func assertingNullReferenceIsNonNullTraps() throws {
            try expectTrap(
                """
                (module
                  (type $f (func))
                  (func (export "run") (drop (ref.as_non_null (ref.null $f)))))
                """, .nullReference, features: Self.functionReferences)
        }

        @Test
        func callingNullFunctionReferenceTraps() throws {
            try expectTrap(
                """
                (module
                  (type $f (func))
                  (func (export "run") (call_ref $f (ref.null $f))))
                """, .nullFunctionReference, features: Self.functionReferences)
        }

        @Test(.enabled(if: !patchedJavaScriptCore))
        func unmappedConditionKeepsItsText() throws {
            try expectTrap(
                """
                (module
                  (func (export "run") (result i32) (i32.trunc_f32_s (f32.const nan))))
                """, .message(.init("Out of bounds Trunc operation")))
        }

        @Test
        func startFunctionTrapIsReportedAsTrap() throws {
            #expect {
                _ = try instantiateWat(
                    "(module (func $main (unreachable)) (start $main))",
                    in: makeJavaScriptCoreStore())
            } throws: { error in
                (error as? Trap)?.reason.description == TrapReason.unreachable.description
            }
        }
    }

#endif
