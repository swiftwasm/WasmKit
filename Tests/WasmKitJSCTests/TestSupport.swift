#if canImport(JavaScriptCore)

    import JavaScriptCore
    import WAT

    @testable import WasmKitJSC

    enum TestSupport {
        static func wasm(_ wat: String) throws -> [UInt8] {
            try wat2wasm(wat, features: .all)
        }

        static let boundaryValues: [[Value]] = [
            [.i32(0x8000_0000), .i64(0), .f32((-0.0 as Float).bitPattern), .f64(Double.infinity.bitPattern)],
            [.i32(0xFFFF_FFFF), .i64(.max), .f32((-Float.infinity).bitPattern), .f64((-0.0 as Double).bitPattern)],
            [.i32(0x7FFF_FFFF), .i64(0x8000_0000_0000_0001), .f32((-1.5 as Float).bitPattern), .f64((0.1).bitPattern)],
        ]

        static func exception(raisedBy script: String, in engine: JSCEngine) -> JSValueRef? {
            let source = JSStringCreateWithUTF8CString(script)
            defer { JSStringRelease(source) }
            var exception: JSValueRef?
            JSEvaluateScript(engine.context, source, nil, nil, 0, &exception)
            return exception
        }

        static func number(of script: String, in engine: JSCEngine) -> Double {
            let source = JSStringCreateWithUTF8CString(script)
            defer { JSStringRelease(source) }
            let value = JSEvaluateScript(engine.context, source, nil, nil, 0, nil)
            return value.map { JSValueToNumber(engine.context, $0, nil) } ?? .nan
        }
    }

#endif
