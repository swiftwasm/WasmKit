#if canImport(JavaScriptCore)

    import JavaScriptCore
    import Testing

    @testable import WasmKitJSC

    @Suite
    struct JSCEngineValuesTests {

        @Test
        func encodedValuesInOrder() throws {
            let engine = try JSCEngine()
            let values: [Value] = [.i32(0xFFFF_FFFF), .f32(Float(1.5).bitPattern), .f64(Double(2.5).bitPattern)]
            let numbers = try engine.withEncoded(values) { buffer in
                buffer.map { JSValueToNumber(engine.context, $0, nil) }
            }
            #expect(numbers == [-1, 1.5, 2.5])
        }

        @Test(arguments: [0, 1, 200])
        func encodedCount(_ count: Int) throws {
            let engine = try JSCEngine()
            let numbers = try engine.withEncoded((0..<count).map { .i32(UInt32($0)) }) { buffer in
                buffer.map { JSValueToNumber(engine.context, $0, nil) }
            }
            #expect(numbers == (0..<count).map(Double.init))
        }

        @Test
        func bigIntArgument() throws {
            let engine = try JSCEngine()
            let decoded = try engine.withEncoded([.i32(1), .i64(.max)]) { buffer in
                Result { try engine.decode(try #require(buffer[1]), as: .i64) }
            }.get()
            #expect(decoded == .i64(.max))
        }

        @Test
        func unencodableValueRefused() throws {
            let engine = try JSCEngine()
            var called = false
            let error = #expect(throws: JSCError.self) {
                try engine.withEncoded([.i64(1), .ref(.function(nil))]) { _ in called = true }
            }
            #expect(error?.message.hasPrefix("cannot pass ") == true)
            #expect(!called)
        }
    }

#endif
