#if JavaScriptCoreBackend && canImport(JavaScriptCore)

    import WasmKitJSC
    import WasmParser

    /// The JavaScriptCore side of one instance.
    ///
    /// A class because `InstanceEntity` is copyable and `JSCInstance` is not.
    package final class JavaScriptCoreState {
        let instance: JSCInstance
        private let exportedFunctionNames: [FunctionIndex: String]

        init(
            instance: consuming JSCInstance,
            exportedFunctionNames: [FunctionIndex: String]
        ) {
            self.instance = instance
            self.exportedFunctionNames = exportedFunctionNames
        }

        func exportName(forFunction index: FunctionIndex) -> String? {
            exportedFunctionNames[index]
        }
    }

    extension JavaScriptCoreState {
        static func translatingErrors<Result>(_ body: () throws -> Result) throws -> Result {
            do {
                return try body()
            } catch let trap as JSCTrap {
                throw Trap(TrapReason(javaScriptCore: trap))
            } catch let error as JSCError {
                throw WasmKitError(error.message)
            }
        }
    }

#endif
