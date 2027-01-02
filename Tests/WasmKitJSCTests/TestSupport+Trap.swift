#if canImport(JavaScriptCore)

    import Testing

    // Not @testable: reading `kind` here checks that it is public.
    import WasmKitJSC

    extension TestSupport {
        @discardableResult
        static func expectTrap<R>(
            _ kind: JSCTrap.Kind, sourceLocation: SourceLocation = #_sourceLocation, _ body: () throws -> R
        ) -> JSCTrap? {
            guard let trap = #expect(throws: JSCTrap.self, sourceLocation: sourceLocation, performing: body) else {
                return nil
            }
            #expect(trap.kind == kind, sourceLocation: sourceLocation)
            return trap
        }
    }

#endif
