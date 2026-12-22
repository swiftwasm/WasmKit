#if canImport(JavaScriptCore)

    import Testing

    @testable import WasmKitJSC

    @Suite
    struct JSCTrapKindTests {

        @Test
        func stackOverflowMessage() {
            #expect(JSCTrap.Kind(message: "Maximum call stack size exceeded.") == .stackOverflow)
        }

        @Test
        func sameNameApart() {
            let first = JSCTrap.Kind("copy")
            let second = JSCTrap.Kind("copy")
            #expect(first != second)
        }

        private static let kindNames: [(JSCTrap.Kind, String)] = [
            (.outOfBoundsMemoryAccess, "outOfBoundsMemoryAccess"),
            (.unalignedMemoryAccess, "unalignedMemoryAccess"),
            (.outOfBoundsTableAccess, "outOfBoundsTableAccess"),
            (.outOfBoundsCallIndirect, "outOfBoundsCallIndirect"),
            (.badSignature, "badSignature"),
            (.unreachable, "unreachable"),
            (.divisionByZero, "divisionByZero"),
            (.integerOverflow, "integerOverflow"),
            (.outOfBoundsTrunc, "outOfBoundsTrunc"),
            (.stackOverflow, "stackOverflow"),
            (.nullAccess, "nullAccess"),
            (.nullFunctionReference, "nullFunctionReference"),
            (.nullExceptionReference, "nullExceptionReference"),
            (.nullRefAsNonNull, "nullRefAsNonNull"),
            (.other, "other"),
        ]

        @Test(arguments: kindNames)
        func kindDescription(kind: JSCTrap.Kind, name: String) {
            #expect("\(kind)" == name)
            #expect(String(describing: kind) == name)
        }

        @Test
        func kindsDiffer() {
            let kinds = Self.kindNames.map(\.0)
            for (index, kind) in kinds.enumerated() {
                #expect(kinds.firstIndex(of: kind) == index)
            }
        }
    }

#endif
