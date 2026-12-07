#if JavaScriptCoreBackend && canImport(JavaScriptCore)

    import WasmKitJSC
    import WasmTypes

    extension TrapReason {
        /// Creates the ``TrapReason`` for `trap`.
        ///
        /// `-1` and the empty function types are placeholders: JavaScriptCore reports no table index
        /// or signature.
        init(javaScriptCore trap: JSCTrap) {
            switch trap {
            case .outOfBoundsMemoryAccess:
                self = .memoryOutOfBounds
            case .unalignedMemoryAccess:
                self = .unalignedAtomic
            case .outOfBoundsTableAccess, .outOfBoundsCallIndirect:
                self = .tableOutOfBounds(-1)
            case .nullTableEntry:
                self = .indirectCallToNull(-1)
            case .badSignature:
                self = .typeMismatchCall(
                    actual: FunctionType(parameters: [], results: []),
                    expected: FunctionType(parameters: [], results: [])
                )
            case .unreachable:
                self = .unreachable
            case .divisionByZero:
                self = .integerDividedByZero
            case .integerOverflow:
                self = .integerOverflow
            case .invalidConversionToInteger:
                self = .invalidConversionToInteger
            case .stackOverflow:
                self = .callStackExhausted
            case .nullAccess, .nullExceptionReference, .nullRefAsNonNull:
                self = .nullReference
            case .nullFunctionReference:
                self = .nullFunctionReference
            case .other(let message):
                self = .message(.init(message))
            }
        }
    }

#endif
