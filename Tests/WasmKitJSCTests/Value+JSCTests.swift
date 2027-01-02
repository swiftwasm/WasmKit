#if canImport(JavaScriptCore)

    import Testing

    @testable import WasmKitJSC

    @Suite
    struct ValueJSCTests {

        #if _pointerBitWidth(_64)
            @Test
            func numbersNeedNoProtection() {
                #expect(!Value.i32(1).needsProtection)
                #expect(!Value.f32(1).needsProtection)
                #expect(!Value.f64(1).needsProtection)
            }
        #endif

        @Test
        func othersNeedProtection() {
            #expect(Value.i64(1).needsProtection)
            #expect(Value.v128(V128(bytes: [UInt8](repeating: 0, count: V128.byteCount))).needsProtection)
            #expect(Value.ref(.function(nil)).needsProtection)
        }
    }

#endif
