#if canImport(JavaScriptCore)

    import WasmTypes

    extension Value {
        /// Whether the JS value made from this value must be protected while only Swift holds it.
        ///
        /// With 64-bit pointers a number needs no protection: JavaScriptCore stores it inside the
        /// value, although `JSValueRef.h` does not say so.
        var needsProtection: Bool {
            #if _pointerBitWidth(_64)
                switch self {
                case .i32, .f32, .f64: return false
                default: return true
                }
            #else
                return true
            #endif
        }

        /// Whether this value is of `type`. Always false for a reference or vector type.
        func matches(_ type: ValueType) -> Bool {
            switch (self, type) {
            case (.i32, .i32), (.i64, .i64), (.f32, .f32), (.f64, .f64): return true
            default: return false
            }
        }
    }

#endif
