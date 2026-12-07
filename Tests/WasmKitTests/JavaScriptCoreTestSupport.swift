#if JavaScriptCoreBackend && canImport(JavaScriptCore)

    import WasmKit

    func makeJavaScriptCoreStore() -> Store {
        Store(engine: Engine(configuration: EngineConfiguration(executionBackend: .javaScriptCore)))
    }

    func instantiateJSC(_ wat: String) throws -> Instance {
        try instantiateWat(wat, in: makeJavaScriptCoreStore())
    }

#endif
