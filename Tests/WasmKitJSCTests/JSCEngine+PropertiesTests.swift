#if canImport(JavaScriptCore)

    import JavaScriptCore
    import Testing

    @testable import WasmKitJSC

    @Suite
    struct JSCEnginePropertiesTests {

        @Test
        func ownProtoProperty() throws {
            let engine = try JSCEngine()
            let object = try engine.makeObject()
            try engine.setProperty(named: "__proto__", of: object, to: JSValueMakeNumber(engine.context, 7))
            #expect(JSValueToNumber(engine.context, try engine.property(named: "__proto__", of: object), nil) == 7)
        }

        @Test
        func emptyStringText() throws {
            let key = try JSCEngine.makeKey("")
            defer { JSStringRelease(key) }
            #expect(JSCEngine.text(of: key) == "")
        }

        @Test
        func missingEmptyName() throws {
            let engine = try JSCEngine()
            let object = try engine.makeObject()
            let error = #expect(throws: JSCError.self) { try engine.property(named: "", of: object) }
            #expect(error?.message == "no property ''")
        }
    }

#endif
