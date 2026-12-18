#if canImport(JavaScriptCore)

    /// A trap, classified by the text JavaScriptCore reports for it.
    ///
    /// A trap no ``Kind`` names has the kind ``Kind/other``. That includes an out-of-bounds array access,
    /// a failed array allocation, an `array.new_data`, `array.new_elem`, `array.init_data` or `array.init_elem`
    /// reading past the end of its segment, an `i31.get` of null, a `ref.cast` of a non-null reference to
    /// another type, and any message JavaScriptCore adds or rewords.
    public struct JSCTrap: Error, Sendable, CustomStringConvertible {
        public struct Kind: Equatable, Sendable, CustomStringConvertible {
            private let name: String
            // Keeps a static member copied with an unedited name apart from the original.
            private let line: Int

            init(_ name: String, line: Int = #line) {
                self.name = name
                self.line = line
            }

            public var description: String { name }

            /// Also thrown for an out-of-range host access to a ``JSCMemory``, and reported for an active data segment
            /// past the end of its memory.
            public static let outOfBoundsMemoryAccess = Kind("outOfBoundsMemoryAccess")
            public static let unalignedMemoryAccess = Kind("unalignedMemoryAccess")
            /// Also reported for an active element segment past the end of its table.
            public static let outOfBoundsTableAccess = Kind("outOfBoundsTableAccess")
            public static let outOfBoundsCallIndirect = Kind("outOfBoundsCallIndirect")
            /// Also reported for a `call_indirect` to a null table entry.
            public static let badSignature = Kind("badSignature")
            public static let unreachable = Kind("unreachable")
            public static let divisionByZero = Kind("divisionByZero")
            /// A signed division overflow. A float-to-integer conversion out of range is ``outOfBoundsTrunc``.
            public static let integerOverflow = Kind("integerOverflow")
            /// A float-to-integer conversion of a NaN or of a value out of range. JavaScriptCore reports both
            /// with one text.
            public static let outOfBoundsTrunc = Kind("outOfBoundsTrunc")
            public static let stackOverflow = Kind("stackOverflow")
            /// Reported for a `struct.get` of null, for a null array operand of `array.len`, `array.get`,
            /// `array.set`, `array.fill`, `array.copy`, `array.init_data` or `array.init_elem`, and for a `ref.cast`
            /// of null to a non-nullable type.
            public static let nullAccess = Kind("nullAccess")
            public static let nullFunctionReference = Kind("nullFunctionReference")
            public static let nullExceptionReference = Kind("nullExceptionReference")
            public static let nullRefAsNonNull = Kind("nullRefAsNonNull")
            public static let other = Kind("other")
        }

        public let kind: Kind
        /// The text JavaScriptCore reports for the trap, whatever its kind. For an out-of-range host access to a
        /// ``JSCMemory`` the library supplies the text JavaScriptCore reports for a guest access.
        public let text: String
        public var description: String { text }

        init(kind: Kind, text: String) {
            self.kind = kind
            self.text = text
        }

        init(message: String) {
            self.init(kind: Kind(message: message) ?? .other, text: message)
        }
    }

    extension JSCTrap.Kind {
        init?(message: String) {
            switch message {
            case "Out of bounds memory access": self = .outOfBoundsMemoryAccess
            case "Unaligned memory access": self = .unalignedMemoryAccess
            case "Out of bounds table access", "Element is trying to set an out of bounds table index":
                self = .outOfBoundsTableAccess
            case "Out of bounds call_indirect": self = .outOfBoundsCallIndirect
            case "call_indirect to a signature that does not match": self = .badSignature
            case "Unreachable code should not be executed": self = .unreachable
            case "Division by zero": self = .divisionByZero
            case "Integer overflow": self = .integerOverflow
            case "Out of bounds Trunc operation": self = .outOfBoundsTrunc
            case "access to a null reference", "array.fill to a null reference", "array.copy to a null reference",
                "array.init_data to a null reference", "array.init_elem to a null reference":
                self = .nullAccess
            case "call_ref to a null reference": self = .nullFunctionReference
            case "throw_ref on a null reference": self = .nullExceptionReference
            case "ref.as_non_null to a null reference": self = .nullRefAsNonNull
            case _ where message.hasPrefix("Invalid data segment initialization"): self = .outOfBoundsMemoryAccess
            case _ where message.hasPrefix("Maximum call stack size exceeded"): self = .stackOverflow
            default: return nil
            }
        }
    }

#endif
