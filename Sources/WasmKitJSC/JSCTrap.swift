#if canImport(JavaScriptCore)

    /// A guest trap as JavaScriptCore reports it. `other` carries a message no case matches.
    package enum JSCTrap: Error, Equatable, Sendable {
        case outOfBoundsMemoryAccess
        case unalignedMemoryAccess
        case outOfBoundsTableAccess
        case outOfBoundsCallIndirect
        case nullTableEntry
        case badSignature
        case unreachable
        case divisionByZero
        case integerOverflow
        case invalidConversionToInteger
        case stackOverflow
        case nullAccess
        case nullFunctionReference
        case nullExceptionReference
        case nullRefAsNonNull
        case other(String)

        /// Creates the trap `message` names, or nil when no case matches it.
        ///
        /// `Out of bounds Trunc operation` has no case: JavaScriptCore reports both a NaN and an
        /// out-of-range truncation with it, and the spec gives them different traps.
        package init?(message: String) {
            switch message {
            case "Out of bounds memory access": self = .outOfBoundsMemoryAccess
            case "Unaligned memory access": self = .unalignedMemoryAccess
            case "Out of bounds table access": self = .outOfBoundsTableAccess
            case "Out of bounds call_indirect": self = .outOfBoundsCallIndirect
            case "call_indirect to a null table entry": self = .nullTableEntry
            case "call_indirect to a signature that does not match": self = .badSignature
            case "Unreachable code should not be executed": self = .unreachable
            case "Division by zero": self = .divisionByZero
            case "Integer overflow": self = .integerOverflow
            case "Invalid conversion to integer": self = .invalidConversionToInteger
            case "access to a null reference": self = .nullAccess
            case "call_ref to a null reference": self = .nullFunctionReference
            case "throw_ref on a null reference": self = .nullExceptionReference
            case "ref.as_non_null to a null reference": self = .nullRefAsNonNull
            default: return nil
            }
        }
    }

#endif
