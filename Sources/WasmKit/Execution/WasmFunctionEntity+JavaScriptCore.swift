#if JavaScriptCoreBackend && canImport(JavaScriptCore)

    import WasmKitJSC
    import WasmTypes

    extension EntityHandle<WasmFunctionEntity> {
        func invokeThroughJavaScriptCore(funcType: FunctionType, arguments: [Value]) throws -> [Value] {
            guard let state = instance.withValue({ $0.javaScriptCoreState }) else {
                throw WasmKitError("this instance has no JavaScriptCore state")
            }
            guard let name = state.exportName(forFunction: index) else {
                throw WasmKitError(
                    "the JavaScriptCore backend reaches functions through their exports, and "
                        + "function \(index) is not exported"
                )
            }
            return try JavaScriptCoreState.translatingErrors {
                try state.instance.invoke(name, arguments, results: funcType.results)
            }
        }
    }

#endif
