#if canImport(JavaScriptCore)

    import WasmTypes

    extension FunctionType {
        /// Whether every parameter and result is an `i32`, `i64`, `f32` or `f64`.
        var crossesJSBoundary: Bool {
            func crosses(_ type: ValueType) -> Bool {
                switch type {
                case .i32, .i64, .f32, .f64: true
                default: false
                }
            }
            return parameters.allSatisfy(crosses) && results.allSatisfy(crosses)
        }
    }

#endif
