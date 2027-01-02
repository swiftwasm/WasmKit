import Testing

@_spi(OnlyForCLI) @testable import WasmKit

/// Operands that are changed in the code already emitted.
@Suite struct InstructionPatchTests {
    /// Decodes an instruction whose immediate is all zero, after `patch` changed its code.
    private static func decode(_ opcode: OpcodeID, patch: (UnsafeMutableRawBufferPointer) -> Bool) -> (instruction: Instruction, patched: Bool) {
        // One slot for the opcode, and more than any immediate takes.
        withUnsafeTemporaryAllocation(of: CodeSlot.self, capacity: 16) { code in
            code.initialize(repeating: 0)
            code[0] = CodeSlot(opcode)
            let patched = patch(UnsafeMutableRawBufferPointer(code))
            var pc = code.baseAddress!
            return (Instruction.load(from: &pc, threadingModel: .token), patched)
        }
    }

    /// The operands of an instruction, by name.
    private static func operands(of instruction: Instruction) -> [String: String] {
        guard let immediate = instruction.rawImmediate else { return [:] }
        return Dictionary(uniqueKeysWithValues: Mirror(reflecting: immediate).children.map { ($0.label ?? "", "\($0.value)") })
    }

    /// Patching a register of any instruction changes that operand and nothing else.
    @Test func patchesOnlyTheResult() {
        let register = VReg(slotIndex: 7)
        for opcode in 0..<OpcodeID(Instruction.opcodeCount) {
            let original = Self.decode(opcode) { _ in false }.instruction
            var expected = Self.operands(of: original)

            let (patched, hasResult) = Self.decode(opcode) { Instruction.storeResult(register, of: opcode, in: $0) }
            let names = ["result", "high"].filter { expected[$0] != nil }
            #expect(hasResult == (names.count == 1), "\(original)")
            for name in names { expected[name] = "7" }
            #expect(Self.operands(of: patched) == expected, "\(original)")

            expected = Self.operands(of: original)
            let (patchedLow, hasLowResult) = Self.decode(opcode) { Instruction.storeLowResult(register, of: opcode, in: $0) }
            #expect(hasLowResult == (expected["low"] != nil), "\(original)")
            if hasLowResult { expected["low"] = "7" }
            #expect(Self.operands(of: patchedLow) == expected, "\(original)")
        }
    }

    /// Patching the offset of any branch changes that operand and nothing else.
    @Test func patchesOnlyTheBranchOffset() {
        for opcode in 0..<OpcodeID(Instruction.opcodeCount) {
            let original = Self.decode(opcode) { _ in false }.instruction
            var expected = Self.operands(of: original)
            let (patched, isBranch) = Self.decode(opcode) { code in
                guard let fieldOffset = Instruction.branchOffsetField(of: opcode) else { return false }
                Instruction.storeOperand(-5 as Int32, at: fieldOffset, in: code)
                return true
            }
            // Only a branch has a signed offset; that of a memory access is unsigned.
            let hasBranchOffset = original.rawImmediate.map { Mirror(reflecting: $0).descendant("offset") is Int32 } ?? false
            #expect(isBranch == hasBranchOffset, "\(original)")
            if isBranch { expected["offset"] = "-5" }
            #expect(Self.operands(of: patched) == expected, "\(original)")
        }
    }

    /// The translator reserves this much room for every instruction.
    @Test func maxSlotCountCoversEveryInstruction() {
        let slotCounts = (0..<OpcodeID(Instruction.opcodeCount)).map { opcode in
            var count = 1
            Self.decode(opcode) { _ in false }.instruction.emitImmediate { _ in count += 1 }
            return count
        }
        #expect(slotCounts.max() == Instruction.maxSlotCount)
    }

    #if os(macOS) || os(Linux)
        /// A patch that does not fit the code is rejected in release builds too.
        @Test func rejectsAnOperandOutsideTheCode() async {
            await #expect(processExitsWith: .failure) {
                withUnsafeTemporaryAllocation(byteCount: 16, alignment: 8) { code in
                    Instruction.storeOperand(0 as Int32, at: 13, in: code)
                }
            }
            await #expect(processExitsWith: .failure) {
                withUnsafeTemporaryAllocation(byteCount: 16, alignment: 8) { code in
                    Instruction.storeOperand(0 as Int32, at: -4, in: code)
                }
            }
        }
    #endif
}
