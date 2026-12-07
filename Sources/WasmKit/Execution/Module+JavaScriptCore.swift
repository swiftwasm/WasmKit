#if JavaScriptCoreBackend && canImport(JavaScriptCore)

    import WasmKitJSC
    import WasmParser

    extension Module {
        /// Compiles and instantiates this module in a new JavaScriptCore context of the store's
        /// group.
        ///
        /// - Parameter initializeSegments: Writes WasmKit's side of the active segments.
        func makeJavaScriptCoreState(
            instance: InternalInstance, store: Store,
            initializeSegments: () throws -> Void
        ) throws -> JavaScriptCoreState {
            guard let bytes = sourceBytes else {
                throw WasmKitError("this module has no binary for the JavaScriptCore backend")
            }
            try refuseEntitiesNotSharedYet()
            return try JavaScriptCoreState.translatingErrors {
                let engine = try JSCEngine(group: store.javaScriptCoreContextGroup)
                let module = try engine.compile(wasm: bytes)
                try initializeSegments()
                let jscInstance = try module.instantiate()
                var names: [FunctionIndex: String] = [:]
                for export in exports {
                    // Any export name of a function calls it.
                    if case .function(let index) = export.descriptor, names[index] == nil {
                        names[index] = export.name
                    }
                }
                return JavaScriptCoreState(instance: jscInstance, exportedFunctionNames: names)
            }
        }

        private func refuseEntitiesNotSharedYet() throws(WasmKitError) {
            guard tagTypes.isEmpty else {
                throw WasmKitError("the JavaScriptCore backend does not support tags yet")
            }
            if let importEntry = imports.first {
                throw WasmKitError(
                    "the JavaScriptCore backend does not support imports yet, and "
                        + "'\(importEntry.module).\(importEntry.name)' is one")
            }
            for export in exports {
                let kind: String
                switch export.descriptor {
                case .function: continue
                case .global: kind = "global"
                case .memory: kind = "memory"
                case .table: kind = "table"
                case .tag: kind = "tag"
                }
                throw WasmKitError(
                    "the JavaScriptCore backend does not support \(kind) exports yet, and "
                        + "'\(export.name)' is one")
            }
        }
    }

#endif
