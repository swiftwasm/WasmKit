#if canImport(JavaScriptCore)

    import JavaScriptCore
    import Testing
    import WasmTypes

    @testable import WasmKitJSC

    @Suite
    struct JSCTrapTests {

        /// ```wat
        /// (module
        ///   (type $a (array (mut i32)))
        ///   (tag $t)
        ///   (func $recurse (result i32) (i32.add (call $recurse) (i32.const 1)))
        ///   (func (export "unreachable") (unreachable))
        ///   (func (export "divZero") (result i32) (i32.div_s (i32.const 1) (i32.const 0)))
        ///   (func (export "stackOverflow") (result i32) (call $recurse))
        ///   (func (export "throwTag") (throw $t))
        ///   (func (export "badAllocation") (drop (array.new_default $a (i32.const -1))))
        ///   (func (export "noTrap") (result i32) (i32.const 1)))
        /// ```
        private static let trapModule: [UInt8] = [
            0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x0B, 0x03, 0x5E,
            0x7F, 0x01, 0x60, 0x00, 0x00, 0x60, 0x00, 0x01, 0x7F, 0x03, 0x08, 0x07,
            0x02, 0x01, 0x02, 0x02, 0x01, 0x01, 0x02, 0x0D, 0x03, 0x01, 0x00, 0x01,
            0x07, 0x4D, 0x06, 0x0B, 0x75, 0x6E, 0x72, 0x65, 0x61, 0x63, 0x68, 0x61,
            0x62, 0x6C, 0x65, 0x00, 0x01, 0x07, 0x64, 0x69, 0x76, 0x5A, 0x65, 0x72,
            0x6F, 0x00, 0x02, 0x0D, 0x73, 0x74, 0x61, 0x63, 0x6B, 0x4F, 0x76, 0x65,
            0x72, 0x66, 0x6C, 0x6F, 0x77, 0x00, 0x03, 0x08, 0x74, 0x68, 0x72, 0x6F,
            0x77, 0x54, 0x61, 0x67, 0x00, 0x04, 0x0D, 0x62, 0x61, 0x64, 0x41, 0x6C,
            0x6C, 0x6F, 0x63, 0x61, 0x74, 0x69, 0x6F, 0x6E, 0x00, 0x05, 0x06, 0x6E,
            0x6F, 0x54, 0x72, 0x61, 0x70, 0x00, 0x06, 0x0A, 0x2D, 0x07, 0x07, 0x00,
            0x10, 0x00, 0x41, 0x01, 0x6A, 0x0B, 0x03, 0x00, 0x00, 0x0B, 0x07, 0x00,
            0x41, 0x01, 0x41, 0x00, 0x6D, 0x0B, 0x04, 0x00, 0x10, 0x00, 0x0B, 0x04,
            0x00, 0x08, 0x00, 0x0B, 0x08, 0x00, 0x41, 0x7F, 0xFB, 0x07, 0x00, 0x1A,
            0x0B, 0x04, 0x00, 0x41, 0x01, 0x0B,
        ]

        private func errorFromCalling(_ name: String, results: [ValueType] = []) throws -> (any Error)? {
            let engine = try JSCEngine(group: JSCContextGroup())
            let module = try engine.compile(wasm: ArraySlice(Self.trapModule))
            let instance = try module.instantiate()
            // An `#expect(throws:)` closure cannot capture the `~Copyable` `JSCInstance`.
            do {
                _ = try instance.invoke(name, [], results: results)
                return nil
            } catch {
                return error
            }
        }

        @Test
        func guestTrapArrivesAsJSCTrap() throws {
            #expect(try errorFromCalling("unreachable") as? JSCTrap == .unreachable)
            #expect(try errorFromCalling("divZero", results: [.i32]) as? JSCTrap == .divisionByZero)
        }

        @Test
        func stackExhaustionArrivesAsJSCTrap() throws {
            #expect(try errorFromCalling("stackOverflow", results: [.i32]) as? JSCTrap == .stackOverflow)
        }

        @Test
        func unrecognizedConditionKeepsItsText() throws {
            #expect(
                try errorFromCalling("badAllocation") as? JSCTrap
                    == .other("Failed to allocate new array"))
        }

        @Test
        func guestExceptionIsNotTrap() throws {
            let error = try errorFromCalling("throwTag")
            #expect(error is JSCError)
            #expect(!(error is JSCTrap))
        }

        @Test
        func callThatDoesNotTrapReportsNothing() throws {
            #expect(try errorFromCalling("noTrap", results: [.i32]) == nil)
        }

        @Test
        func unrelatedRangeErrorIsNotStackOverflow() throws {
            let engine = try JSCEngine(group: JSCContextGroup())
            #expect(engine.trap(from: try raise("new RangeError('array too long')", in: engine)) == nil)
            #expect(
                engine.trap(from: try raise("new RangeError()", in: engine)) == nil,
                "an empty message must not pass the stack-exhaustion prefix test")
        }

        private func raise(_ expression: String, in engine: JSCEngine) throws -> JSValueRef {
            let script = JSStringCreateWithUTF8CString("throw \(expression);")
            defer { JSStringRelease(script) }
            var exception: JSValueRef?
            JSEvaluateScript(engine.context, script, nil, nil, 0, &exception)
            return try #require(exception)
        }
    }

#endif
