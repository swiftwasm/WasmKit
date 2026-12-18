#if canImport(JavaScriptCore)

    import JavaScriptCore
    import WasmTypes

    extension JSCEngine {
        func encode(_ value: Value) throws(JSCError) -> JSValueRef {
            switch value {
            case .i32(let bits):
                return JSValueMakeNumber(context, Double(Int32(bitPattern: bits)))
            case .f32(let bits):
                return JSValueMakeNumber(context, Double(Float(bitPattern: bits)))
            case .f64(let bits):
                return JSValueMakeNumber(context, Double(bitPattern: bits))
            case .i64(let bits):
                var exception: JSValueRef?
                let result = JSBigIntCreateWithUInt64(context, bits, &exception)
                try throwIfNeeded(exception)
                return result
            default:
                throw JSCError(message: "cannot pass \(value) through the JS boundary")
            }
        }

        func decode(_ value: JSValueRef, as type: ValueType) throws(JSCError) -> Value {
            var exception: JSValueRef?
            switch type {
            case .i32:
                let number = JSValueToNumber(context, value, &exception)
                try throwIfNeeded(exception)
                return .i32(try i32Bits(number))
            case .f32:
                let number = JSValueToNumber(context, value, &exception)
                try throwIfNeeded(exception)
                return .f32(Float(number).bitPattern)
            case .f64:
                let number = JSValueToNumber(context, value, &exception)
                try throwIfNeeded(exception)
                return .f64(number.bitPattern)
            case .i64:
                guard JSValueIsBigInt(context, value) else {
                    throw JSCError(message: "expected a BigInt for i64, got \(describe(value))")
                }
                let raw = JSValueToUInt64(context, value, &exception)
                try throwIfNeeded(exception)
                return .i64(raw)
            default:
                throw JSCError(message: "cannot represent \(type) across the JS boundary")
            }
        }

        /// Calls `body` with `values` encoded. A value that needs protection stays protected until
        /// `body` returns.
        func withEncoded<R>(
            _ values: [Value], _ body: (UnsafeBufferPointer<JSValueRef?>) -> R
        ) throws(JSCError) -> R {
            // This buffer may be on the heap. The collector does not scan the heap.
            try withUnsafeTemporaryAllocation(of: JSValueRef?.self, capacity: values.count) {
                (encoded: UnsafeMutableBufferPointer<JSValueRef?>) throws(JSCError) -> R in
                var count = 0
                defer {
                    for index in 0..<count where values[index].needsProtection {
                        JSValueUnprotect(context, encoded[index])
                    }
                }
                for value in values {
                    let jsValue = try encode(value)
                    if value.needsProtection { JSValueProtect(context, jsValue) }
                    encoded.initializeElement(at: count, to: jsValue)
                    count += 1
                }
                return body(UnsafeBufferPointer(rebasing: encoded[0..<count]))
            }
        }
    }

    private func i32Bits(_ number: Double) throws(JSCError) -> UInt32 {
        guard number.isFinite, number >= -2_147_483_648, number <= 4_294_967_295 else {
            throw JSCError(message: "\(number) is not in an i32's range")
        }
        return UInt32(bitPattern: Int32(truncatingIfNeeded: Int64(number.rounded(.towardZero))))
    }

#endif
