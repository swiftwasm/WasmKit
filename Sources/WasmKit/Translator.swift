import WasmParser
import WasmTypes

class ISeqAllocator {

    private var buffers: [UnsafeMutableRawBufferPointer] = []

    func allocateBrTable(capacity: Int) -> UnsafeMutableBufferPointer<Instruction.BrTableOperand.Entry> {
        assert(_isPOD(Instruction.BrTableOperand.Entry.self), "Instruction.BrTableOperand.Entry must be POD")
        let buffer = UnsafeMutableBufferPointer<Instruction.BrTableOperand.Entry>.allocate(capacity: capacity)
        self.buffers.append(UnsafeMutableRawBufferPointer(buffer))
        return buffer
    }

    func allocateCatchTable(capacity: Int) -> UnsafeMutableBufferPointer<CatchTableEntry> {
        assert(_isPOD(CatchTableEntry.self), "CatchTableEntry must be POD")
        let buffer = UnsafeMutableBufferPointer<CatchTableEntry>.allocate(capacity: capacity)
        self.buffers.append(UnsafeMutableRawBufferPointer(buffer))
        return buffer
    }

    /// Allocates the frame-initialisation image of a function: `zeroSlots` zero
    /// slots (the non-parameter locals, which the spec requires to start at zero)
    /// followed by the constant pool.
    func allocateFrameInit(zeroSlots: Int, constants: [UntypedValue]) -> UnsafeBufferPointer<UntypedValue> {
        let buffer = UnsafeMutableBufferPointer<UntypedValue>.allocate(capacity: zeroSlots + constants.count)
        buffer.initialize(repeating: UntypedValue.default)
        _ = UnsafeMutableBufferPointer(rebasing: buffer[zeroSlots...]).initialize(fromContentsOf: constants)
        self.buffers.append(UnsafeMutableRawBufferPointer(buffer))
        return UnsafeBufferPointer(buffer)
    }

    func allocateInstructions(capacity: Int) -> UnsafeMutableBufferPointer<UInt64> {
        assert(_isPOD(Instruction.self), "Instruction must be POD")
        let buffer = UnsafeMutableBufferPointer<UInt64>.allocate(capacity: capacity)
        self.buffers.append(UnsafeMutableRawBufferPointer(buffer))
        return buffer
    }

    deinit {
        for buffer in buffers {
            buffer.deallocate()
        }
    }
}

extension InternalInstance {
    func addressType(memoryIndex: MemoryIndex) throws(WasmKitError) -> ValueType {
        return ValueType.addressType(isMemory64: try isMemory64(memoryIndex: memoryIndex))
    }
    func addressType(tableIndex: TableIndex) throws(WasmKitError) -> ValueType {
        return ValueType.addressType(isMemory64: try isMemory64(tableIndex: tableIndex))
    }
    func validateElementSegment(_ index: ElementIndex) throws(WasmKitError) {
        _ = try elementType(index)
    }

    func resolveType(_ index: TypeIndex) throws(WasmKitError) -> FunctionType {
        guard Int(index) < self.types.count else {
            throw WasmKitError(message: .indexOutOfBounds("type", index, max: UInt32(self.types.count)))
        }
        return self.types[Int(index)]
    }
    func resolveBlockType(_ blockType: BlockType) throws(WasmKitError) -> FunctionType {
        try FunctionType(blockType: blockType, typeSection: self.types)
    }
    func functionType(_ index: FunctionIndex, interner: Interner<FunctionType>) throws(WasmKitError) -> FunctionType {
        return try interner.resolve(self.functions[validating: Int(index)].type)
    }
    func globalType(_ index: GlobalIndex) throws(WasmKitError) -> ValueType {
        return try self.globals[validating: Int(index)].globalType.valueType
    }
    func isMemory64(memoryIndex index: MemoryIndex) throws(WasmKitError) -> Bool {
        let memory = try self.memories[validating: Int(index), MemoryEntity.createOutOfBoundsError]
        return memory.withValue { $0.limit.isMemory64 }
    }
    func isMemory64(tableIndex index: TableIndex) throws(WasmKitError) -> Bool {
        return try self.tables[validating: Int(index)].limits.isMemory64
    }
    func tableType(_ index: TableIndex) throws(WasmKitError) -> TableType {
        return try self.tables[validating: Int(index)].tableType
    }
    func elementType(_ index: ElementIndex) throws(WasmKitError) -> ReferenceType {
        try self.elementSegments[validating: Int(index)].type
    }

    func resolveCallee(_ index: FunctionIndex) -> InternalFunction? {
        return self.functions[Int(index)]
    }
    func resolveGlobal(_ index: GlobalIndex) -> InternalGlobal? {
        return self.globals[Int(index)]
    }
    func isSameInstance(_ instance: InternalInstance) -> Bool {
        return instance == self
    }
    func validateFunctionIndex(_ index: FunctionIndex) throws(WasmKitError) {
        let function = try self.functions[validating: Int(index)]
        guard self.functionRefs.contains(function) else {
            throw WasmKitError(message: .functionIndexNotDeclared(index: index))
        }
    }
    var dataCount: UInt32? {
        self.withValue { $0.dataCount }
    }
}

private struct MetaProgramCounter {
    let offsetFromHead: Int

    /// The position `count` code slots after this one.
    func advanced(by count: Int) -> MetaProgramCounter {
        MetaProgramCounter(offsetFromHead: offsetFromHead + count)
    }
}

extension BrOffset {
    /// The offset a branch instruction whose immediate starts at `anchor` has
    /// to store in order to reach `target`.
    ///
    /// Issue 026: the encoded value is a *byte* delta from the branching
    /// instruction's first immediate slot, which is the pointer the handler is
    /// entered with, so taking the branch is one `add` and no shift.
    fileprivate init(from anchor: MetaProgramCounter, to target: MetaProgramCounter) {
        self.init(slotDelta: target.offsetFromHead - anchor.offsetFromHead)
    }
}

/// The layout of the function stack frame.
///
/// A function call frame starts with a "frame header" which contains
/// the function parameters and the result values. The size of the frame
/// header is determined by the maximum number of parameters and results
/// of the function type. While executing the function, the frame header
/// is used as a storage for parameters. On function return, the frame
/// header is used as a storage for the result values.
///
/// On function entry, the stack frame looks like:
///
/// ```
/// | Offset                             | Description          |
/// |------------------------------------|----------------------|
/// | 0                                  | Function parameter 0 |
/// | 1                                  | Function parameter 1 |
/// | ...                                | ...                  |
/// | len(params)-1                      | Function parameter N |
/// ```
///
/// On function return, the stack frame looks like:
/// ```
/// | Offset                             | Description          |
/// |------------------------------------|----------------------|
/// | 0                                  | Function result 0    |
/// | 1                                  | Function result 1    |
/// | ...                                | ...                  |
/// | len(results)-1                     | Function result N    |
/// ```
///
/// The end of the frame header is usually referred to as "stack pointer"
/// (SP). "local" variables and the value stack space are allocated after
/// the frame header. The value stack space is used to store intermediate
/// values usually corresponding to Wasm's value stack. Unlike the Wasm's
/// value stack, a value slot in the value stack space might be absent if
/// the value is backed by a local variable.
/// The slot index is referred to as "register". The register index is
/// relative to the stack pointer, so the register indices for parameters
/// and results are negative.
///
/// ```
/// | Offset                             | Description          |
/// |------------------------------------|----------------------|
/// | SP-(max(params, results)+3)        | Param/result slots   |------+
/// | ...                                | ...                  |      |
/// | SP-3                               | Saved Instance       |  Frame header
/// | SP-2                               | Saved PC             |      |
/// | SP-1                               | Saved SP             |------+
/// | SP+0                               | Local variable 0     |
/// | SP+1                               | Local variable 1     |
/// | ...                                | ...                  |
/// | SP+len(locals)-1                   | Local variable N     |
/// | SP+len(locals)                     | Const 0              |
/// | SP+len(locals)+1                   | Const 1              |
/// | ...                                | ...                  |
/// | SP+len(locals)+C                   | Const C              |
/// | SP+len(locals)+C                   | Value stack 0        |
/// | SP+len(locals)+C+1                 | Value stack 1        |
/// | ...                                | ...                  |
/// | SP+len(locals)+C+heighest(stack)-1 | Value stack N        |
/// ```
/// where `C` is the number of constant slots.
///
/// ## Example
///
/// Consider the following Wasm function:
///
/// ```wat
/// (func (param i32 i32) (result i32)
///   (local i32)
///   (local i64)
///   (local.set 2 (i32.add (local.get 0) (i32.const 42)))
///   (return (local.get 2))
/// )
/// ```
///
/// Then the stack frame layout looks like:
///
/// ```
/// | Offset                             | Description          |
/// |------------------------------------|----------------------|
/// | -5                                 | Param 0 / Result 0   |------+
/// | -4                                 | Param 1              |      |
/// | -3                                 | Saved Instance       |  Frame header
/// | -2                                 | Saved PC             |      |
/// | -1                                 | Saved SP             |------+
/// | 0                                  | Local 0 (i32)        |
/// | 1                                  | Local 1 (i64)        |
/// | 2                                  | Const 0 (i32:42)     |
/// ```

struct FrameHeaderLayout {
    let type: FunctionType
    /// The number of slots the frame header occupies, i.e. the distance from the
    /// start of the header to `sp`.
    let size: Int
    private let paramSlotOffsets: [Int]
    private let resultSlotOffsets: [Int]

    init(type: FunctionType) {
        self.type = type
        self.paramSlotOffsets = Self.slotOffsets(of: type.parameters)
        self.resultSlotOffsets = Self.slotOffsets(of: type.results)
        self.size = Self.size(of: type, paramSlotOffsets: paramSlotOffsets, resultSlotOffsets: resultSlotOffsets)
    }

    func paramReg(_ index: Int) -> VReg {
        VReg(slotIndex: paramSlotOffsets[index] - size)
    }

    func returnReg(_ index: Int) -> VReg {
        VReg(slotIndex: resultSlotOffsets[index] - size)
    }

    internal static func size(of: FunctionType) -> Int {
        let paramSlotOffsets = Self.slotOffsets(of: of.parameters)
        let resultSlotOffsets = Self.slotOffsets(of: of.results)
        return Self.size(of: of, paramSlotOffsets: paramSlotOffsets, resultSlotOffsets: resultSlotOffsets)
    }
    private static func size(
        of type: FunctionType,
        paramSlotOffsets: [Int],
        resultSlotOffsets: [Int]
    ) -> Int {
        let paramSlots = (paramSlotOffsets.last ?? 0) + (type.parameters.last?.stackSlotCount ?? 0)
        let resultSlots = (resultSlotOffsets.last ?? 0) + (type.results.last?.stackSlotCount ?? 0)
        return max(paramSlots, resultSlots) + numberOfSavingSlots
    }

    private static func slotOffsets(of types: [WasmTypes.ValueType]) -> [Int] {
        var offsets: [Int] = []
        offsets.reserveCapacity(types.count)
        var next = 0
        for t in types {
            offsets.append(next)
            next += t.stackSlotCount
        }
        return offsets
    }
    /// The number of slots used to save the current instance, PC, and SP
    internal static var numberOfSavingSlots: Int { 3 }

    /// Rejects a frame header that a ``VReg`` cannot address.
    ///
    /// A Wasm function's whole frame is checked when it is translated
    /// (`InstructionTranslator.checkFrameFitsVRegRange`); this is for the paths
    /// that build a frame header from a ``FunctionType`` without translating
    /// anything, namely host-function calls and the root frame of an invocation.
    internal static func checkFitsVRegRange(_ size: Int) throws {
        guard VReg.canRepresent(slotIndex: -size) else {
            throw Trap(
                .message(
                    .init(
                        "The frame header of this function type is too large for the interpreter: "
                            + "\(size) slots, but only \(-VReg.minSlotIndex) are addressable"
                    )
                )
            )
        }
    }
}

struct StackLayout {
    let frameHeader: FrameHeaderLayout
    let constantSlotSize: Int
    let localTypes: [WasmTypes.ValueType]
    private let nonParameterLocalSlotOffsets: [Int]
    let numberOfNonParameterLocalSlots: Int

    /// The slot index of the first value-stack slot, i.e. right after the
    /// locals and the constant pool.
    var stackRegBaseSlotIndex: Int {
        return numberOfNonParameterLocalSlots + constantSlotSize
    }

    var stackRegBase: VReg {
        return VReg(slotIndex: stackRegBaseSlotIndex)
    }

    init(type: FunctionType, locals: [WasmTypes.ValueType], codeSize: Int) throws(WasmKitError) {
        self.frameHeader = FrameHeaderLayout(type: type)
        self.localTypes = locals
        self.nonParameterLocalSlotOffsets = Self.slotOffsets(of: locals)
        self.numberOfNonParameterLocalSlots =
            (nonParameterLocalSlotOffsets.last ?? 0) + (locals.last?.stackSlotCount ?? 0)
        // The number of constant slots is determined by the code size
        // This is a heuristic value to balance the fast access to constants
        // and the size of stack frame. Cap the slot size to avoid size explosion.
        self.constantSlotSize = min(max(codeSize / 20, 4), 128)
        let (maxSlots, overflow) = self.constantSlotSize.addingReportingOverflow(numberOfNonParameterLocalSlots)
        guard !overflow, VReg.canRepresent(slotIndex: maxSlots) else {
            // The locals and the constant pool alone already reach past what a
            // `VReg` can address. See ``VReg`` for the range and why it is small.
            throw WasmKitError(
                "The frame of this function is too large for the interpreter: its locals and constant pool "
                    + "need \(maxSlots) slots, but only \(VReg.maxSlotIndex) are addressable"
            )
        }
    }

    func localReg(_ index: LocalIndex) -> VReg {
        if isParameter(index) {
            return frameHeader.paramReg(Int(index))
        } else {
            let nonParamIndex = Int(index) - frameHeader.type.parameters.count
            return VReg(slotIndex: nonParameterLocalSlotOffsets[nonParamIndex])
        }
    }

    func isParameter(_ index: LocalIndex) -> Bool {
        index < frameHeader.type.parameters.count
    }

    func constReg(_ index: Int) -> VReg {
        return VReg(slotIndex: numberOfNonParameterLocalSlots + index)
    }

    #if Disassembler
        func dump<Target: TextOutputStream>(to target: inout Target, iseq: InstructionSequence) {
            let frameHeaderSize = FrameHeaderLayout.size(of: frameHeader.type)
            let slotMinIndex = -frameHeaderSize
            let slotMaxIndex = stackRegBaseSlotIndex - 1
            let slotIndexWidth = max(String(slotMinIndex).count, String(slotMaxIndex).count)
            func writeSlot(_ target: inout Target, _ index: Int, _ description: String) {
                var index = String(index)
                index = String(repeating: " ", count: slotIndexWidth - index.count) + index

                target.write(" [\(index)] \(description)\n")
            }
            func hex(_ value: UInt64) -> String {
                let value = String(value, radix: 16)
                return String(repeating: "0", count: 16 - value.count) + value
            }

            let savedItems: [String] = ["Instance", "Pc", "Sp"]
            for i in 0..<frameHeaderSize - savedItems.count {
                var descriptions: [String] = []
                if i < frameHeader.type.parameters.count {
                    descriptions.append("Param \(i)")
                }
                if i < frameHeader.type.results.count {
                    descriptions.append("Result \(i)")
                }
                writeSlot(&target, i - frameHeaderSize, descriptions.joined(separator: ", "))
            }

            for (i, name) in savedItems.enumerated() {
                writeSlot(&target, i - savedItems.count, "Saved \(name)")
            }

            var localSlot = 0
            for (i, t) in localTypes.enumerated() {
                writeSlot(&target, localSlot, "Local \(i) (\(t))")
                localSlot += t.stackSlotCount
            }
            for i in 0..<(iseq.frameInit.count - numberOfNonParameterLocalSlots) {
                let value = iseq.frameInit[numberOfNonParameterLocalSlots + i]
                writeSlot(&target, numberOfNonParameterLocalSlots + i, "Const \(i) = \(value)")
            }
        }
    #endif  // Disassembler

    private static func slotOffsets(of types: [WasmTypes.ValueType]) -> [Int] {
        var offsets: [Int] = []
        offsets.reserveCapacity(types.count)
        var next = 0
        for t in types {
            offsets.append(next)
            next += t.stackSlotCount
        }
        return offsets
    }
}

struct InstructionTranslator: ~Copyable, InstructionVisitor {
    typealias VisitorError = WasmKitError
    typealias Output = Void

    typealias LabelRef = Int
    typealias ValueType = WasmTypes.ValueType

    struct ControlStack {
        typealias BlockType = FunctionType

        struct ControlFrame {
            enum Kind {
                case block(root: Bool)
                case loop
                case `if`(elseLabel: LabelRef, endLabel: LabelRef, isElse: Bool)
                case tryTable(catchCount: UInt16)

                static var block: Kind { .block(root: false) }
            }

            let blockType: BlockType
            /// The logical value height of `ValueStack` without including the frame parameters.
            let valueStackHeight: Int
            /// The physical slot height of `ValueStack` without including the frame parameters.
            let slotStackHeight: Int
            let continuation: LabelRef
            var kind: Kind
            var reachable: Bool = true

            /// Set on a `loop` whose last block parameter *may* be carried
            /// round the back edge in the integer accumulator instead of
            /// through its frame slot (issue 012 stage 1b). The entry edge
            /// seeds `ireg` with a `slotToAcc`; nothing else changes unless
            /// ``accParameterTaken`` is set.
            var accParameter: (slot: VReg, type: ValueType)? = nil
            /// Where the loop body starts, i.e. the insertion point right after
            /// the header label. The parameter may only be taken out of `ireg`
            /// by the *first* instruction of the body: only then is the value's
            /// live range one dispatch long on every path into the header.
            fileprivate var bodyStart: MetaProgramCounter? = nil
            /// Set once that first instruction really did read the parameter
            /// from `ireg`.
            var accParameterTaken: Bool = false
            /// How to put the body's first instruction back in its slot-reading
            /// form, for a back edge that cannot deliver the value in `ireg`.
            /// See ``InstructionTranslator/revertAccParameter(relativeDepth:)``.
            fileprivate var accHeaderRevert:
                (position: MetaProgramCounter, result: VReg, makePlain: (VReg) -> Instruction)? = nil

            var copyTypes: [ValueType] {
                switch self.kind {
                case .block, .if, .tryTable:
                    return blockType.results
                case .loop:
                    return blockType.parameters
                }
            }
            var copySlotCount: UInt16 {
                UInt16(copyTypes.reduce(into: 0) { $0 += $1.stackSlotCount })
            }
        }

        private var frames: [ControlFrame] = []

        var numberOfFrames: Int { frames.count }

        mutating func pushFrame(_ frame: ControlFrame) {
            self.frames.append(frame)
        }

        mutating func popFrame() -> ControlFrame? {
            self.frames.popLast()
        }

        /// Records that the innermost frame's loop parameter is now read out of
        /// the accumulator. See ``ControlFrame/accParameterTaken``.
        fileprivate mutating func markAccParameterTaken(
            revert: (position: MetaProgramCounter, result: VReg, makePlain: (VReg) -> Instruction)
        ) {
            guard !frames.isEmpty else { return }
            frames[frames.count - 1].accParameterTaken = true
            frames[frames.count - 1].accHeaderRevert = revert
        }

        /// Follows the header instruction's result when
        /// ``InstructionTranslator/relinkLastInstructionResult`` moves it into a
        /// local's slot, so that a later revert rebuilds the instruction that is
        /// actually in the buffer.
        fileprivate mutating func updateAccHeaderResult(at position: MetaProgramCounter, to result: VReg) {
            guard !frames.isEmpty else { return }
            let index = frames.count - 1
            guard var revert = frames[index].accHeaderRevert,
                revert.position.offsetFromHead == position.offsetFromHead
            else { return }
            revert.result = result
            frames[index].accHeaderRevert = revert
        }

        /// Takes the revert back out for a branch target, clearing the frame's
        /// accumulator parameter. Returns what to patch, or `nil` when the
        /// frame never took the parameter.
        fileprivate mutating func takeAccParameterRevert(relativeDepth: UInt32)
            -> (position: MetaProgramCounter, result: VReg, makePlain: (VReg) -> Instruction)?
        {
            let index = frames.count - 1 - Int(relativeDepth)
            guard frames.indices.contains(index), frames[index].accParameterTaken else { return nil }
            let revert = frames[index].accHeaderRevert
            frames[index].accParameterTaken = false
            frames[index].accHeaderRevert = nil
            return revert
        }

        mutating func markUnreachable() throws(WasmKitError) {
            try setReachability(false)
        }
        mutating func resetReachability() throws(WasmKitError) {
            try setReachability(true)
        }

        private mutating func setReachability(_ value: Bool) throws(WasmKitError) {
            guard !self.frames.isEmpty else {
                throw WasmKitError(message: .controlStackEmpty)
            }
            self.frames[self.frames.count - 1].reachable = value
        }

        func currentFrame() throws(WasmKitError) -> ControlFrame {
            guard let frame = self.frames.last else {
                throw WasmKitError(message: .controlStackEmpty)
            }
            return frame
        }

        func branchTarget(relativeDepth: UInt32) throws(WasmKitError) -> ControlFrame {
            let index = frames.count - 1 - Int(relativeDepth)
            guard frames.indices.contains(index) else {
                throw WasmKitError(message: .relativeDepthOutOfRange(relativeDepth: relativeDepth))
            }
            return frames[index]
        }

        /// Count the total number of catch handlers that would be exited when
        /// branching to the given relative depth.
        func catchHandlersToUnwind(relativeDepth: UInt32) -> UInt16 {
            var count: UInt16 = 0
            let targetIndex = frames.count - 1 - Int(relativeDepth)
            for i in (targetIndex..<frames.count).reversed() {
                if case .tryTable(let catchCount) = frames[i].kind {
                    count += catchCount
                }
            }
            return count
        }
    }

    enum MetaValue: Equatable {
        case some(ValueType)
        case unknown
    }

    enum MetaValueOnStack {
        case local(ValueType, LocalIndex)
        case stack(MetaValue)
        /// A constant that has not been materialized into its slot. The value
        /// itself is carried here rather than a constant-pool index: a pool
        /// slot is only assigned if the value is ever read as a register
        /// operand (see ``ConstSlots``).
        case const(ValueType, UntypedValue)

        var type: MetaValue {
            switch self {
            case .local(let type, _): return .some(type)
            case .stack(let type): return type
            case .const(let type, _): return .some(type)
            }
        }
    }

    enum ValueSource {
        case vreg(VReg)
        case const(UntypedValue, ValueType)
        case local(LocalIndex)

        /// The stack slot the value occupies, when it is a materialized
        /// temporary rather than an alias of a local or a constant slot.
        var stackRegister: VReg? {
            guard case .vreg(let register) = self else { return nil }
            return register
        }
    }

    struct ValueStack {
        private var values: [MetaValueOnStack] = []
        private var startSlotOffsets: [Int] = []
        /// The current physical slot height of the stack (excluding locals/const pool base).
        private(set) var slotHeight: Int = 0
        /// The maximum physical slot height of the stack within the function.
        private(set) var maxSlotHeight: Int = 0
        /// The current logical value height of the stack.
        var valueHeight: Int { values.count }
        let stackRegBase: VReg
        let stackLayout: StackLayout

        init(stackLayout: StackLayout) {
            self.stackRegBase = stackLayout.stackRegBase
            self.stackLayout = stackLayout
        }

        mutating func push(_ value: ValueType) -> VReg {
            push(.some(value))
        }
        mutating func push(_ value: MetaValue) -> VReg {
            // Record the maximum height of the stack we have seen
            let type = value.concreteType
            let width = type?.stackSlotCount ?? 1
            maxSlotHeight = max(maxSlotHeight, slotHeight + width)
            let usedSlotOffset = slotHeight
            self.values.append(.stack(value))
            self.startSlotOffsets.append(usedSlotOffset)
            self.slotHeight += width
            assert(valueHeight < UInt16.max)
            return stackRegBase + VReg(slotIndex: usedSlotOffset)
        }
        mutating func pushLocal(_ localIndex: LocalIndex, locals: inout Locals) throws(WasmKitError) {
            let type = try locals.type(of: localIndex)
            self.values.append(.local(type, localIndex))
            self.startSlotOffsets.append(slotHeight)
            self.slotHeight += type.stackSlotCount
            maxSlotHeight = max(maxSlotHeight, slotHeight)
        }
        mutating func pushConst(_ value: UntypedValue, type: ValueType) {
            self.values.append(.const(type, value))
            self.startSlotOffsets.append(slotHeight)
            self.slotHeight += type.stackSlotCount
            maxSlotHeight = max(maxSlotHeight, slotHeight)
        }
        mutating func preserveLocalsOnStack(_ localIndex: LocalIndex) -> [(to: VReg, type: ValueType)] {
            var copyTo: [(to: VReg, type: ValueType)] = []
            for i in 0..<values.count {
                guard case .local(let type, localIndex) = self.values[i] else { continue }
                self.values[i] = .stack(.some(type))
                copyTo.append((to: stackRegBase + VReg(slotIndex: startSlotOffsets[i]), type: type))
            }
            return copyTo
        }

        mutating func preserveLocalsOnStack(depth: Int) -> [(source: LocalIndex, to: VReg, type: ValueType)] {
            var copies: [(source: LocalIndex, to: VReg, type: ValueType)] = []
            for offset in 0..<min(depth, self.valueHeight) {
                let valueIndex = self.values.count - 1 - offset
                let value = self.values[valueIndex]
                guard case .local(let type, let localIndex) = value else { continue }
                self.values[valueIndex] = .stack(.some(type))
                copies.append((localIndex, self.stackRegBase + VReg(slotIndex: startSlotOffsets[valueIndex]), type))
            }
            return copies
        }

        /// Materializes the constants in the top `depth` entries into their own
        /// slots, returning what has to be written where.
        ///
        /// The constant is written with a `const32`/`const64` rather than copied
        /// out of a pool slot: it costs the same one instruction and leaves the
        /// pool untouched.
        mutating func preserveConstsOnStack(depth: Int) -> [(value: UntypedValue, to: VReg, type: ValueType)] {
            var copies: [(value: UntypedValue, to: VReg, type: ValueType)] = []
            for offset in 0..<min(depth, self.valueHeight) {
                let valueIndex = self.values.count - 1 - offset
                let value = self.values[valueIndex]
                guard case .const(let type, let constant) = value else { continue }
                self.values[valueIndex] = .stack(.some(type))
                copies.append((constant, self.stackRegBase + VReg(slotIndex: startSlotOffsets[valueIndex]), type))
            }
            return copies
        }

        /// Whether the value at `index` already lives in its physical slot,
        /// rather than being a reference to a local or a constant slot.
        func isMaterialized(at index: Int) -> Bool {
            guard case .stack = values[index] else { return false }
            return true
        }

        func peek(depth: Int) -> ValueSource {
            return makeValueSource(valueIndexFromTop: depth)
        }

        func peekType(depth: Int) -> MetaValue {
            return self.values[valueHeight - 1 - depth].type
        }

        private func makeValueSource(valueIndexFromTop depth: Int) -> ValueSource {
            let valueIndex = valueHeight - 1 - depth
            let value = values[valueIndex]
            let source: ValueSource
            switch value {
            case .local(_, let localIndex):
                source = .local(localIndex)
            case .stack:
                source = .vreg(stackRegBase + VReg(slotIndex: startSlotOffsets[valueIndex]))
            case .const(let type, let constant):
                source = .const(constant, type)
            }
            return source
        }

        mutating func pop() throws(WasmKitError) -> (MetaValue, ValueSource) {
            guard let value = self.values.popLast() else {
                throw WasmKitError("Expected a value on stack but it's empty")
            }
            guard let startSlotOffset = self.startSlotOffsets.popLast() else {
                throw WasmKitError("Internal consistency error: missing slot offset")
            }
            let width = value.type.concreteType?.stackSlotCount ?? 1
            self.slotHeight -= width
            let source: ValueSource
            switch value {
            case .local(_, let localIndex):
                source = .local(localIndex)
            case .stack:
                source = .vreg(stackRegBase + VReg(slotIndex: startSlotOffset))
            case .const(let type, let constant):
                source = .const(constant, type)
            }
            return (value.type, source)
        }
        mutating func pop(_ expected: ValueType) throws(WasmKitError) -> ValueSource {
            let (value, register) = try pop()
            switch value {
            case .some(let actual):
                guard actual == expected else {
                    throw WasmKitError("Expected \(expected) on the stack top but got \(actual)")
                }
            case .unknown: break  // OK
            }
            return register
        }
        mutating func popRef() throws(WasmKitError) -> ValueSource {
            let (value, register) = try pop()
            switch value {
            case .some(let actual):
                guard case .ref = actual else {
                    throw WasmKitError("Expected reference value on the stack top but got \(actual)")
                }
            case .unknown: break  // OK
            }
            return register
        }
        mutating func truncate(height: Int) throws(WasmKitError) {
            guard height <= self.valueHeight else {
                throw WasmKitError("Truncating to \(height) but the stack height is \(self.valueHeight)")
            }
            while height != self.valueHeight {
                _ = try pop()
            }
        }
    }

    /// An integer comparison that the ISA has a fused compare+branch form for.
    ///
    /// Only integer comparisons are fusable: the complement of an integer
    /// comparison is another integer comparison, so `br_if_not` can be fused by
    /// flipping the operator. Float comparisons have no complement (NaN makes
    /// both a comparison and its "opposite" false), so they are left unfused.
    fileprivate enum FusedCmpKind {
        case i32Eq, i32Ne, i32LtS, i32LtU, i32GtS, i32GtU, i32LeS, i32LeU, i32GeS, i32GeU
        case i64Eq, i64Ne, i64LtS, i64LtU, i64GtS, i64GtU, i64LeS, i64LeU, i64GeS, i64GeU

        /// The comparison that holds exactly when this one does not.
        var complement: FusedCmpKind {
            switch self {
            case .i32Eq: return .i32Ne
            case .i32Ne: return .i32Eq
            case .i32LtS: return .i32GeS
            case .i32LtU: return .i32GeU
            case .i32GtS: return .i32LeS
            case .i32GtU: return .i32LeU
            case .i32LeS: return .i32GtS
            case .i32LeU: return .i32GtU
            case .i32GeS: return .i32LtS
            case .i32GeU: return .i32LtU
            case .i64Eq: return .i64Ne
            case .i64Ne: return .i64Eq
            case .i64LtS: return .i64GeS
            case .i64LtU: return .i64GeU
            case .i64GtS: return .i64LeS
            case .i64GtU: return .i64LeU
            case .i64LeS: return .i64GtS
            case .i64LeU: return .i64GtU
            case .i64GeS: return .i64LtS
            case .i64GeU: return .i64LtU
            }
        }

        /// The comparison that holds exactly when this one does with its
        /// operands exchanged (`a < b` is `b > a`).
        ///
        /// Used when the value travelling in the accumulator is the comparison's
        /// *right* operand: the accumulator forms only read it on the left, so
        /// the translator swaps the operands and the predicate instead of
        /// doubling the opcode family. Exact for integers -- unlike floats,
        /// where NaN makes no such rewrite available.
        var swapped: FusedCmpKind {
            switch self {
            case .i32Eq: return .i32Eq
            case .i32Ne: return .i32Ne
            case .i32LtS: return .i32GtS
            case .i32LtU: return .i32GtU
            case .i32GtS: return .i32LtS
            case .i32GtU: return .i32LtU
            case .i32LeS: return .i32GeS
            case .i32LeU: return .i32GeU
            case .i32GeS: return .i32LeS
            case .i32GeU: return .i32LeU
            case .i64Eq: return .i64Eq
            case .i64Ne: return .i64Ne
            case .i64LtS: return .i64GtS
            case .i64LtU: return .i64GtU
            case .i64GtS: return .i64LtS
            case .i64GtU: return .i64LtU
            case .i64LeS: return .i64GeS
            case .i64LeU: return .i64GeU
            case .i64GeS: return .i64LeS
            case .i64GeU: return .i64LeU
            }
        }

        /// The value type of this comparison's operands.
        var operandType: ValueType {
            switch self {
            case .i32Eq, .i32Ne, .i32LtS, .i32LtU, .i32GtS, .i32GtU, .i32LeS, .i32LeU, .i32GeS,
                .i32GeU:
                return .i32
            case .i64Eq, .i64Ne, .i64LtS, .i64LtU, .i64GtS, .i64GtU, .i64LeS, .i64LeU, .i64GeS,
                .i64GeU:
                return .i64
            }
        }

        /// The accumulator form of the fused `brIf*`, whose left operand is
        /// `ireg` instead of a frame slot.
        var makeBrIfAcc: (Instruction.BrIfAccCmpOperand) -> Instruction {
            switch self {
            case .i32Eq: return Instruction.brIfI32EqAcc
            case .i32Ne: return Instruction.brIfI32NeAcc
            case .i32LtS: return Instruction.brIfI32LtSAcc
            case .i32LtU: return Instruction.brIfI32LtUAcc
            case .i32GtS: return Instruction.brIfI32GtSAcc
            case .i32GtU: return Instruction.brIfI32GtUAcc
            case .i32LeS: return Instruction.brIfI32LeSAcc
            case .i32LeU: return Instruction.brIfI32LeUAcc
            case .i32GeS: return Instruction.brIfI32GeSAcc
            case .i32GeU: return Instruction.brIfI32GeUAcc
            case .i64Eq: return Instruction.brIfI64EqAcc
            case .i64Ne: return Instruction.brIfI64NeAcc
            case .i64LtS: return Instruction.brIfI64LtSAcc
            case .i64LtU: return Instruction.brIfI64LtUAcc
            case .i64GtS: return Instruction.brIfI64GtSAcc
            case .i64GtU: return Instruction.brIfI64GtUAcc
            case .i64LeS: return Instruction.brIfI64LeSAcc
            case .i64LeU: return Instruction.brIfI64LeUAcc
            case .i64GeS: return Instruction.brIfI64GeSAcc
            case .i64GeU: return Instruction.brIfI64GeUAcc
            }
        }

        /// The accumulator-and-immediate form of the fused `brIf*`: the left
        /// operand is `ireg` and the right one a constant in the instruction, so
        /// neither is read from a frame slot (issue 031).
        var makeBrIfAccImm: (Instruction.BrIfAccCmpImmOperand) -> Instruction {
            switch self {
            case .i32Eq: return Instruction.brIfI32EqAccImm
            case .i32Ne: return Instruction.brIfI32NeAccImm
            case .i32LtS: return Instruction.brIfI32LtSAccImm
            case .i32LtU: return Instruction.brIfI32LtUAccImm
            case .i32GtS: return Instruction.brIfI32GtSAccImm
            case .i32GtU: return Instruction.brIfI32GtUAccImm
            case .i32LeS: return Instruction.brIfI32LeSAccImm
            case .i32LeU: return Instruction.brIfI32LeUAccImm
            case .i32GeS: return Instruction.brIfI32GeSAccImm
            case .i32GeU: return Instruction.brIfI32GeUAccImm
            case .i64Eq: return Instruction.brIfI64EqAccImm
            case .i64Ne: return Instruction.brIfI64NeAccImm
            case .i64LtS: return Instruction.brIfI64LtSAccImm
            case .i64LtU: return Instruction.brIfI64LtUAccImm
            case .i64GtS: return Instruction.brIfI64GtSAccImm
            case .i64GtU: return Instruction.brIfI64GtUAccImm
            case .i64LeS: return Instruction.brIfI64LeSAccImm
            case .i64LeU: return Instruction.brIfI64LeUAccImm
            case .i64GeS: return Instruction.brIfI64GeSAccImm
            case .i64GeU: return Instruction.brIfI64GeUAccImm
            }
        }

        /// The fused `brIf*` instruction taking `BrIfCmpOperand`.
        var makeBrIf: (Instruction.BrIfCmpOperand) -> Instruction {
            switch self {
            case .i32Eq: return Instruction.brIfI32Eq
            case .i32Ne: return Instruction.brIfI32Ne
            case .i32LtS: return Instruction.brIfI32LtS
            case .i32LtU: return Instruction.brIfI32LtU
            case .i32GtS: return Instruction.brIfI32GtS
            case .i32GtU: return Instruction.brIfI32GtU
            case .i32LeS: return Instruction.brIfI32LeS
            case .i32LeU: return Instruction.brIfI32LeU
            case .i32GeS: return Instruction.brIfI32GeS
            case .i32GeU: return Instruction.brIfI32GeU
            case .i64Eq: return Instruction.brIfI64Eq
            case .i64Ne: return Instruction.brIfI64Ne
            case .i64LtS: return Instruction.brIfI64LtS
            case .i64LtU: return Instruction.brIfI64LtU
            case .i64GtS: return Instruction.brIfI64GtS
            case .i64GtU: return Instruction.brIfI64GtU
            case .i64LeS: return Instruction.brIfI64LeS
            case .i64LeU: return Instruction.brIfI64LeU
            case .i64GeS: return Instruction.brIfI64GeS
            case .i64GeU: return Instruction.brIfI64GeU
            }
        }

        /// The fused `select` whose condition is this comparison of two frame
        /// slots, as a factory over the result register (issue 049).
        ///
        /// Only `Eq`, `LtS` and `LtU` have an opcode of their own per type. A
        /// fused `select` carries *both* candidates in its immediate, so the
        /// other seven predicates are reached by exchanging the candidates (the
        /// ``complement``) and/or the comparison's operands (the
        /// ``swappedOperands``) rather than by seven more opcodes:
        ///
        /// - `a != b` is `a == b` with the candidates exchanged;
        /// - `a > b` is `b < a`;
        /// - `a >= b` is `a < b` with the candidates exchanged;
        /// - `a <= b` is `b < a` with the candidates exchanged.
        ///
        /// Both rewrites are exact for integers, where the boolean is 0 or 1 and
        /// the complement of a comparison is another comparison; float
        /// comparisons have no such family, for the NaN reason ``brIfCmpOps``
        /// records.
        func makeSelect(lhs: VReg, rhs: VReg, onTrue: VReg, onFalse: VReg) -> (VReg) -> Instruction {
            switch self {
            case .i32Eq:
                return { .selectI32Eq(.init(result: $0, lhs: lhs, rhs: rhs, onTrue: onTrue, onFalse: onFalse)) }
            case .i32LtS:
                return { .selectI32LtS(.init(result: $0, lhs: lhs, rhs: rhs, onTrue: onTrue, onFalse: onFalse)) }
            case .i32LtU:
                return { .selectI32LtU(.init(result: $0, lhs: lhs, rhs: rhs, onTrue: onTrue, onFalse: onFalse)) }
            case .i64Eq:
                return { .selectI64Eq(.init(result: $0, lhs: lhs, rhs: rhs, onTrue: onTrue, onFalse: onFalse)) }
            case .i64LtS:
                return { .selectI64LtS(.init(result: $0, lhs: lhs, rhs: rhs, onTrue: onTrue, onFalse: onFalse)) }
            case .i64LtU:
                return { .selectI64LtU(.init(result: $0, lhs: lhs, rhs: rhs, onTrue: onTrue, onFalse: onFalse)) }
            case .i32Ne:
                return Self.i32Eq.makeSelect(lhs: lhs, rhs: rhs, onTrue: onFalse, onFalse: onTrue)
            case .i64Ne:
                return Self.i64Eq.makeSelect(lhs: lhs, rhs: rhs, onTrue: onFalse, onFalse: onTrue)
            case .i32GtS:
                return Self.i32LtS.makeSelect(lhs: rhs, rhs: lhs, onTrue: onTrue, onFalse: onFalse)
            case .i32GtU:
                return Self.i32LtU.makeSelect(lhs: rhs, rhs: lhs, onTrue: onTrue, onFalse: onFalse)
            case .i64GtS:
                return Self.i64LtS.makeSelect(lhs: rhs, rhs: lhs, onTrue: onTrue, onFalse: onFalse)
            case .i64GtU:
                return Self.i64LtU.makeSelect(lhs: rhs, rhs: lhs, onTrue: onTrue, onFalse: onFalse)
            case .i32GeS:
                return Self.i32LtS.makeSelect(lhs: lhs, rhs: rhs, onTrue: onFalse, onFalse: onTrue)
            case .i32GeU:
                return Self.i32LtU.makeSelect(lhs: lhs, rhs: rhs, onTrue: onFalse, onFalse: onTrue)
            case .i64GeS:
                return Self.i64LtS.makeSelect(lhs: lhs, rhs: rhs, onTrue: onFalse, onFalse: onTrue)
            case .i64GeU:
                return Self.i64LtU.makeSelect(lhs: lhs, rhs: rhs, onTrue: onFalse, onFalse: onTrue)
            case .i32LeS:
                return Self.i32LtS.makeSelect(lhs: rhs, rhs: lhs, onTrue: onFalse, onFalse: onTrue)
            case .i32LeU:
                return Self.i32LtU.makeSelect(lhs: rhs, rhs: lhs, onTrue: onFalse, onFalse: onTrue)
            case .i64LeS:
                return Self.i64LtS.makeSelect(lhs: rhs, rhs: lhs, onTrue: onFalse, onFalse: onTrue)
            case .i64LeU:
                return Self.i64LtU.makeSelect(lhs: rhs, rhs: lhs, onTrue: onFalse, onFalse: onTrue)
            }
        }

        /// The fused `select` whose condition is this comparison against a
        /// constant (issue 049).
        ///
        /// Five predicates per type here rather than ``makeSelect``'s three: the
        /// constant is baked in as the *right* operand, so the operand exchange
        /// is unavailable and each direction of an ordering needs its own
        /// opcode. Only the candidate exchange applies.
        func makeSelectImm(lhs: VReg, imm: Int32, onTrue: VReg, onFalse: VReg) -> (VReg) -> Instruction {
            switch self {
            case .i32Eq:
                return { .selectI32EqImm(.init(result: $0, lhs: lhs, imm: imm, onTrue: onTrue, onFalse: onFalse)) }
            case .i32LtS:
                return { .selectI32LtSImm(.init(result: $0, lhs: lhs, imm: imm, onTrue: onTrue, onFalse: onFalse)) }
            case .i32LtU:
                return { .selectI32LtUImm(.init(result: $0, lhs: lhs, imm: imm, onTrue: onTrue, onFalse: onFalse)) }
            case .i32GtS:
                return { .selectI32GtSImm(.init(result: $0, lhs: lhs, imm: imm, onTrue: onTrue, onFalse: onFalse)) }
            case .i32GtU:
                return { .selectI32GtUImm(.init(result: $0, lhs: lhs, imm: imm, onTrue: onTrue, onFalse: onFalse)) }
            case .i64Eq:
                return { .selectI64EqImm(.init(result: $0, lhs: lhs, imm: imm, onTrue: onTrue, onFalse: onFalse)) }
            case .i64LtS:
                return { .selectI64LtSImm(.init(result: $0, lhs: lhs, imm: imm, onTrue: onTrue, onFalse: onFalse)) }
            case .i64LtU:
                return { .selectI64LtUImm(.init(result: $0, lhs: lhs, imm: imm, onTrue: onTrue, onFalse: onFalse)) }
            case .i64GtS:
                return { .selectI64GtSImm(.init(result: $0, lhs: lhs, imm: imm, onTrue: onTrue, onFalse: onFalse)) }
            case .i64GtU:
                return { .selectI64GtUImm(.init(result: $0, lhs: lhs, imm: imm, onTrue: onTrue, onFalse: onFalse)) }
            case .i32Ne:
                return Self.i32Eq.makeSelectImm(lhs: lhs, imm: imm, onTrue: onFalse, onFalse: onTrue)
            case .i64Ne:
                return Self.i64Eq.makeSelectImm(lhs: lhs, imm: imm, onTrue: onFalse, onFalse: onTrue)
            case .i32GeS:
                return Self.i32LtS.makeSelectImm(lhs: lhs, imm: imm, onTrue: onFalse, onFalse: onTrue)
            case .i32GeU:
                return Self.i32LtU.makeSelectImm(lhs: lhs, imm: imm, onTrue: onFalse, onFalse: onTrue)
            case .i64GeS:
                return Self.i64LtS.makeSelectImm(lhs: lhs, imm: imm, onTrue: onFalse, onFalse: onTrue)
            case .i64GeU:
                return Self.i64LtU.makeSelectImm(lhs: lhs, imm: imm, onTrue: onFalse, onFalse: onTrue)
            case .i32LeS:
                return Self.i32GtS.makeSelectImm(lhs: lhs, imm: imm, onTrue: onFalse, onFalse: onTrue)
            case .i32LeU:
                return Self.i32GtU.makeSelectImm(lhs: lhs, imm: imm, onTrue: onFalse, onFalse: onTrue)
            case .i64LeS:
                return Self.i64GtS.makeSelectImm(lhs: lhs, imm: imm, onTrue: onFalse, onFalse: onTrue)
            case .i64LeU:
                return Self.i64GtU.makeSelectImm(lhs: lhs, imm: imm, onTrue: onFalse, onFalse: onTrue)
            }
        }

        /// The comparison that holds exactly when this one does with its
        /// operands exchanged (`a < b` becomes `b > a`).
        ///
        /// Used to reach the right-immediate form when the *constant* is the
        /// left operand: `c < x` is emitted as `x > c`. Unlike ``complement``
        /// this is only ever applied to integer comparisons, where it is exact.
        var swappedOperands: FusedCmpKind {
            switch self {
            case .i32Eq: return .i32Eq
            case .i32Ne: return .i32Ne
            case .i32LtS: return .i32GtS
            case .i32LtU: return .i32GtU
            case .i32GtS: return .i32LtS
            case .i32GtU: return .i32LtU
            case .i32LeS: return .i32GeS
            case .i32LeU: return .i32GeU
            case .i32GeS: return .i32LeS
            case .i32GeU: return .i32LeU
            case .i64Eq: return .i64Eq
            case .i64Ne: return .i64Ne
            case .i64LtS: return .i64GtS
            case .i64LtU: return .i64GtU
            case .i64GtS: return .i64LtS
            case .i64GtU: return .i64LtU
            case .i64LeS: return .i64GeS
            case .i64LeU: return .i64GeU
            case .i64GeS: return .i64LeS
            case .i64GeU: return .i64LeU
            }
        }


        /// The standalone comparison-with-a-constant instruction taking
        /// `BinaryImmOperand`.
        var makeCmpImm: (Instruction.BinaryImmOperand) -> Instruction {
            switch self {
            case .i32Eq: return Instruction.i32EqImm
            case .i32Ne: return Instruction.i32NeImm
            case .i32LtS: return Instruction.i32LtSImm
            case .i32LtU: return Instruction.i32LtUImm
            case .i32GtS: return Instruction.i32GtSImm
            case .i32GtU: return Instruction.i32GtUImm
            case .i32LeS: return Instruction.i32LeSImm
            case .i32LeU: return Instruction.i32LeUImm
            case .i32GeS: return Instruction.i32GeSImm
            case .i32GeU: return Instruction.i32GeUImm
            case .i64Eq: return Instruction.i64EqImm
            case .i64Ne: return Instruction.i64NeImm
            case .i64LtS: return Instruction.i64LtSImm
            case .i64LtU: return Instruction.i64LtUImm
            case .i64GtS: return Instruction.i64GtSImm
            case .i64GtU: return Instruction.i64GtUImm
            case .i64LeS: return Instruction.i64LeSImm
            case .i64LeU: return Instruction.i64LeUImm
            case .i64GeS: return Instruction.i64GeSImm
            case .i64GeU: return Instruction.i64GeUImm
            }
        }

        /// The fused compare-with-a-constant + branch instruction taking
        /// `BrIfCmpImmOperand`.
        var makeBrIfImm: (Instruction.BrIfCmpImmOperand) -> Instruction {
            switch self {
            case .i32Eq: return Instruction.brIfI32EqImm
            case .i32Ne: return Instruction.brIfI32NeImm
            case .i32LtS: return Instruction.brIfI32LtSImm
            case .i32LtU: return Instruction.brIfI32LtUImm
            case .i32GtS: return Instruction.brIfI32GtSImm
            case .i32GtU: return Instruction.brIfI32GtUImm
            case .i32LeS: return Instruction.brIfI32LeSImm
            case .i32LeU: return Instruction.brIfI32LeUImm
            case .i32GeS: return Instruction.brIfI32GeSImm
            case .i32GeU: return Instruction.brIfI32GeUImm
            case .i64Eq: return Instruction.brIfI64EqImm
            case .i64Ne: return Instruction.brIfI64NeImm
            case .i64LtS: return Instruction.brIfI64LtSImm
            case .i64LtU: return Instruction.brIfI64LtUImm
            case .i64GtS: return Instruction.brIfI64GtSImm
            case .i64GtU: return Instruction.brIfI64GtUImm
            case .i64LeS: return Instruction.brIfI64LeSImm
            case .i64LeU: return Instruction.brIfI64LeUImm
            case .i64GeS: return Instruction.brIfI64GeSImm
            case .i64GeU: return Instruction.brIfI64GeUImm
            }
        }
    }

    /// An integer arithmetic / bitwise / shift operation that has an
    /// immediate-operand form (`i32AddImm`, `i64ShrUImm`, ...).
    ///
    /// `sub` is not a member: the translator rewrites `x - c` into `x + (-c)`,
    /// so no `*SubImm` opcode exists. See ``immediateBinaryForm(type:immOp:lhs:rhs:)``.
    fileprivate enum IntBinImmOp {
        case add, mul, and, or, xor, shl, shrS, shrU, rotl, rotr

        /// Whether `a op b` and `b op a` are the same operation, i.e. whether a
        /// constant *left* operand can be moved to the immediate position.
        ///
        /// (Measured over the benchmark corpus this never fires: LLVM already
        /// canonicalises a commutative operation's constant to the right. It is
        /// here for hand-written and non-LLVM guests.)
        var isCommutative: Bool {
            switch self {
            case .add, .mul, .and, .or, .xor: return true
            case .shl, .shrS, .shrU, .rotl, .rotr: return false
            }
        }

        /// The two-operation-superinstruction spelling of this operation.
        ///
        /// Not always the operation the *source* had: `x - c` is emitted as
        /// `x + (-c)`, so a superinstruction folding it has to be an `add` over
        /// the negated constant. Recording the source's `sub` here instead
        /// silently compiles `x - (-c)`, which is how `execute/word-count`
        /// turned into an infinite loop.
        var binBinOp: BinBinOp {
            switch self {
            case .add: return .add
            case .mul: return .mul
            case .and: return .and
            case .or: return .or
            case .xor: return .xor
            case .shl: return .shl
            case .shrS: return .shrS
            case .shrU: return .shrU
            case .rotl: return .rotl
            case .rotr: return .rotr
            }
        }
    }

    /// The accumulator-producing form of the immediate-operand instruction for
    /// `type` and `op`, i.e. `ireg = sp[lhs] <op> imm`.
    ///
    /// `nil` for a type that has no immediate forms (floats). Only the
    /// producing form exists; see ``AccBinaryImmOperand``.
    fileprivate static func accBinaryImmInstruction(
        _ type: ValueType, _ op: IntBinImmOp
    ) -> ((Instruction.AccBinaryImmOperand) -> Instruction)? {
        switch (type, op) {
        case (.i32, .add): return Instruction.i32AddImmToAcc
        case (.i32, .mul): return Instruction.i32MulImmToAcc
        case (.i32, .and): return Instruction.i32AndImmToAcc
        case (.i32, .or): return Instruction.i32OrImmToAcc
        case (.i32, .xor): return Instruction.i32XorImmToAcc
        case (.i32, .shl): return Instruction.i32ShlImmToAcc
        case (.i32, .shrS): return Instruction.i32ShrSImmToAcc
        case (.i32, .shrU): return Instruction.i32ShrUImmToAcc
        case (.i32, .rotl): return Instruction.i32RotlImmToAcc
        case (.i32, .rotr): return Instruction.i32RotrImmToAcc
        case (.i64, .add): return Instruction.i64AddImmToAcc
        case (.i64, .mul): return Instruction.i64MulImmToAcc
        case (.i64, .and): return Instruction.i64AndImmToAcc
        case (.i64, .or): return Instruction.i64OrImmToAcc
        case (.i64, .xor): return Instruction.i64XorImmToAcc
        case (.i64, .shl): return Instruction.i64ShlImmToAcc
        case (.i64, .shrS): return Instruction.i64ShrSImmToAcc
        case (.i64, .shrU): return Instruction.i64ShrUImmToAcc
        case (.i64, .rotl): return Instruction.i64RotlImmToAcc
        case (.i64, .rotr): return Instruction.i64RotrImmToAcc
        default: return nil
        }
    }

    /// The "slot and accumulator" form of the immediate-operand instruction for
    /// `type` and `op`, i.e. `sp[result] = ireg = sp[lhs] <op> imm` (issue 031).
    ///
    /// The commonest producer in the corpus: a counter or index in a local,
    /// bumped by a constant, read by the branch that closes the loop.
    fileprivate static func accBinaryImmAndSlotInstruction(
        _ type: ValueType, _ op: IntBinImmOp
    ) -> ((Instruction.BinaryImmOperand) -> Instruction)? {
        switch (type, op) {
        case (.i32, .add): return Instruction.i32AddImmToAccAndSlot
        case (.i32, .mul): return Instruction.i32MulImmToAccAndSlot
        case (.i32, .and): return Instruction.i32AndImmToAccAndSlot
        case (.i32, .or): return Instruction.i32OrImmToAccAndSlot
        case (.i32, .xor): return Instruction.i32XorImmToAccAndSlot
        case (.i32, .shl): return Instruction.i32ShlImmToAccAndSlot
        case (.i32, .shrS): return Instruction.i32ShrSImmToAccAndSlot
        case (.i32, .shrU): return Instruction.i32ShrUImmToAccAndSlot
        case (.i32, .rotl): return Instruction.i32RotlImmToAccAndSlot
        case (.i32, .rotr): return Instruction.i32RotrImmToAccAndSlot
        case (.i64, .add): return Instruction.i64AddImmToAccAndSlot
        case (.i64, .mul): return Instruction.i64MulImmToAccAndSlot
        case (.i64, .and): return Instruction.i64AndImmToAccAndSlot
        case (.i64, .or): return Instruction.i64OrImmToAccAndSlot
        case (.i64, .xor): return Instruction.i64XorImmToAccAndSlot
        case (.i64, .shl): return Instruction.i64ShlImmToAccAndSlot
        case (.i64, .shrS): return Instruction.i64ShrSImmToAccAndSlot
        case (.i64, .shrU): return Instruction.i64ShrUImmToAccAndSlot
        case (.i64, .rotl): return Instruction.i64RotlImmToAccAndSlot
        case (.i64, .rotr): return Instruction.i64RotrImmToAccAndSlot
        default: return nil
        }
    }

    /// The immediate-operand instruction for `type` and `op`.
    fileprivate static func intBinImmInstruction(
        _ type: ValueType, _ op: IntBinImmOp
    ) -> (Instruction.BinaryImmOperand) -> Instruction {
        switch (type, op) {
        case (.i32, .add): return Instruction.i32AddImm
        case (.i32, .mul): return Instruction.i32MulImm
        case (.i32, .and): return Instruction.i32AndImm
        case (.i32, .or): return Instruction.i32OrImm
        case (.i32, .xor): return Instruction.i32XorImm
        case (.i32, .shl): return Instruction.i32ShlImm
        case (.i32, .shrS): return Instruction.i32ShrSImm
        case (.i32, .shrU): return Instruction.i32ShrUImm
        case (.i32, .rotl): return Instruction.i32RotlImm
        case (.i32, .rotr): return Instruction.i32RotrImm
        case (.i64, .add): return Instruction.i64AddImm
        case (.i64, .mul): return Instruction.i64MulImm
        case (.i64, .and): return Instruction.i64AndImm
        case (.i64, .or): return Instruction.i64OrImm
        case (.i64, .xor): return Instruction.i64XorImm
        case (.i64, .shl): return Instruction.i64ShlImm
        case (.i64, .shrS): return Instruction.i64ShrSImm
        case (.i64, .shrU): return Instruction.i64ShrUImm
        case (.i64, .rotl): return Instruction.i64RotlImm
        case (.i64, .rotr): return Instruction.i64RotrImm
        default:
            preconditionFailure("Internal consistency error: no immediate-operand instruction for \(type) \(op)")
        }
    }

    /// A float comparison that the ISA has fused compare+branch forms for.
    ///
    /// Unlike ``FusedCmpKind`` there is no `complement`: NaN makes both `a < b`
    /// and `a >= b` false, so the `br_if_not` form of a float comparison is not
    /// another float comparison. The branch polarity is instead part of the
    /// opcode, and ``makeBrIf(polarity:lhs:rhs:offset:)`` picks it.
    fileprivate enum FusedFCmpKind {
        case f32Eq, f32Ne, f32Lt, f32Gt, f32Le, f32Ge
        case f64Eq, f64Ne, f64Lt, f64Gt, f64Le, f64Ge

        /// The fused branch for this comparison at the given branch polarity.
        ///
        /// Three rewrites happen here, all of them exact under NaN:
        /// - `ne` is the exact complement of `eq` (`f64.ne` *is* `!(a == b)`),
        ///   so the two swap places between the polarities;
        /// - `a > b` is `b < a` and `a >= b` is `b <= a`, so `gt`/`ge` are
        ///   `lt`/`le` with the operands swapped (wasmi does the same);
        /// - `lt`/`le` at `ifFalse` use the dedicated `brIfNot*` opcodes rather
        ///   than being flipped to `ge`/`gt`, which would differ on NaN.
        func makeBrIf(
            polarity: FusedBranchPolarity, lhs: VReg, rhs: VReg, offset: BrOffset
        ) -> Instruction {
            /// `(instruction, swapOperands)` for this (comparison, polarity).
            let make: (Instruction.BrIfCmpOperand) -> Instruction
            let swapped: Bool
            switch (self, polarity) {
            case (.f32Eq, .ifTrue), (.f32Ne, .ifFalse): (make, swapped) = (Instruction.brIfF32Eq, false)
            case (.f32Eq, .ifFalse), (.f32Ne, .ifTrue): (make, swapped) = (Instruction.brIfF32Ne, false)
            case (.f32Lt, .ifTrue): (make, swapped) = (Instruction.brIfF32Lt, false)
            case (.f32Lt, .ifFalse): (make, swapped) = (Instruction.brIfNotF32Lt, false)
            case (.f32Gt, .ifTrue): (make, swapped) = (Instruction.brIfF32Lt, true)
            case (.f32Gt, .ifFalse): (make, swapped) = (Instruction.brIfNotF32Lt, true)
            case (.f32Le, .ifTrue): (make, swapped) = (Instruction.brIfF32Le, false)
            case (.f32Le, .ifFalse): (make, swapped) = (Instruction.brIfNotF32Le, false)
            case (.f32Ge, .ifTrue): (make, swapped) = (Instruction.brIfF32Le, true)
            case (.f32Ge, .ifFalse): (make, swapped) = (Instruction.brIfNotF32Le, true)
            case (.f64Eq, .ifTrue), (.f64Ne, .ifFalse): (make, swapped) = (Instruction.brIfF64Eq, false)
            case (.f64Eq, .ifFalse), (.f64Ne, .ifTrue): (make, swapped) = (Instruction.brIfF64Ne, false)
            case (.f64Lt, .ifTrue): (make, swapped) = (Instruction.brIfF64Lt, false)
            case (.f64Lt, .ifFalse): (make, swapped) = (Instruction.brIfNotF64Lt, false)
            case (.f64Gt, .ifTrue): (make, swapped) = (Instruction.brIfF64Lt, true)
            case (.f64Gt, .ifFalse): (make, swapped) = (Instruction.brIfNotF64Lt, true)
            case (.f64Le, .ifTrue): (make, swapped) = (Instruction.brIfF64Le, false)
            case (.f64Le, .ifFalse): (make, swapped) = (Instruction.brIfNotF64Le, false)
            case (.f64Ge, .ifTrue): (make, swapped) = (Instruction.brIfF64Le, true)
            case (.f64Ge, .ifFalse): (make, swapped) = (Instruction.brIfNotF64Le, true)
            }
            return make(
                Instruction.BrIfCmpOperand(
                    lhs: swapped ? rhs : lhs, rhs: swapped ? lhs : rhs, offset: offset
                )
            )
        }

        /// The comparison that holds exactly when this one does with its
        /// operands exchanged (`a < b` is `b > a`).
        ///
        /// Exact under NaN, unlike a *complement*: an unordered pair makes both
        /// `a < b` and `b > a` false. Used when the value travelling in the
        /// float accumulator is the comparison's right operand -- the
        /// accumulator forms read it on the left only, so the translator swaps
        /// the operands and the predicate.
        var swapped: FusedFCmpKind {
            switch self {
            case .f32Eq: return .f32Eq
            case .f32Ne: return .f32Ne
            case .f32Lt: return .f32Gt
            case .f32Gt: return .f32Lt
            case .f32Le: return .f32Ge
            case .f32Ge: return .f32Le
            case .f64Eq: return .f64Eq
            case .f64Ne: return .f64Ne
            case .f64Lt: return .f64Gt
            case .f64Gt: return .f64Lt
            case .f64Le: return .f64Ge
            case .f64Ge: return .f64Le
            }
        }

        /// The value type of this comparison's operands.
        var operandType: ValueType {
            switch self {
            case .f32Eq, .f32Ne, .f32Lt, .f32Gt, .f32Le, .f32Ge: return .f32
            case .f64Eq, .f64Ne, .f64Lt, .f64Gt, .f64Le, .f64Ge: return .f64
            }
        }

        /// The fused branch whose **left** operand is the float accumulator, at
        /// the given branch polarity. `nil` for `f32`, which has no `freg`
        /// forms (see `FloatAccBinOpInfo` in the VM spec).
        ///
        /// No operand swap is available here -- the accumulated value is pinned
        /// on the left -- so `gt`/`ge` have opcodes of their own instead of
        /// being `lt`/`le` reversed. The only collapse left is `eq`/`ne`, which
        /// really are exact complements under NaN.
        func makeBrIfAcc(
            polarity: FusedBranchPolarity
        ) -> ((Instruction.BrIfAccCmpOperand) -> Instruction)? {
            switch (self, polarity) {
            case (.f64Eq, .ifTrue), (.f64Ne, .ifFalse): return Instruction.brIfF64EqAcc
            case (.f64Eq, .ifFalse), (.f64Ne, .ifTrue): return Instruction.brIfF64NeAcc
            case (.f64Lt, .ifTrue): return Instruction.brIfF64LtAcc
            case (.f64Lt, .ifFalse): return Instruction.brIfNotF64LtAcc
            case (.f64Le, .ifTrue): return Instruction.brIfF64LeAcc
            case (.f64Le, .ifFalse): return Instruction.brIfNotF64LeAcc
            case (.f64Gt, .ifTrue): return Instruction.brIfF64GtAcc
            case (.f64Gt, .ifFalse): return Instruction.brIfNotF64GtAcc
            case (.f64Ge, .ifTrue): return Instruction.brIfF64GeAcc
            case (.f64Ge, .ifFalse): return Instruction.brIfNotF64GeAcc
            case (.f32Eq, _), (.f32Ne, _), (.f32Lt, _), (.f32Gt, _), (.f32Le, _), (.f32Ge, _):
                return nil
            }
        }
    }

    /// The operand width of a fused `and`+branch (`brIf{Not}{I32,I64}And`).
    ///
    /// The 32-bit form is not usable for a 64-bit `and`: it reads only the low
    /// half of the slot, and `0x1_0000_0000 & 0x1_0000_0000` is non-zero with a
    /// zero low half.
    fileprivate enum FusedAndWidth {
        case i32, i64

        /// The fused branch for this width at the given branch polarity.
        func makeBrIf(
            polarity: FusedBranchPolarity, lhs: VReg, rhs: VReg, offset: BrOffset
        ) -> Instruction {
            let operand = Instruction.BrIfCmpOperand(lhs: lhs, rhs: rhs, offset: offset)
            switch (self, polarity) {
            case (.i32, .ifTrue): return Instruction.brIfI32And(operand)
            case (.i32, .ifFalse): return Instruction.brIfNotI32And(operand)
            case (.i64, .ifTrue): return Instruction.brIfI64And(operand)
            case (.i64, .ifFalse): return Instruction.brIfNotI64And(operand)
            }
        }

        /// The bit test with its left operand in the accumulator (issue 031).
        func makeBrIfAcc(
            polarity: FusedBranchPolarity, rhs: VReg, offset: BrOffset
        ) -> Instruction {
            let operand = Instruction.BrIfAccCmpOperand(rhs: rhs, offset: offset)
            switch (self, polarity) {
            case (.i32, .ifTrue): return Instruction.brIfI32AndAcc(operand)
            case (.i32, .ifFalse): return Instruction.brIfNotI32AndAcc(operand)
            case (.i64, .ifTrue): return Instruction.brIfI64AndAcc(operand)
            case (.i64, .ifFalse): return Instruction.brIfNotI64AndAcc(operand)
            }
        }

        /// The bit test with its left operand in the accumulator and the mask in
        /// the instruction: no frame slot at all (issue 031).
        func makeBrIfAccImm(
            polarity: FusedBranchPolarity, imm: Int32, offset: BrOffset
        ) -> Instruction {
            let operand = Instruction.BrIfAccCmpImmOperand(imm: imm, offset: offset)
            switch (self, polarity) {
            case (.i32, .ifTrue): return Instruction.brIfI32AndAccImm(operand)
            case (.i32, .ifFalse): return Instruction.brIfNotI32AndAccImm(operand)
            case (.i64, .ifTrue): return Instruction.brIfI64AndAccImm(operand)
            case (.i64, .ifFalse): return Instruction.brIfNotI64AndAccImm(operand)
            }
        }

        /// The same, with the mask as an instruction immediate.
        func makeBrIfImm(
            polarity: FusedBranchPolarity, lhs: VReg, imm: Int32, offset: BrOffset
        ) -> Instruction {
            let operand = Instruction.BrIfCmpImmOperand(lhs: lhs, imm: imm, offset: offset)
            switch (self, polarity) {
            case (.i32, .ifTrue): return Instruction.brIfI32AndImm(operand)
            case (.i32, .ifFalse): return Instruction.brIfNotI32AndImm(operand)
            case (.i64, .ifTrue): return Instruction.brIfI64AndImm(operand)
            case (.i64, .ifFalse): return Instruction.brIfNotI64AndImm(operand)
            }
        }
    }

    /// A binary operation that participates in the two-operation
    /// superinstructions (`f64MulAdd`, `i32ShlAdd` and friends).
    ///
    /// Floats only ever use `add`/`sub`/`mul`; the remaining cases are the
    /// integer operations. `div`/`rem` are absent on purpose -- they can trap.
    fileprivate enum BinBinOp {
        case add, sub, mul
        /// Float division. No superinstruction pairs with it -- issue 019 found
        /// none in the suite -- but it is an accumulator chain link in every
        /// float workload that computes a reciprocal, so it needs a case here.
        case div
        case and, or, xor, shl, shrS, shrU, rotl, rotr

        /// Whether `a op b` and `b op a` are the same operation.
        ///
        /// Used when the intermediate is the *right* operand of the consumer:
        /// the superinstruction normally computes `(x op1 y) op2 z`, so a
        /// `z op2 (x op1 y)` can be expressed by swapping exactly when `op2`
        /// commutes. IEEE-754 addition and multiplication commute (including
        /// for signed zeroes and infinities; a NaN result is nondeterministic
        /// in Wasm, so the payload is free either way), and so do the integer
        /// `add`/`mul`/`and`/`or`/`xor`, which are exact. The rest -- `sub` and
        /// every shift and rotate, whose right operand is an *amount* -- need a
        /// reversed opcode, which only ``binBinInstruction(_:_:_:reversed:)``
        /// has for the shapes frequent enough to pay for one.
        var isCommutative: Bool {
            switch self {
            case .add, .mul, .and, .or, .xor: return true
            case .sub, .div, .shl, .shrS, .shrU, .rotl, .rotr: return false
            }
        }
    }

    /// The superinstruction computing `result = (x op1 y) op2 z` for `type`,
    /// or `result = z op2 (x op1 y)` when `reversed` is set.
    ///
    /// `nil` when the ISA has no opcode for this shape, which is the common
    /// case for integers: only the head of the measured pair distribution gets
    /// an opcode (see `Instruction.intBinBinOps` in the VM spec).
    fileprivate static func binBinInstruction(
        _ type: ValueType, _ op1: BinBinOp, _ op2: BinBinOp, reversed: Bool
    ) -> ((Instruction.BinBinOperand) -> Instruction)? {
        switch (type, op1, op2, reversed) {
        case (.f32, .add, .add, false): return Instruction.f32AddAdd
        case (.f32, .add, .sub, false): return Instruction.f32AddSub
        case (.f32, .add, .mul, false): return Instruction.f32AddMul
        case (.f32, .sub, .add, false): return Instruction.f32SubAdd
        case (.f32, .sub, .sub, false): return Instruction.f32SubSub
        case (.f32, .sub, .mul, false): return Instruction.f32SubMul
        case (.f32, .mul, .add, false): return Instruction.f32MulAdd
        case (.f32, .mul, .sub, false): return Instruction.f32MulSub
        case (.f32, .mul, .mul, false): return Instruction.f32MulMul
        case (.f64, .add, .add, false): return Instruction.f64AddAdd
        case (.f64, .add, .sub, false): return Instruction.f64AddSub
        case (.f64, .add, .mul, false): return Instruction.f64AddMul
        case (.f64, .sub, .add, false): return Instruction.f64SubAdd
        case (.f64, .sub, .sub, false): return Instruction.f64SubSub
        case (.f64, .sub, .mul, false): return Instruction.f64SubMul
        case (.f64, .mul, .add, false): return Instruction.f64MulAdd
        case (.f64, .mul, .sub, false): return Instruction.f64MulSub
        case (.f64, .mul, .mul, false): return Instruction.f64MulMul
        case (.i32, .shl, .add, false): return Instruction.i32ShlAdd
        case (.i32, .mul, .add, false): return Instruction.i32MulAdd
        case (.i32, .add, .add, false): return Instruction.i32AddAdd
        case (.i32, .and, .add, false): return Instruction.i32AndAdd
        case (.i32, .shrU, .and, false): return Instruction.i32ShrUAnd
        case (.i32, .or, .and, false): return Instruction.i32OrAnd
        case (.i32, .shrU, .add, false): return Instruction.i32ShrUAdd
        case (.i32, .sub, .and, false): return Instruction.i32SubAnd
        case (.i32, .shl, .or, false): return Instruction.i32ShlOr
        case (.i32, .add, .and, false): return Instruction.i32AddAnd
        case (.i32, .shrU, .or, false): return Instruction.i32ShrUOr
        case (.i32, .xor, .shrU, false): return Instruction.i32XorShrU
        case (.i32, .add, .sub, false): return Instruction.i32AddSub
        case (.i32, .xor, .shl, false): return Instruction.i32XorShl
        case (.i32, .sub, .add, false): return Instruction.i32SubAdd
        case (.i32, .and, .shl, false): return Instruction.i32AndShl
        case (.i64, .xor, .rotl, false): return Instruction.i64XorRotl
        case (.i64, .mul, .add, false): return Instruction.i64MulAdd
        case (.i64, .shl, .and, false): return Instruction.i64ShlAnd
        case (.i64, .and, .mul, false): return Instruction.i64AndMul
        case (.i64, .shl, .or, false): return Instruction.i64ShlOr
        case (.i64, .xor, .and, false): return Instruction.i64XorAnd
        case (.i64, .mul, .xor, false): return Instruction.i64MulXor
        case (.i64, .and, .xor, false): return Instruction.i64AndXor
        case (.i64, .rotl, .xor, false): return Instruction.i64RotlXor
        case (.i64, .sub, .and, false): return Instruction.i64SubAnd
        case (.i64, .xor, .xor, false): return Instruction.i64XorXor
        case (.i64, .or, .or, false): return Instruction.i64OrOr
        case (.i64, .shrU, .and, false): return Instruction.i64ShrUAnd
        case (.i64, .and, .and, false): return Instruction.i64AndAnd
        case (.i64, .xor, .mul, false): return Instruction.i64XorMul
        case (.i64, .xor, .shrU, false): return Instruction.i64XorShrU
        case (.i32, .mul, .sub, true): return Instruction.i32MulSubRev
        default: return nil
        }
    }


    /// The three accumulator forms of one integer binary operation (issue 012).
    ///
    /// See `IntAccBinOpInfo` in the VM spec for what the three do. `nil` for a
    /// float type: `freg` is stage 2.
    fileprivate struct AccBinaryForms {
        /// `ireg = sp[lhs] <op> sp[rhs]`
        let toAcc: (Instruction.AccBinaryOperand) -> Instruction
        /// `sp[result] = ireg <op> sp[operand]`
        let fromAcc: (Instruction.AccUnaryOperand) -> Instruction
        /// `ireg = ireg <op> sp[operand]`
        let inAcc: (Instruction.AccOperand) -> Instruction
        /// `sp[result] = ireg = ireg <op> sp[operand]` (issue 012 stage 1b)
        let fromAccToAcc: (Instruction.AccUnaryOperand) -> Instruction
        /// `sp[result] = ireg = sp[lhs] <op> sp[rhs]` (issue 031): the producer
        /// whose value is *also* read after the consumer that takes it out of
        /// `ireg`, so the frame slot stays written.
        let toAccAndSlot: (Instruction.BinaryOperand) -> Instruction
    }

    fileprivate static func accBinaryForms(_ type: ValueType, _ op: BinBinOp) -> AccBinaryForms? {
        switch (type, op) {
        case (.i32, .add):
            return AccBinaryForms(
                toAcc: Instruction.i32AddToAcc,
                fromAcc: Instruction.i32AddFromAcc,
                inAcc: Instruction.i32AddInAcc,
                fromAccToAcc: Instruction.i32AddFromAccToAcc,
                toAccAndSlot: Instruction.i32AddToAccAndSlot)
        case (.i32, .sub):
            return AccBinaryForms(
                toAcc: Instruction.i32SubToAcc,
                fromAcc: Instruction.i32SubFromAcc,
                inAcc: Instruction.i32SubInAcc,
                fromAccToAcc: Instruction.i32SubFromAccToAcc,
                toAccAndSlot: Instruction.i32SubToAccAndSlot)
        case (.i32, .mul):
            return AccBinaryForms(
                toAcc: Instruction.i32MulToAcc,
                fromAcc: Instruction.i32MulFromAcc,
                inAcc: Instruction.i32MulInAcc,
                fromAccToAcc: Instruction.i32MulFromAccToAcc,
                toAccAndSlot: Instruction.i32MulToAccAndSlot)
        case (.i32, .and):
            return AccBinaryForms(
                toAcc: Instruction.i32AndToAcc,
                fromAcc: Instruction.i32AndFromAcc,
                inAcc: Instruction.i32AndInAcc,
                fromAccToAcc: Instruction.i32AndFromAccToAcc,
                toAccAndSlot: Instruction.i32AndToAccAndSlot)
        case (.i32, .or):
            return AccBinaryForms(
                toAcc: Instruction.i32OrToAcc,
                fromAcc: Instruction.i32OrFromAcc,
                inAcc: Instruction.i32OrInAcc,
                fromAccToAcc: Instruction.i32OrFromAccToAcc,
                toAccAndSlot: Instruction.i32OrToAccAndSlot)
        case (.i32, .xor):
            return AccBinaryForms(
                toAcc: Instruction.i32XorToAcc,
                fromAcc: Instruction.i32XorFromAcc,
                inAcc: Instruction.i32XorInAcc,
                fromAccToAcc: Instruction.i32XorFromAccToAcc,
                toAccAndSlot: Instruction.i32XorToAccAndSlot)
        case (.i32, .shl):
            return AccBinaryForms(
                toAcc: Instruction.i32ShlToAcc,
                fromAcc: Instruction.i32ShlFromAcc,
                inAcc: Instruction.i32ShlInAcc,
                fromAccToAcc: Instruction.i32ShlFromAccToAcc,
                toAccAndSlot: Instruction.i32ShlToAccAndSlot)
        case (.i32, .shrS):
            return AccBinaryForms(
                toAcc: Instruction.i32ShrSToAcc,
                fromAcc: Instruction.i32ShrSFromAcc,
                inAcc: Instruction.i32ShrSInAcc,
                fromAccToAcc: Instruction.i32ShrSFromAccToAcc,
                toAccAndSlot: Instruction.i32ShrSToAccAndSlot)
        case (.i32, .shrU):
            return AccBinaryForms(
                toAcc: Instruction.i32ShrUToAcc,
                fromAcc: Instruction.i32ShrUFromAcc,
                inAcc: Instruction.i32ShrUInAcc,
                fromAccToAcc: Instruction.i32ShrUFromAccToAcc,
                toAccAndSlot: Instruction.i32ShrUToAccAndSlot)
        case (.i32, .rotl):
            return AccBinaryForms(
                toAcc: Instruction.i32RotlToAcc,
                fromAcc: Instruction.i32RotlFromAcc,
                inAcc: Instruction.i32RotlInAcc,
                fromAccToAcc: Instruction.i32RotlFromAccToAcc,
                toAccAndSlot: Instruction.i32RotlToAccAndSlot)
        case (.i32, .rotr):
            return AccBinaryForms(
                toAcc: Instruction.i32RotrToAcc,
                fromAcc: Instruction.i32RotrFromAcc,
                inAcc: Instruction.i32RotrInAcc,
                fromAccToAcc: Instruction.i32RotrFromAccToAcc,
                toAccAndSlot: Instruction.i32RotrToAccAndSlot)
        case (.i64, .add):
            return AccBinaryForms(
                toAcc: Instruction.i64AddToAcc,
                fromAcc: Instruction.i64AddFromAcc,
                inAcc: Instruction.i64AddInAcc,
                fromAccToAcc: Instruction.i64AddFromAccToAcc,
                toAccAndSlot: Instruction.i64AddToAccAndSlot)
        case (.i64, .sub):
            return AccBinaryForms(
                toAcc: Instruction.i64SubToAcc,
                fromAcc: Instruction.i64SubFromAcc,
                inAcc: Instruction.i64SubInAcc,
                fromAccToAcc: Instruction.i64SubFromAccToAcc,
                toAccAndSlot: Instruction.i64SubToAccAndSlot)
        case (.i64, .mul):
            return AccBinaryForms(
                toAcc: Instruction.i64MulToAcc,
                fromAcc: Instruction.i64MulFromAcc,
                inAcc: Instruction.i64MulInAcc,
                fromAccToAcc: Instruction.i64MulFromAccToAcc,
                toAccAndSlot: Instruction.i64MulToAccAndSlot)
        case (.i64, .and):
            return AccBinaryForms(
                toAcc: Instruction.i64AndToAcc,
                fromAcc: Instruction.i64AndFromAcc,
                inAcc: Instruction.i64AndInAcc,
                fromAccToAcc: Instruction.i64AndFromAccToAcc,
                toAccAndSlot: Instruction.i64AndToAccAndSlot)
        case (.i64, .or):
            return AccBinaryForms(
                toAcc: Instruction.i64OrToAcc,
                fromAcc: Instruction.i64OrFromAcc,
                inAcc: Instruction.i64OrInAcc,
                fromAccToAcc: Instruction.i64OrFromAccToAcc,
                toAccAndSlot: Instruction.i64OrToAccAndSlot)
        case (.i64, .xor):
            return AccBinaryForms(
                toAcc: Instruction.i64XorToAcc,
                fromAcc: Instruction.i64XorFromAcc,
                inAcc: Instruction.i64XorInAcc,
                fromAccToAcc: Instruction.i64XorFromAccToAcc,
                toAccAndSlot: Instruction.i64XorToAccAndSlot)
        case (.i64, .shl):
            return AccBinaryForms(
                toAcc: Instruction.i64ShlToAcc,
                fromAcc: Instruction.i64ShlFromAcc,
                inAcc: Instruction.i64ShlInAcc,
                fromAccToAcc: Instruction.i64ShlFromAccToAcc,
                toAccAndSlot: Instruction.i64ShlToAccAndSlot)
        case (.i64, .shrS):
            return AccBinaryForms(
                toAcc: Instruction.i64ShrSToAcc,
                fromAcc: Instruction.i64ShrSFromAcc,
                inAcc: Instruction.i64ShrSInAcc,
                fromAccToAcc: Instruction.i64ShrSFromAccToAcc,
                toAccAndSlot: Instruction.i64ShrSToAccAndSlot)
        case (.i64, .shrU):
            return AccBinaryForms(
                toAcc: Instruction.i64ShrUToAcc,
                fromAcc: Instruction.i64ShrUFromAcc,
                inAcc: Instruction.i64ShrUInAcc,
                fromAccToAcc: Instruction.i64ShrUFromAccToAcc,
                toAccAndSlot: Instruction.i64ShrUToAccAndSlot)
        case (.i64, .rotl):
            return AccBinaryForms(
                toAcc: Instruction.i64RotlToAcc,
                fromAcc: Instruction.i64RotlFromAcc,
                inAcc: Instruction.i64RotlInAcc,
                fromAccToAcc: Instruction.i64RotlFromAccToAcc,
                toAccAndSlot: Instruction.i64RotlToAccAndSlot)
        case (.i64, .rotr):
            return AccBinaryForms(
                toAcc: Instruction.i64RotrToAcc,
                fromAcc: Instruction.i64RotrFromAcc,
                inAcc: Instruction.i64RotrInAcc,
                fromAccToAcc: Instruction.i64RotrFromAccToAcc,
                toAccAndSlot: Instruction.i64RotrToAccAndSlot)
        default: return nil
        }
    }

    /// The accumulator forms of one `f64` binary operation (issue 012 stage 2).
    ///
    /// `nil` for every type but `f64`, and for `min`/`max`/`copysign`, which
    /// have none: see `FloatAccBinOpInfo` in the VM spec for why. The two
    /// reversed forms are `nil` for the commutative operations, which reach the
    /// "accumulator on the right" shape by swapping their operands instead.
    fileprivate struct FloatAccBinaryForms {
        /// `freg = sp[lhs] <op> sp[rhs]`
        let toAcc: (Instruction.AccBinaryOperand) -> Instruction
        /// `sp[result] = freg <op> sp[operand]`
        let fromAcc: (Instruction.AccUnaryOperand) -> Instruction
        /// `freg = freg <op> sp[operand]`
        let inAcc: (Instruction.AccOperand) -> Instruction
        /// `sp[result] = sp[operand] <op> freg`
        let fromAccRev: ((Instruction.AccUnaryOperand) -> Instruction)?
        /// `freg = sp[operand] <op> freg`
        let inAccRev: ((Instruction.AccOperand) -> Instruction)?
    }

    fileprivate static func floatAccBinaryForms(
        _ type: ValueType, _ op: BinBinOp
    ) -> FloatAccBinaryForms? {
        switch (type, op) {
        case (.f64, .add):
            return FloatAccBinaryForms(
                toAcc: Instruction.f64AddToAcc,
                fromAcc: Instruction.f64AddFromAcc,
                inAcc: Instruction.f64AddInAcc,
                fromAccRev: nil, inAccRev: nil)
        case (.f64, .mul):
            return FloatAccBinaryForms(
                toAcc: Instruction.f64MulToAcc,
                fromAcc: Instruction.f64MulFromAcc,
                inAcc: Instruction.f64MulInAcc,
                fromAccRev: nil, inAccRev: nil)
        case (.f64, .sub):
            return FloatAccBinaryForms(
                toAcc: Instruction.f64SubToAcc,
                fromAcc: Instruction.f64SubFromAcc,
                inAcc: Instruction.f64SubInAcc,
                fromAccRev: Instruction.f64SubFromAccRev,
                inAccRev: Instruction.f64SubInAccRev)
        case (.f64, .div):
            return FloatAccBinaryForms(
                toAcc: Instruction.f64DivToAcc,
                fromAcc: Instruction.f64DivFromAcc,
                inAcc: Instruction.f64DivInAcc,
                fromAccRev: Instruction.f64DivFromAccRev,
                inAccRev: Instruction.f64DivInAccRev)
        default: return nil
        }
    }

    /// The accumulator-producing form of a two-operation float
    /// superinstruction, `freg = (x <op1> y) <op2> z`.
    ///
    /// `nil` for `f32` and for every integer superinstruction. A pair the ISA
    /// folds is still preferred over an accumulator hand-off -- it removes the
    /// same round trip *and* a dispatch -- and this is what lets the *result*
    /// of the fold carry on into the next operation without a slot.
    fileprivate static func floatBinBinAccInstruction(
        _ type: ValueType, _ op1: BinBinOp, _ op2: BinBinOp
    ) -> ((Instruction.AccBinBinOperand) -> Instruction)? {
        switch (type, op1, op2) {
        case (.f64, .add, .add): return Instruction.f64AddAddToAcc
        case (.f64, .add, .sub): return Instruction.f64AddSubToAcc
        case (.f64, .add, .mul): return Instruction.f64AddMulToAcc
        case (.f64, .sub, .add): return Instruction.f64SubAddToAcc
        case (.f64, .sub, .sub): return Instruction.f64SubSubToAcc
        case (.f64, .sub, .mul): return Instruction.f64SubMulToAcc
        case (.f64, .mul, .add): return Instruction.f64MulAddToAcc
        case (.f64, .mul, .sub): return Instruction.f64MulSubToAcc
        case (.f64, .mul, .mul): return Instruction.f64MulMulToAcc
        default: return nil
        }
    }

    /// A just-emitted binary operation whose result can be kept in a register
    /// by folding it into the operation that consumes it.
    fileprivate struct BinaryEmission {
        let position: MetaProgramCounter
        let end: MetaProgramCounter
        let type: ValueType
        let op: BinBinOp
        let lhs: VReg
        let rhs: VReg
        /// Set when `rhs` is a constant this emission encoded into the
        /// instruction rather than reading from a slot (issue 003). A
        /// superinstruction has no immediate form, so a fold materializes the
        /// constant into a pool slot at that point -- and only then, which is
        /// what keeps the pool small for the immediates that are *not* folded.
        let rhsConstant: UntypedValue?
        let result: VReg
        /// An instruction that must be re-emitted at ``position`` before the
        /// superinstruction that replaces this emission.
        ///
        /// Set when this emission is an accumulator-consuming form: the value in
        /// `lhs` reaches it in a register, so ``position`` points at the
        /// *producer*, and rewinding there removes both. Re-emitting the
        /// producer in its plain, slot-writing form puts `lhs` back where the
        /// superinstruction expects it, so a superinstruction always wins over
        /// an accumulator hand-off -- it removes the same frame-slot round trip
        /// *and* a dispatch. `nil` for an ordinary emission.
        let prefix: (() -> Instruction)?
    }

    /// A just-emitted instruction whose result feeds a following conditional
    /// branch directly, and which can therefore be replaced by a fused
    /// compare+branch instruction.
    fileprivate enum FusableCondition {
        /// `result = lhs <kind> rhs`
        case compare(kind: FusedCmpKind, lhs: VReg, rhs: VReg)
        /// `result = lhs <kind> imm`, the right operand being a constant baked
        /// into the instruction rather than read from the constant pool.
        case compareImm(kind: FusedCmpKind, lhs: VReg, imm: Int32)
        /// `result = lhs <kind> rhs` for a float comparison
        case floatCompare(kind: FusedFCmpKind, lhs: VReg, rhs: VReg)
        /// `result = lhs & rhs`, tested against zero by the branch that pops it
        ///
        /// A bit test (`x & mask != 0`) is what LLVM emits for every bitset
        /// read and flag check, and the ISA has a dedicated branch for it. Both
        /// polarities are separate opcodes: the complement of `(x & y) != 0` is
        /// the same test with the branch inverted, not another bit test, so
        /// there is nothing to flip (see ``FusedAndWidth``).
        case and(width: FusedAndWidth, lhs: VReg, rhs: VReg)
        /// `result = lhs & imm`, tested against zero by the branch that pops
        /// it: the same bit test with the mask baked into the instruction.
        case andImm(width: FusedAndWidth, lhs: VReg, imm: Int32)
        /// `result = (input == 0)` for a 32-bit `input`
        case i32Eqz(input: VReg)
        /// `result = (input == 0)` for a 64-bit `input`
        case i64Eqz(input: VReg)
        /// `result = (inner == 0)`, i.e. an `i32.eqz` applied to another
        /// fusable condition.
        ///
        /// LLVM routinely emits `<cmp>; i32.eqz; if` for a `while` whose exit
        /// test is the comparison (mandelbrot's second unrolled escape check is
        /// exactly this shape). Recorded with the *comparison's* start position
        /// so that a following branch rewinds both instructions away and emits
        /// one fused branch of the opposite polarity.
        indirect case negated(FusableCondition)
    }

    /// The last emission, positioned, when it is a fusion candidate.
    fileprivate struct FusableEmission {
        /// The offset of the candidate's opcode slot.
        let position: MetaProgramCounter
        /// The insertion point right after the candidate's last slot.
        let end: MetaProgramCounter
        /// The register the candidate writes its `i32` result to.
        let result: VReg
        let condition: FusableCondition
        /// Set when one of the comparison's operands came from the instruction
        /// immediately before it, so that the branch can rewind that producer
        /// too and read the operand out of the accumulator. Independent of
        /// ``position``: when the extra rewind is refused, the plain fusion
        /// still applies. See ``ISeqBuilder/AccCompare``.
        let accCompare: ISeqBuilder.AccCompare?
        /// An instruction that must be re-emitted at ``position`` before the
        /// fused branch that replaces this emission.
        ///
        /// Set when this emission reads its left operand out of the
        /// accumulator, so ``position`` points at the *producer* and rewinding
        /// there removes both. Re-emitting the producer in its plain,
        /// slot-writing form puts the operand back where the fused branch
        /// expects it, so a fused branch always wins over an accumulator
        /// hand-off -- it removes the same round trip *and* a dispatch. The
        /// same mechanism as ``BinaryEmission/prefix``.
        let prefix: (() -> Instruction)?
    }

    fileprivate struct ISeqBuilder: ~Copyable {
        typealias InstructionFactoryWithLabel = (
            borrowing ISeqBuilder,
            // The position of the creating instruction's *first immediate*
            // slot, which is the anchor a `BrOffset` is measured from
            // (issue 026).
            _ anchor: MetaProgramCounter,
            // The position of the resolved label
            _ target: MetaProgramCounter
        ) -> (WasmKit.Instruction)
        typealias BrTableEntryFactory = (borrowing ISeqBuilder, MetaProgramCounter) -> Instruction.BrTableOperand.Entry
        typealias BuildingBrTable = UnsafeMutableBufferPointer<Instruction.BrTableOperand.Entry>
        typealias BuildingCatchTable = UnsafeMutableBufferPointer<CatchTableEntry>

        enum OnPinAction {
            case emitInstruction(
                insertAt: MetaProgramCounter,
                anchor: MetaProgramCounter,
                InstructionFactoryWithLabel
            )
            case fillBrTableEntry(
                buildingTable: BuildingBrTable,
                index: Int, make: BrTableEntryFactory
            )
            case fillCatchTableEntry(
                buildingTable: BuildingCatchTable,
                index: Int,
                /// The position of the `catchHandlers` instruction (used to compute relative offset)
                catchHandlersPC: MetaProgramCounter
            )
        }
        struct LabelUser: CustomStringConvertible {
            let action: OnPinAction
            let sourceLine: UInt

            var description: String {
                "LabelUser:\(sourceLine)"
            }
        }
        enum LabelEntry {
            case unpinned(users: [LabelUser])
            case pinned(MetaProgramCounter)
        }

        typealias ResultRelink = (_ result: VReg) -> Instruction
        fileprivate struct LastEmission {
            let position: MetaProgramCounter
            /// The insertion point right after the emitted instruction.
            let end: MetaProgramCounter
            let resultRelink: ResultRelink?
            /// The register the emission writes its result to, when it has a
            /// single relinkable result. ``relinkLastInstructionResult(from:to:)``
            /// checks it against the value being relinked so that a stale last
            /// emission can never be redirected by mistake.
            let result: VReg?
            /// Set when the emission can be folded into a following conditional
            /// branch. See ``FusableCondition``.
            ///
            /// `start` is where the buffer must be rewound to when the fusion
            /// happens. It is normally this emission's own `position`, but is
            /// earlier when the emission extends a condition another
            /// instruction already computed (`<cmp>` + `i32.eqz`), in which
            /// case both instructions are replaced by the fused branch.
            let fusable: (condition: FusableCondition, result: VReg, start: MetaProgramCounter)?
            /// The producer to put back in its slot-writing form when the
            /// ``fusable`` condition is folded into a branch. See
            /// ``FusableEmission/prefix``.
            let fusablePrefix: (position: MetaProgramCounter, make: () -> Instruction)?
            /// Set when the emission is a `copyStack`, for the inverse-copy
            /// peephole in ``Translator/emitCopyStack(from:to:)``.
            let copy: (source: VReg, dest: VReg)?
            /// Set when the emission is a `copyStack2` (issue 034): the two
            /// copies it performs, in order.
            ///
            /// Only ``takeFusableCopy()`` reads it, and only to *undo* the pair
            /// when a branch is emitted right after it -- `copy ; brIfCopy` is
            /// one instruction shorter than `copyStack2 ; brIf`, because the
            /// fused branch performs its copy for free. It is deliberately not
            /// visible through ``lastCopy``, so a third adjacent copy cannot
            /// re-pair with the second one and leave three instructions where
            /// two would do.
            let copyPair: (first: (source: VReg, dest: VReg), second: (source: VReg, dest: VReg))?
            /// Set when the emission is a `global.set`, for the redundant
            /// `global.get` elision in
            /// ``InstructionTranslator/visitGlobalGet(globalIndex:)``.
            ///
            /// `source` is where the stored value came from *before*
            /// `ensureOnVReg` flattened it, so a following `global.get` can
            /// re-push it as the same kind of value-stack entry the
            /// `global.set` consumed. `valueHeight`/`slotHeight` are the value
            /// stack's heights right after the operand was popped; a following
            /// `global.get` only reuses the source when the stack is back
            /// exactly there, which is what makes the re-push land on the very
            /// slot the operand occupied.
            let globalSet: (globalIndex: UInt32, source: ValueSource, valueHeight: Int, slotHeight: Int)?
            /// Set when the emission is a binary arithmetic operation whose
            /// result can be folded into the operation that consumes it. See
            /// ``BinaryEmission``.
            let binary:
                (
                    type: ValueType, op: BinBinOp, lhs: VReg, rhs: VReg,
                    rhsConstant: UntypedValue?,
                    prefix: (position: MetaProgramCounter, make: () -> Instruction)?
                )?
            /// Set when the emission produces a single integer result that could
            /// just as well be produced straight into the accumulator. See
            /// ``AccProducer``.
            let accProducer:
                (
                    type: ValueType, toIreg: (() -> Instruction)?, toFreg: (() -> Instruction)?,
                    reemitPlain: () -> Instruction
                )?
            /// Set when the emission is a comparison one of whose operands is
            /// the result of the instruction immediately before it, so that a
            /// branch fusing the comparison can rewind that producer as well and
            /// take the operand out of the accumulator. See ``AccCompare``.
            let accCompare: AccCompare?
        }

        /// A comparison whose left operand (after any operand swap) can arrive
        /// in the accumulator, together with the producer that would put it
        /// there.
        ///
        /// This is deliberately *separate* from ``FusableCondition``: the plain
        /// compare+branch fusion must keep working when the extra rewind is
        /// refused (a label pinned between the producer and the comparison), and
        /// it would not if the condition's recorded start position were moved
        /// back onto the producer.
        fileprivate struct AccCompare {
            /// Builds the fused accumulator branch for a branch polarity and a
            /// pc-relative offset.
            ///
            /// A closure rather than a predicate because the two comparison
            /// families reach their accumulator opcodes differently: an integer
            /// predicate is *complemented* for `br_if_not`, a float one has a
            /// separate opcode per polarity (NaN makes `!(a < b)` different
            /// from `a >= b`). Either way the accumulated value is the left
            /// operand and the slot operand is captured here.
            let makeBranch: (FusedBranchPolarity, BrOffset) -> Instruction
            /// Where the producer starts; the fusion rewinds here.
            let producerPosition: MetaProgramCounter
            /// Builds the producer's accumulator-producing form.
            let reemitProducer: () -> Instruction
        }

        /// The last emitted instruction when its result can be redirected from
        /// its frame slot into the accumulator (issue 012).
        ///
        /// ``toIreg``/``toFreg`` build the accumulator-producing form of the
        /// very same operation -- `i32AddToAcc` for an `i32Add`, `i32AddInAcc`
        /// for an `i32AddFromAcc` that is already reading the accumulator,
        /// `f64AddToAcc` for an `f64Add`, and so on. The consumer that pops
        /// ``result`` rewinds to ``position``, emits the chosen form in place
        /// of the original, and then emits its own accumulator-reading form.
        /// Because the two are emitted back to back the value lives in the
        /// register for exactly one dispatch, which is what makes the "dead
        /// everywhere else" rule the ABI relies on hold by construction.
        ///
        /// Both forms are recorded where both exist: an `f64.load`'s result is
        /// a raw 64-bit word that `ireg` carries to an `f64.store` for free,
        /// and a `Double` that `freg` hands to float arithmetic without a
        /// cross-domain move. The consumer picks; see `visitStore`.
        fileprivate struct AccProducer {
            let position: MetaProgramCounter
            let end: MetaProgramCounter
            let type: ValueType
            let result: VReg
            /// Builds the form producing into the integer accumulator, or `nil`
            /// when the operation has none (float arithmetic).
            let toIreg: (() -> Instruction)?
            /// Builds the form producing into the float accumulator, or `nil`
            /// when the operation has none (everything but `f64`).
            let toFreg: (() -> Instruction)?
            /// Rebuilds the operation exactly as it stands in the buffer, for a
            /// later fold that needs the value back in its slot after all. See
            /// ``BinaryEmission/prefix``.
            let reemitPlain: () -> Instruction
            /// Whether ``toIreg`` still writes ``result``'s frame slot, i.e.
            /// whether it is a `*ToAccAndSlot` form rather than a `*ToAcc` one
            /// (issue 031).
            ///
            /// `false` is the issue-012 fold: the value is a single-use
            /// temporary the consumer pops, so the store disappears with it.
            /// `true` is issue 031's: the value lives in a local's slot (issue
            /// 008 relinked the producer into it) or has a second reader, so the
            /// store stays and only the consumer's *load* is removed. The
            /// distinction never reaches the consumer -- both forms leave the
            /// value in `ireg` -- but it decides which opcode the producer is
            /// re-emitted as, and it is why the `*ToAccAndSlot` candidate
            /// survives a `local.set` that resets the last emission.
            let keepsSlot: Bool
        }

        /// The last emitted instruction when it can leave its result in the
        /// accumulator *and* keep writing its frame slot (issue 031).
        ///
        /// Deliberately stored apart from ``lastEmission``: the value this
        /// describes is one that something *else* will read later, which is
        /// exactly the situation in which `local.set`'s relink
        /// (``relinkLastInstructionResult(from:to:)``) has just cleared the last
        /// emission. Its own liveness argument is weaker and self-contained:
        /// nothing may have been emitted since (``end``), no label may have been
        /// pinned after it (``canRewind(to:)``), and the re-emitted form writes
        /// the very same slot the original did, so *every* later reader is
        /// unaffected and only the immediately following consumer changes.
        fileprivate struct AccAndSlotProducer {
            let position: MetaProgramCounter
            let end: MetaProgramCounter
            let type: ValueType
            /// The slot the instruction writes, tracking issue 008's relink.
            let result: VReg
            /// Builds the `*ToAccAndSlot` form writing the given slot.
            let make: (VReg) -> Instruction
            /// Rebuilds the instruction exactly as it stands in the buffer.
            let reemitPlain: (VReg) -> Instruction
        }

        private var labels: [LabelEntry] = []
        private var unpinnedLabels: Set<LabelRef> = []
        private var instructions: [UInt64] = []
        private var lastEmission: LastEmission?
        /// See ``AccAndSlotProducer``. Set by every ``emit(_:...)`` -- to `nil`
        /// when the instruction has no such form -- so it is never stale by one
        /// emission, and updated rather than dropped by issue 008's relink.
        private var accAndSlotEmission: AccAndSlotProducer?
        /// The accumulator producer from *before* the last emission, when that
        /// last emission is a `copyStack` (issue 032).
        ///
        /// A `copyStack` handler is a leaf that hands `ireg` on untouched, so a
        /// single copy between a producer and its consumer does not break the
        /// register hand-off -- only the *rewind* does, and that is handled by
        /// replaying the copy after the producer's accumulator form. This is the
        /// one-instruction window issue 032 asks for, deliberately narrowed to
        /// the one intervening opcode that is provably inert.
        private var accProducerBeforeCopy: AccProducer?
        /// The frame slot whose value the integer accumulator holds right now,
        /// when the translator put it there for a loop back edge (issue 012
        /// stage 1b).
        ///
        /// Unlike ``accProducer`` this is not a rewind candidate: the value is
        /// *already* in the register, and a consumer simply reads it. Cleared by
        /// every emission that does not itself leave a value there and by every
        /// label pin -- control arriving at a label from somewhere else would
        /// not have run the instruction that filled `ireg`.
        private var accHeldSlot: VReg?
        /// The highest offset any label has been pinned at.
        ///
        /// Rewinding the instruction buffer past a pinned label would silently
        /// retarget or dangle it, so ``canRewind(to:)`` refuses to do so.
        private var highestPinnedLabelOffset: Int = 0
        fileprivate var insertingPC: MetaProgramCounter {
            MetaProgramCounter(offsetFromHead: instructions.count)
        }
        /// See ``accHeldSlot``.
        fileprivate var accHeld: VReg? { accHeldSlot }
        let engineConfiguration: EngineConfiguration

        init(engineConfiguration: EngineConfiguration) {
            self.engineConfiguration = engineConfiguration
        }

        func assertDanglingLabels() throws(WasmKitError) {
            for ref in unpinnedLabels {
                let label = labels[ref]
                switch label {
                case .unpinned(let users):
                    guard !users.isEmpty else { continue }
                    throw WasmKitError("Internal consistency error: Label (#\(ref)) is used but not pinned at finalization-time: \(users)")
                case .pinned: break  // unreachable in theory
                }
            }
        }

        func trace(_ message: @autoclosure () -> String) {
            #if WASMKIT_TRANSLATOR_TRACE
                print(message())
            #endif
        }

        private mutating func assign(at index: Int, _ instruction: Instruction) {
            trace("assign: \(instruction)")
            let headSlot = instruction.headSlot(threadingModel: engineConfiguration.threadingModel)
            trace("        [\(index)] = 0x\(String(headSlot, radix: 16))")
            self.instructions[index] = headSlot
            var slots: [CodeSlot] = []
            instruction.emitImmediate(to: { slots.append($0) })
            for (i, slot) in slots.enumerated() {
                let slotIndex = index + 1 + i
                trace("        [\(slotIndex)] = 0x\(String(slot, radix: 16))")
                self.instructions[slotIndex] = slot
            }
        }

        mutating func resetLastEmission() {
            lastEmission = nil
        }

        /// The position of the last emitted instruction, when it is still the
        /// last thing in the buffer.
        fileprivate var lastEmissionPosition: MetaProgramCounter? {
            guard let lastEmission,
                lastEmission.end.offsetFromHead == insertingPC.offsetFromHead
            else { return nil }
            return lastEmission.position
        }

        /// Replaces an already-emitted instruction with another of the same
        /// encoded size, in place. See
        /// ``InstructionTranslator/revertAccParameter(relativeDepth:)``.
        fileprivate mutating func patch(at position: MetaProgramCounter, _ instruction: Instruction) {
            assign(at: position.offsetFromHead, instruction)
        }

        /// Drop the last emission only when it is the producer of `result`.
        ///
        /// Popping a value the last emission did not produce leaves that
        /// emission a valid relink / fusion / inverse-copy candidate: the pop
        /// itself emits nothing, so the instruction is still the last thing in
        /// the buffer. `relinkLastInstructionResult(from:to:)` and
        /// `fuseCompareIntoBranch` both check the register they are handed
        /// against the recorded result, so keeping it cannot misfire.
        ///
        /// `result` is `nil` when the popped value lives in a local or a
        /// constant slot rather than in a stack temporary; an emission with no
        /// recorded result is dropped in that case, conservatively.
        mutating func resetLastEmission(ifResultIs result: VReg?) {
            // A `copyStack` emission is exempt. It carries neither a
            // `resultRelink` nor a `fusable` condition, so the two consumers the
            // reset exists to protect (`relinkLastInstructionResult(from:to:)`
            // and `fuseCompareIntoBranch`) refuse it anyway; its only consumers,
            // ``lastCopy`` and ``takeFusableCopy()``, reason about the
            // instruction buffer ("the copy is still the last thing emitted, and
            // no label lets control skip it") and never about the value stack, so
            // a pop -- which emits nothing -- cannot invalidate either. Without
            // the exemption a copy is dropped whenever the *next* operand popped
            // comes from a local or a constant slot (`stackRegister == nil`
            // matches a copy's absent `result`), which is exactly the
            // `local.set x` / `local.get x` / `br_if` shape.
            if lastEmission?.copy != nil { return }
            if lastEmission?.result == result {
                lastEmission = nil
            }
        }

        /// The last emitted instruction if it can be fused with a conditional
        /// branch emitted right after it.
        fileprivate var fusableEmission: FusableEmission? {
            guard let lastEmission, let fusable = lastEmission.fusable else { return nil }
            return FusableEmission(
                position: lastEmission.fusablePrefix?.position ?? fusable.start,
                end: lastEmission.end,
                result: fusable.result,
                condition: fusable.condition,
                accCompare: lastEmission.accCompare,
                prefix: lastEmission.fusablePrefix?.make
            )
        }

        /// The last emitted instruction when it is a binary arithmetic
        /// operation whose result a following operation can consume from a
        /// register. `nil` when the emission produced no relinkable result.
        fileprivate var binaryEmission: BinaryEmission? {
            guard let lastEmission, let binary = lastEmission.binary,
                let result = lastEmission.result
            else { return nil }
            return BinaryEmission(
                position: binary.prefix?.position ?? lastEmission.position,
                end: lastEmission.end,
                type: binary.type, op: binary.op, lhs: binary.lhs, rhs: binary.rhs,
                rhsConstant: binary.rhsConstant,
                result: result, prefix: binary.prefix?.make
            )
        }

        /// The last emitted instruction when it can produce its result into the
        /// accumulator instead of a frame slot. `nil` when it produced no
        /// relinkable result, or when it has no accumulator form.
        fileprivate var accProducer: AccProducer? {
            // The single-use-temporary fold wins where both apply: it removes
            // the store as well as the load, and where it applies the store has
            // no other reader. (Both candidates then describe the same
            // instruction and the same slot, so this really is a choice of
            // opcode, not of producer.)
            if let lastEmission, let acc = lastEmission.accProducer,
                let result = lastEmission.result
            {
                return AccProducer(
                    position: lastEmission.position, end: lastEmission.end,
                    type: acc.type, result: result, toIreg: acc.toIreg, toFreg: acc.toFreg,
                    reemitPlain: acc.reemitPlain, keepsSlot: false
                )
            }
            // Issue 031: the value is also read later, so the producer keeps its
            // store and only hands a copy on in `ireg`.
            guard let acc = accAndSlotEmission,
                acc.end.offsetFromHead == insertingPC.offsetFromHead
            else { return nil }
            let result = acc.result
            let make = acc.make
            let plain = acc.reemitPlain
            return AccProducer(
                position: acc.position, end: acc.end, type: acc.type, result: result,
                toIreg: { make(result) }, toFreg: nil,
                reemitPlain: { plain(result) }, keepsSlot: true
            )
        }

        /// Whether `producer` is still the last thing in the buffer and can be
        /// replaced by its accumulator-producing form.
        fileprivate func canRewind(to producer: AccProducer) -> Bool {
            guard producer.end.offsetFromHead == insertingPC.offsetFromHead else { return false }
            return canRewind(to: producer.position)
        }

        /// Whether `emission` is still the last thing in the buffer and can be
        /// replaced by a two-operation superinstruction.
        fileprivate func canRewind(to emission: BinaryEmission) -> Bool {
            guard emission.end.offsetFromHead == insertingPC.offsetFromHead else { return false }
            return canRewind(to: emission.position)
        }

        /// Whether `emission` is still the last thing in the buffer and can be
        /// replaced by a fused compare+branch.
        fileprivate func canRewind(to emission: FusableEmission) -> Bool {
            // Anything emitted after the candidate (e.g. `preserveOnStack`
            // copies) makes the fusion unsound.
            guard emission.end.offsetFromHead == insertingPC.offsetFromHead else { return false }
            return canRewind(to: emission.position)
        }

        /// Whether the buffer can be rewound to `position` without moving or
        /// dangling a label that has already been pinned.
        fileprivate func canRewind(to position: MetaProgramCounter) -> Bool {
            guard position.offsetFromHead <= instructions.count else { return false }
            // A label pinned strictly after `position` would be retargeted at
            // whatever is emitted in place of the removed instructions. A label
            // pinned exactly at `position` is fine: it keeps pointing at the
            // start of the replacement.
            return highestPinnedLabelOffset <= position.offsetFromHead
        }

        /// Drops every pending user of an unpinned label so the instructions
        /// referring to it can be rewound away.
        ///
        /// The label must not have been pinned yet, and is never pinned
        /// afterwards -- it simply disappears together with its only user.
        fileprivate mutating func discardUnpinnedLabel(_ ref: LabelRef) {
            guard case .unpinned = self.labels[ref] else {
                preconditionFailure("Internal consistency error: Label (#\(ref)) is already pinned and cannot be discarded")
            }
            self.labels[ref] = .unpinned(users: [])
            self.unpinnedLabels.remove(ref)
        }

        /// Drops every slot from `position` to the end of the buffer.
        ///
        /// Only valid when ``canRewind(to:)`` returned true for the emission
        /// starting at `position`.
        fileprivate mutating func rewind(to position: MetaProgramCounter) {
            assert(position.offsetFromHead <= instructions.count)
            assert(highestPinnedLabelOffset <= position.offsetFromHead)
            #if DEBUG
                for ref in unpinnedLabels {
                    guard case .unpinned(let users) = labels[ref] else { continue }
                    for user in users {
                        guard case .emitInstruction(let insertAt, _, _) = user.action else { continue }
                        assert(
                            insertAt.offsetFromHead < position.offsetFromHead,
                            "rewinding over a pending label user (\(user))"
                        )
                    }
                }
            #endif
            trace("rewind: \(instructions.count) -> \(position.offsetFromHead)")
            instructions.removeLast(instructions.count - position.offsetFromHead)
            resetLastEmission()
            // The instruction the issue-031 candidate describes may be exactly
            // what was just removed, and in any case it is no longer the last
            // thing in the buffer.
            accAndSlotEmission = nil
            accProducerBeforeCopy = nil
        }

        /// The producer two emissions back, when a single `copyStack` separates
        /// it from the insertion point and cannot disturb the hand-off
        /// (issue 032).
        ///
        /// Requires, on top of the adjacent fold's guards:
        /// - the copy is still the last thing in the buffer, so the replay
        ///   really reproduces the pair and nothing else moves;
        /// - the producer's result is a **single-use temporary** (`keepsSlot`
        ///   is false), i.e. the value the consumer is about to take; its slot
        ///   write is what disappears;
        /// - the copy neither reads nor writes that slot. Reading it would read
        ///   a slot the fold stops writing; writing it would put a different
        ///   value there than the one the consumer takes out of `ireg`.
        ///
        /// The caller must rewind to the producer, re-emit the producer's
        /// accumulator form, re-emit the returned copy, and then emit its own
        /// accumulator-reading form -- in that order, which is the original
        /// order of the three instructions.
        fileprivate var accProducerAcrossCopy: (producer: AccProducer, copy: (source: VReg, dest: VReg))? {
            guard let producer = accProducerBeforeCopy, !producer.keepsSlot,
                let lastEmission, let copy = lastEmission.copy,
                lastEmission.end.offsetFromHead == insertingPC.offsetFromHead,
                copy.source != producer.result, copy.dest != producer.result,
                canRewind(to: producer.position)
            else { return nil }
            return (producer, copy)
        }

        /// Rewrite the last emitted instruction so that it writes its result
        /// straight into `newResult` instead of `oldResult`, removing the copy
        /// that would otherwise move it there.
        ///
        /// Refused unless all three hold:
        /// - the last emission really is the producer of `oldResult` (so a
        ///   stale emission left behind by a pop that did not reset can never
        ///   be redirected);
        /// - nothing has been emitted since (`emitWithLabel` bypasses the
        ///   last-emission bookkeeping, so this also rejects "the last thing in
        ///   the buffer is a branch"); anything in between could read the old
        ///   result slot or write the new one;
        /// - no label has been pinned after the producer. A pinned label means
        ///   control can re-enter between the producer and here, and the
        ///   producer would then not dominate the write to `newResult`.
        mutating func relinkLastInstructionResult(from oldResult: VReg, to newResult: VReg) -> Bool {
            guard let lastEmission = self.lastEmission,
                let resultRelink = lastEmission.resultRelink,
                lastEmission.result == oldResult,
                lastEmission.end.offsetFromHead == insertingPC.offsetFromHead,
                canRewind(to: lastEmission.position)
            else { return false }
            let newInstruction = resultRelink(newResult)
            assign(at: lastEmission.position.offsetFromHead, newInstruction)
            // The instruction is the same one, writing a different slot: if it
            // also left its value in `ireg`, that is still true, of the new slot.
            if accHeldSlot == oldResult { accHeldSlot = newResult }
            // Issue 031: the relinked instruction is still the last thing in the
            // buffer and still has a `*ToAccAndSlot` form -- it just writes the
            // local's slot now. This is the *point* of keeping the candidate
            // outside `lastEmission`: `local.set` is precisely the construct
            // that creates a value with a later reader, and dropping the
            // candidate here would leave issue 031 with nothing to fold.
            if let acc = accAndSlotEmission, acc.result == oldResult,
                acc.end.offsetFromHead == insertingPC.offsetFromHead
            {
                accAndSlotEmission = AccAndSlotProducer(
                    position: acc.position, end: acc.end, type: acc.type,
                    result: newResult, make: acc.make, reemitPlain: acc.reemitPlain
                )
            } else {
                accAndSlotEmission = nil
            }
            resetLastEmission()
            return true
        }

        /// The last emission when it is a `copyStack` the next copy can be
        /// folded against, i.e. when the next instruction emitted is reachable
        /// only by falling out of that copy.
        ///
        /// `nil` when:
        /// - something has been emitted since. `emitWithLabel` appends slots
        ///   without recording a last emission, so without this check a copy
        ///   emitted before a `brIfNot` would be paired with one emitted in the
        ///   branch's landing pad, or two `br_table` entries' copies with each
        ///   other -- code on different paths.
        /// - a label is pinned at the current insertion point: control could
        ///   then arrive here without having executed the copy.
        fileprivate var lastCopy: (source: VReg, dest: VReg)? {
            guard let lastEmission, let copy = lastEmission.copy else { return nil }
            guard lastEmission.end.offsetFromHead == insertingPC.offsetFromHead else { return nil }
            guard highestPinnedLabelOffset < insertingPC.offsetFromHead else { return nil }
            return copy
        }

        /// Removes the `copyStack` immediately preceding the insertion point so
        /// that the branch about to be emitted there can absorb it, and returns
        /// what it copied.
        ///
        /// The conditions are ``lastCopy``'s, expressed through
        /// ``canRewind(to:)``:
        /// - the copy must still be the last thing in the buffer, so that the
        ///   fused instruction really replaces the pair and nothing else moves;
        /// - no label may be pinned after the copy's own position. A label
        ///   pinned *between* the copy and the branch would let control reach
        ///   the branch without having run the copy, and the fused form would
        ///   then run it anyway. A label pinned exactly *at* the copy is fine:
        ///   it keeps pointing at the start of the replacement, which begins
        ///   with the same copy.
        ///
        /// The caller must emit an instruction at the returned position (and
        /// rewind the debug mapping to it first); leaving the buffer short
        /// would drop the copy.
        fileprivate mutating func takeFusableCopy() -> (source: VReg, dest: VReg, position: MetaProgramCounter)? {
            guard let lastEmission else { return nil }
            guard lastEmission.end.offsetFromHead == insertingPC.offsetFromHead else { return nil }
            let position = lastEmission.position
            guard canRewind(to: position) else { return nil }
            if let copy = lastEmission.copy {
                rewind(to: position)
                return (copy.source, copy.dest, position)
            }
            // A `copyStack2` (issue 034) is split back apart: the branch absorbs
            // the second copy and the first goes back as a plain `copyStack`.
            // That is one instruction shorter than leaving the pair alone and
            // emitting an unfused branch, and it keeps the lowering of
            // `copy ; copy ; br` exactly what it was before issue 034.
            if let pair = lastEmission.copyPair {
                rewind(to: position)
                emit(
                    .copyStack(
                        Instruction.CopyStackOperand(
                            source: LVReg(pair.first.source), dest: LVReg(pair.first.dest))),
                    copy: pair.first
                )
                return (pair.second.source, pair.second.dest, insertingPC)
            }
            return nil
        }

        /// The last emission when it is a `global.set` whose stored value a
        /// `global.get` emitted right here would reload.
        ///
        /// `nil` under the same two conditions as ``lastCopy``:
        /// - something has been emitted since. That covers every way the global
        ///   could have been written in between -- another `global.set`, a
        ///   `call`/`call_indirect`/`return_call` (an imported function may
        ///   write any exported global), a branch (`emitWithLabel` appends
        ///   slots without recording a last emission, so `end != insertingPC`),
        ///   or a trap-taking instruction;
        /// - a label is pinned at the current insertion point: control could
        ///   then arrive here without having executed the store, and the global
        ///   would hold whatever the other path left in it.
        fileprivate var lastGlobalSet: (globalIndex: UInt32, source: ValueSource, valueHeight: Int, slotHeight: Int)? {
            guard let lastEmission, let globalSet = lastEmission.globalSet else { return nil }
            guard lastEmission.end.offsetFromHead == insertingPC.offsetFromHead else { return nil }
            guard highestPinnedLabelOffset < insertingPC.offsetFromHead else { return nil }
            return globalSet
        }

        private mutating func emitSlot(_ codeSlot: CodeSlot) {
            trace("emitSlot[\(instructions.count)]: 0x\(String(codeSlot, radix: 16))")
            self.instructions.append(codeSlot)
        }

        func dump() {
            for instruction in instructions {
                print(instruction)
            }
        }

        consuming func finalize() -> [UInt64] {
            return instructions
        }

        /// - Parameter fusable: the condition this emission makes available to
        ///   a following conditional branch, and the position a fusion has to
        ///   rewind to (`nil` start = this instruction's own position).
        mutating func emit(
            _ instruction: Instruction,
            resultRelink: ResultRelink? = nil,
            result: VReg? = nil,
            fusable: (condition: FusableCondition, result: VReg, start: MetaProgramCounter?)? = nil,
            fusablePrefix: (position: MetaProgramCounter, make: () -> Instruction)? = nil,
            copy: (source: VReg, dest: VReg)? = nil,
            copyPair: (first: (source: VReg, dest: VReg), second: (source: VReg, dest: VReg))? = nil,
            binary:
                (
                    type: ValueType, op: BinBinOp, lhs: VReg, rhs: VReg,
                    rhsConstant: UntypedValue?,
                    prefix: (position: MetaProgramCounter, make: () -> Instruction)?
                )? = nil,
            globalSet: (globalIndex: UInt32, source: ValueSource, valueHeight: Int, slotHeight: Int)? = nil,
            accCompare: AccCompare? = nil,
            accProducer:
                (
                    type: ValueType, toIreg: (() -> Instruction)?, toFreg: (() -> Instruction)?,
                    reemitPlain: () -> Instruction
                )? = nil,
            accAndSlot: (type: ValueType, make: (VReg) -> Instruction, reemitPlain: (VReg) -> Instruction)? = nil,
            accHolds: VReg? = nil
        ) {
            // Captured before anything is emitted, while the insertion point is
            // still the previous emission's end. Only a `copyStack` carries a
            // producer across (issue 032); everything else drops it.
            let carriedAcc = copy != nil ? self.accProducer : nil
            let position = insertingPC
            self.accHeldSlot = accHolds
            trace("emitInstruction: \(instruction)")
            emitSlot(instruction.headSlot(threadingModel: engineConfiguration.threadingModel))
            // Straight into the buffer: routing through a `[CodeSlot]` temporary
            // cost an array allocation per emitted instruction. Requires the
            // immediate emit chain to be non-escaping.
            // See `.track/issues/036-startup-cost.md`.
            instruction.emitImmediate(to: { self.emitSlot($0) })
            self.lastEmission = LastEmission(
                position: position, end: insertingPC,
                resultRelink: resultRelink, result: result,
                fusable: fusable.map { ($0.condition, $0.result, $0.start ?? position) },
                fusablePrefix: fusablePrefix,
                copy: copy, copyPair: copyPair, globalSet: globalSet, binary: binary,
                accProducer: accProducer,
                accCompare: accCompare
            )
            self.accProducerBeforeCopy = carriedAcc
            // Issue 031: recorded (or cleared) on every emission, so it can
            // never describe anything but the instruction that is now last.
            self.accAndSlotEmission = (accAndSlot?.make).flatMap { make in
                guard let result else { return nil }
                return AccAndSlotProducer(
                    position: position, end: insertingPC, type: accAndSlot!.type,
                    result: result, make: make, reemitPlain: accAndSlot!.reemitPlain
                )
            }
        }

        mutating func putLabel() -> LabelRef {
            self.accHeldSlot = nil
            let ref = labels.count
            self.labels.append(.pinned(insertingPC))
            self.highestPinnedLabelOffset = max(self.highestPinnedLabelOffset, insertingPC.offsetFromHead)
            return ref
        }

        mutating func allocLabel() -> LabelRef {
            let ref = labels.count
            self.labels.append(.unpinned(users: []))
            self.unpinnedLabels.insert(ref)
            return ref
        }

        fileprivate func resolveLabel(_ ref: LabelRef) -> MetaProgramCounter? {
            let entry = self.labels[ref]
            switch entry {
            case .pinned(let pc): return pc
            case .unpinned: return nil
            }
        }

        fileprivate mutating func pinLabel(_ ref: LabelRef, pc: MetaProgramCounter) throws(WasmKitError) {
            self.accHeldSlot = nil
            switch self.labels[ref] {
            case .pinned(let oldPC):
                throw WasmKitError("Internal consistency error: Label \(ref) is already pinned at \(oldPC), but tried to pin at \(pc) again")
            case .unpinned(let users):
                self.labels[ref] = .pinned(pc)
                self.unpinnedLabels.remove(ref)
                self.highestPinnedLabelOffset = max(self.highestPinnedLabelOffset, pc.offsetFromHead)
                for user in users {
                    switch user.action {
                    case .emitInstruction(let insertAt, let anchor, let make):
                        assign(at: insertAt.offsetFromHead, make(self, anchor, pc))
                    case .fillBrTableEntry(let brTable, let index, let make):
                        brTable[index] = make(self, pc)
                    case .fillCatchTableEntry(let catchTable, let index, let catchHandlersPC):
                        // pcOffset is relative to the PC position after the catchHandlers instruction
                        catchTable[index].pcOffset = Int32(pc.offsetFromHead - catchHandlersPC.offsetFromHead)
                    }
                }
            }
        }

        mutating func pinLabelHere(_ ref: LabelRef) throws(WasmKitError) {
            try pinLabel(ref, pc: insertingPC)
        }

        /// Emit an instruction at the current insertion point with resolved label position
        /// - Parameters:
        ///   - ref: Label reference to be resolved
        ///   - make: Factory closure to make an inserting instruction
        mutating func emitWithLabel<Immediate: InstructionImmediate>(
            _ makeInstruction: @escaping (Immediate) -> Instruction,
            _ ref: LabelRef,
            line: UInt = #line,
            make:
                @escaping (
                    borrowing ISeqBuilder,
                    // The position of the creating instruction's first
                    // immediate slot; see `InstructionFactoryWithLabel`.
                    _ anchor: MetaProgramCounter,
                    // The position of the resolved label
                    _ target: MetaProgramCounter
                ) -> (Immediate)
        ) {
            let insertAt = insertingPC

            // Emit dummy instruction to be replaced later
            emitSlot(0)  // dummy opcode
            var immediateSlots = 0
            Immediate.emit(to: { _ in immediateSlots += 1 })
            for _ in 0..<immediateSlots { emitSlot(0) }

            // Schedule actual emission
            emitWithLabel(
                ref, insertAt: insertAt, line: line,
                make: {
                    makeInstruction(make($0, $1, $2))
                })
        }

        /// Emit a branch instruction with a known number of immediate slots at
        /// the current insertion point with a resolved label position.
        ///
        /// Unlike ``emitWithLabel(_:_:line:make:)`` the immediate type is not
        /// statically known here, which is what lets the compare+branch fusion
        /// pick between `BrIfCmpOperand`, `BrIfCmpImmOperand` and `BrIfOperand`
        /// at runtime. The *number of slots* still has to be fixed up front,
        /// since they are reserved now and filled in when the label is pinned.
        mutating func emitBranchWithLabel(
            _ ref: LabelRef,
            immediateSlots: Int = 1,
            line: UInt = #line,
            make: @escaping InstructionFactoryWithLabel
        ) {
            let insertAt = insertingPC
            emitSlot(0)  // dummy opcode
            for _ in 0..<immediateSlots { emitSlot(0) }  // dummy immediate
            emitWithLabel(
                ref, insertAt: insertAt, line: line,
                make: { builder, source, target in
                    let instruction = make(builder, source, target)
                    #if DEBUG
                        var slotCount = 0
                        instruction.emitImmediate(to: { _ in slotCount += 1 })
                        assert(
                            slotCount == immediateSlots,
                            "emitBranchWithLabel reserved \(immediateSlots) immediate slots but the instruction needs \(slotCount)"
                        )
                    #endif
                    return instruction
                })
        }

        /// Emit an instruction at the specified position with resolved label position
        /// - Parameters:
        ///   - ref: Label reference to be resolved
        ///   - insertAt: Instruction sequence offset to insert at
        ///   - make: Factory closure to make an inserting instruction
        private mutating func emitWithLabel(
            _ ref: LabelRef, insertAt: MetaProgramCounter,
            line: UInt = #line, make: @escaping InstructionFactoryWithLabel
        ) {
            // The head slot holds the opcode, so the immediate -- and with it
            // the anchor every `BrOffset` is measured from -- starts one slot
            // in. This is deliberately *not* the insertion point past the whole
            // instruction: anchoring at the first immediate slot is what lets
            // the handler's single `add` land straight on the target and fold
            // the `pc` update into the dispatch load (issue 026).
            let anchor = insertAt.advanced(by: 1)
            switch self.labels[ref] {
            case .pinned(let pc):
                assign(at: insertAt.offsetFromHead, make(self, anchor, pc))
            case .unpinned(var users):
                users.append(LabelUser(action: .emitInstruction(insertAt: insertAt, anchor: anchor, make), sourceLine: line))
                self.labels[ref] = .unpinned(users: users)
            }
        }

        /// Schedule to fill a br_table entry with the resolved label position
        /// - Parameters:
        ///   - ref: Label reference to be resolved
        ///   - table: Building br_table buffer
        ///   - index: Index of the entry to fill
        ///   - make: Factory closure to make an br_table entry
        mutating func fillBrTableEntry(
            _ ref: LabelRef,
            table: BuildingBrTable,
            index: Int, line: UInt = #line,
            make: @escaping BrTableEntryFactory
        ) {
            switch self.labels[ref] {
            case .pinned(let pc):
                table[index] = make(self, pc)
            case .unpinned(var users):
                users.append(LabelUser(action: .fillBrTableEntry(buildingTable: table, index: index, make: make), sourceLine: line))
                self.labels[ref] = .unpinned(users: users)
            }
        }

        /// Schedule to fill a catch table entry with the resolved label position.
        mutating func fillCatchTableEntry(
            _ ref: LabelRef,
            table: BuildingCatchTable,
            index: Int,
            catchHandlersPC: MetaProgramCounter,
            line: UInt = #line
        ) {
            switch self.labels[ref] {
            case .pinned(let pc):
                table[index].pcOffset = Int32(pc.offsetFromHead - catchHandlersPC.offsetFromHead)
            case .unpinned(var users):
                users.append(
                    LabelUser(
                        action: .fillCatchTableEntry(buildingTable: table, index: index, catchHandlersPC: catchHandlersPC),
                        sourceLine: line
                    ))
                self.labels[ref] = .unpinned(users: users)
            }
        }
    }

    struct Locals {
        let types: [ValueType]

        var count: Int { types.count }

        func type(of localIndex: UInt32) throws(WasmKitError) -> ValueType {
            guard Int(localIndex) < types.count else {
                throw WasmKitError("Local index \(localIndex) is out of range")
            }
            return self.types[Int(localIndex)]
        }
    }

    /// The function's constant pool: the constants that live in frame slots and
    /// are copied into every frame by the callee's frame-init image.
    ///
    /// Reservation and allocation are two separate steps, because most constants
    /// never need a slot at all:
    ///
    /// - ``reserve(_:)`` runs when the constant is pushed on the value stack.
    ///   It only decides whether the pool *could* hold this constant, so that
    ///   the caller can fall back to materializing it with `const32`/`const64`
    ///   while it still has a stack slot to materialize into.
    /// - ``allocate(_:)`` runs when the constant is actually read as a register
    ///   operand, and hands out the slot index.
    ///
    /// The split is what makes the pool shrink now that most constant operands
    /// are encoded into the instruction (issue 003): a constant used only by
    /// immediate-operand instructions, by `local.set`, or across a branch is
    /// reserved and then never allocated, so it costs nothing in the frame.
    /// Measured over the 20 wasmi-benchmarks modules, 71.7% of the entries the
    /// old eager allocation put in the pool are of that kind.
    struct ConstSlots {
        /// The constants that have been given a pool slot, in slot order.
        private(set) var values: [UntypedValue]
        private var indexByValue: [UntypedValue: Int]
        /// Every distinct constant that may still be allocated a slot.
        ///
        /// `allocate(_:)` can never fail because this set is capped at the
        /// pool size and nothing outside it is ever allocated.
        private var reserved: Set<UntypedValue>
        let stackLayout: StackLayout

        init(stackLayout: StackLayout) {
            self.values = []
            self.indexByValue = [:]
            self.reserved = []
            self.stackLayout = stackLayout
        }

        /// Reserves pool space for `value`; `false` when the pool is full.
        mutating func reserve(_ value: UntypedValue) -> Bool {
            // NOTE: Share the same const slot for exactly the same bit pattern
            // values even having different types
            if reserved.contains(value) { return true }
            guard reserved.count < stackLayout.constantSlotSize else { return false }
            reserved.insert(value)
            return true
        }

        /// The pool slot index of a reserved constant, assigning one on first
        /// use. The value must have been reserved.
        mutating func allocate(_ value: UntypedValue) -> Int {
            if let allocated = indexByValue[value] { return allocated }
            assert(reserved.contains(value), "allocating a constant that was never reserved")
            let constSlotIndex = values.count
            values.append(value)
            indexByValue[value] = constSlotIndex
            return constSlotIndex
        }
    }

    let allocator: ISeqAllocator
    let funcTypeInterner: Interner<FunctionType>
    let engineConfiguration: EngineConfiguration
    var module: InternalInstance
    private var iseqBuilder: ISeqBuilder
    var controlStack: ControlStack
    var valueStack: ValueStack
    var locals: Locals
    let type: FunctionType
    let stackLayout: StackLayout
    /// The index of the function in the module
    let functionIndex: FunctionIndex
    /// Whether a call to this function should be intercepted
    let isIntercepting: Bool
    var constantSlots: ConstSlots

    /// The highest slot index this function addresses, tracked for the frame-range
    /// check in ``finalize()``.
    ///
    /// ``ValueStack/maxSlotHeight`` covers the value stack itself; this covers the
    /// places that reach past it, namely a call's `spAddend` (which adds the
    /// callee's frame header) and a `return_call`'s frame-header resize.
    var maxFrameSlotIndex: Int = 0

    /// The immediate of every `_return` this function emits: the head slot of the
    /// `returnCrossInstance` handler. Baking it into the bytecode is what lets the
    /// `_return` handler hand a cross-instance return off with a single load
    /// instead of reading the engine configuration through the execution state.
    private var returnOperand: Instruction.ReturnOperand {
        Instruction.ReturnOperand(
            crossInstanceHandler: Instruction.returnCrossInstance.headSlot(
                threadingModel: engineConfiguration.threadingModel
            )
        )
    }

    /// The head slot of the `callIndirectSlow` handler, baked into every
    /// `call_indirect` immediate for the same reason `returnOperand` exists: the
    /// fast handler must be able to hand off with one load and no call.
    private var callIndirectSlowHandler: CodeSlot {
        Instruction.callIndirectSlow(
            Instruction.CallIndirectOperand(
                rawTable: 0, rawCallerInstance: 0, rawType: 0,
                index: .zero, spAddend: .zero, rawSlowHandler: 0
            )
        ).headSlot(threadingModel: engineConfiguration.threadingModel)
    }
    let validator: InstructionValidator

    // Wasm debugging support.

    /// Current Wasm offset, updated for every instruction including non-emitting ones.
    var binaryOffset: Int = 0 {
        didSet {
            #if WasmDebuggingSupport
                guard self.module.isDebuggable else { return }

                if self.hasEmittedSinceLastInstruction {
                    self.currentRunStartWasm = self.binaryOffset
                    self.hasEmittedSinceLastInstruction = false
                } else if self.currentRunStartWasm == nil {
                    self.currentRunStartWasm = self.binaryOffset
                }
            #endif
        }
    }

    #if WasmDebuggingSupport
        /// Start of the Wasm instruction run sharing the current bytecode slot.
        var currentRunStartWasm: Int?

        /// True if bytecode was emitted since the last instruction.
        var hasEmittedSinceLastInstruction: Bool = false

        /// Pending mappings from iseq bytecode offsets to their canonical and emitting Wasm addresses.
        var iseqToWasmMapping = [(iseq: Int, canonical: Int, emitting: Int)]()
    #endif

    init(
        allocator: ISeqAllocator,
        engineConfiguration: EngineConfiguration,
        funcTypeInterner: Interner<FunctionType>,
        module: InternalInstance,
        type: FunctionType,
        locals: [WasmTypes.ValueType],
        functionIndex: FunctionIndex,
        codeSize: Int,
        isIntercepting: Bool
    ) throws(WasmKitError) {
        self.allocator = allocator
        self.funcTypeInterner = funcTypeInterner
        self.engineConfiguration = engineConfiguration
        self.type = type
        self.module = module
        self.iseqBuilder = ISeqBuilder(engineConfiguration: engineConfiguration)
        self.controlStack = ControlStack()
        self.stackLayout = try StackLayout(
            type: type,
            locals: locals,
            codeSize: codeSize
        )
        self.valueStack = ValueStack(stackLayout: stackLayout)
        self.locals = Locals(types: type.parameters + locals)
        self.functionIndex = functionIndex
        self.isIntercepting = isIntercepting
        self.constantSlots = ConstSlots(stackLayout: stackLayout)
        self.validator = InstructionValidator(context: module)
        self.maxFrameSlotIndex = stackLayout.stackRegBaseSlotIndex

        do {
            let endLabel = self.iseqBuilder.allocLabel()
            let rootFrame = ControlStack.ControlFrame(
                blockType: type,
                valueStackHeight: 0,
                slotStackHeight: 0,
                continuation: endLabel,
                kind: .block(root: true)
            )
            self.controlStack.pushFrame(rootFrame)
        }
    }

    private func returnReg(_ index: Int) -> VReg {
        return stackLayout.frameHeader.returnReg(index)
    }
    private func localReg(_ index: LocalIndex) -> VReg {
        return stackLayout.localReg(index)
    }

    private mutating func emit(
        _ instruction: Instruction,
        resultRelink: ISeqBuilder.ResultRelink? = nil,
        result: VReg? = nil,
        fusable: (condition: FusableCondition, result: VReg, start: MetaProgramCounter?)? = nil,
        fusablePrefix: (position: MetaProgramCounter, make: () -> Instruction)? = nil,
        binary:
            (
                type: ValueType, op: BinBinOp, lhs: VReg, rhs: VReg,
                rhsConstant: UntypedValue?,
                prefix: (position: MetaProgramCounter, make: () -> Instruction)?
            )? = nil,
        globalSet: (globalIndex: UInt32, source: ValueSource, valueHeight: Int, slotHeight: Int)? = nil,
        accCompare: ISeqBuilder.AccCompare? = nil,
        accProducer:
            (
                type: ValueType, toIreg: (() -> Instruction)?, toFreg: (() -> Instruction)?,
                reemitPlain: () -> Instruction
            )? = nil,
        accAndSlot: (type: ValueType, make: (VReg) -> Instruction, reemitPlain: (VReg) -> Instruction)? = nil,
        accHolds: VReg? = nil
    ) {
        let oldPC = iseqBuilder.insertingPC
        iseqBuilder.emit(
            instruction, resultRelink: resultRelink, result: result, fusable: fusable,
            fusablePrefix: fusablePrefix,
            binary: binary, globalSet: globalSet, accCompare: accCompare, accProducer: accProducer,
            accAndSlot: accAndSlot,
            accHolds: accHolds)
        self.updateInstructionMapping(from: oldPC)
    }

    /// Emit `dest = copy source`, unless the copy is provably a no-op or can be
    /// folded into the copy that precedes it.
    ///
    /// Two shapes are dropped here:
    /// - `copy A <- A`, which never does anything;
    /// - `copy B <- A` immediately followed by `copy A <- B`. The second copy
    ///   writes back the value the first one just read, so `A` already holds
    ///   it. `ISeqBuilder.lastCopy` only reports the previous copy when it is
    ///   still the last thing in the buffer *and* no label is pinned between
    ///   the two, i.e. when the first copy is guaranteed to have run.
    ///
    /// And one is folded: two adjacent copies become a single `copyStack2`
    /// (issue 034). CoreMark executes 78.6 M adjacent copy pairs, 2.3% of all
    /// its dispatches. The fold is a peephole under exactly ``lastCopy``'s
    /// conditions -- the previous copy is still the last thing in the buffer and
    /// no label lets control reach this point without having run it -- plus one
    /// data condition: the pair must not be a *sequential* move, i.e. this
    /// copy's source must not be the previous copy's destination, because
    /// `copyStack2` reads both sources before writing either. A real swap
    /// (`copy B <- A ; copy A <- B`) never reaches that test: it is dropped by
    /// the inverse-copy rule above.
    ///
    /// The fused instruction is deliberately *not* itself a ``lastCopy``
    /// candidate, so three adjacent copies lower to `copyStack2 ; copyStack`
    /// rather than trying to grow further, and the copy-into-branch fusion of
    /// issue 025 sees no candidate in front of a branch that follows a pair.
    ///
    /// - Returns: whether an instruction was emitted.
    @discardableResult
    private mutating func emitCopyStack(from source: VReg, to dest: VReg) -> Bool {
        guard source != dest else { return false }
        if let previous = iseqBuilder.lastCopy, previous.source == dest, previous.dest == source {
            return false
        }
        // Issue 032: `t = <op> ...; copy a <- b; copy dest <- t` becomes
        // `acc = <op> ...; copy a <- b; accToSlot dest`. The producer keeps its
        // value in `ireg` across the intervening copy -- a leaf handler that
        // hands the register on untouched -- so the loop-carried value makes one
        // store-to-load forwarding hop instead of two. `fibonacci-iter`'s
        // `(a, b) <- (b, a + b)` swap is the shape this exists for.
        if usesSlotAndAccumulator, let across = iseqBuilder.accProducerAcrossCopy,
            across.producer.result == source, let toIreg = across.producer.toIreg
        {
            let copy = across.copy
            rewindProducerIntoAccumulator(across.producer, toIreg)
            // Replayed verbatim, in its original position relative to the
            // producer, so the three instructions still run in program order.
            emitCopyStackUnconditionally(from: copy.source, to: copy.dest)
            let oldPC = iseqBuilder.insertingPC
            iseqBuilder.emit(.accToSlot(Instruction.AccStoreOperand(result: LLVReg(dest))))
            self.updateInstructionMapping(from: oldPC)
            return true
        }
        // A *sequential* move (`copy a <- b ; copy c <- a`) reads what the first
        // copy wrote, which `copyStack2` cannot express -- but `a` and `b` hold
        // the same value once the first copy has run, so reading `b` instead is
        // the same rewrite the copy-into-load superinstruction does, and the
        // pair becomes legal (issue 049). 41 static sites in the corpus.
        var source = source
        if let previous = iseqBuilder.lastCopy, previous.dest == source {
            source = previous.source
        }
        if let previous = iseqBuilder.lastCopy, previous.dest != source,
            let taken = iseqBuilder.takeFusableCopy()
        {
            // The accumulator survives a pair of copies exactly as it survives
            // one: `copyStack2`'s handler is a leaf and hands `ireg` on, unless
            // one of the two destinations is the slot it stands in for.
            let accStillHeld = iseqBuilder.accHeld.flatMap {
                ($0 == taken.dest || $0 == dest) ? nil : $0
            }
            iseqBuilder.emit(
                .copyStack2(
                    Instruction.CopyStack2Operand(
                        source0: taken.source, dest0: taken.dest,
                        source1: source, dest1: dest)),
                copyPair: (
                    first: (source: taken.source, dest: taken.dest),
                    second: (source: source, dest: dest)
                ),
                accHolds: accStillHeld
            )
            // The debug mapping is deliberately not rewound, for the reason
            // given in `takeCopyToFuseIntoBranch`: the replacement starts at the
            // same slot and begins with the same copy.
            self.updateInstructionMapping(from: taken.position)
            return true
        }
        let oldPC = iseqBuilder.insertingPC
        // A `copyStack` handler is a leaf: it hands the accumulator on
        // untouched, so a copy emitted between an accumulator producer and the
        // back edge that reads `ireg` does not invalidate it. It does when it
        // overwrites the slot the accumulator is standing in for.
        let accStillHeld = iseqBuilder.accHeld.flatMap { $0 == dest ? nil : $0 }
        iseqBuilder.emit(
            .copyStack(Instruction.CopyStackOperand(source: LVReg(source), dest: LVReg(dest))),
            copy: (source: source, dest: dest),
            accHolds: accStillHeld
        )
        self.updateInstructionMapping(from: oldPC)
        return true
    }

    /// Emits `dest = copy source` with none of ``emitCopyStack(from:to:)``'s
    /// peepholes, for replaying a copy the accumulator fold rewound away
    /// (issue 032).
    ///
    /// The copy is being re-emitted exactly as it already stood in the buffer,
    /// so re-running the peepholes could only drop it -- and it must not be
    /// dropped: the inverse-copy rule in particular reasons about the *previous*
    /// copy, which the rewind has just removed.
    private mutating func emitCopyStackUnconditionally(from source: VReg, to dest: VReg) {
        let oldPC = iseqBuilder.insertingPC
        iseqBuilder.emit(
            .copyStack(Instruction.CopyStackOperand(source: LVReg(source), dest: LVReg(dest))),
            copy: (source: source, dest: dest)
        )
        self.updateInstructionMapping(from: oldPC)
    }

    @discardableResult
    private mutating func emitCopyValueSlots(_ type: ValueType, from source: VReg, to dest: VReg) -> Bool {
        var copied = false
        for offset in 0..<type.stackSlotCount {
            copied = emitCopyStack(from: source + VReg(slotIndex: offset), to: dest + VReg(slotIndex: offset)) || copied
        }
        return copied
    }

    /// Check that materializing the top `depth` values does not reach into an
    /// enclosing control frame.
    ///
    /// Materialization rewrites the value-stack entry to
    /// ``MetaValueOnStack/stack(_:)`` for the rest of translation, but emits its
    /// copy at the current position. That is only sound when the copy dominates
    /// every later read, which holds within the innermost frame -- straight-line
    /// code since the frame was entered -- but not for values belonging to an
    /// enclosing frame: a path that skips this point would leave the slot
    /// undefined while translation assumes it holds the value. Block-like
    /// constructs therefore materialize their whole stack on entry, and this
    /// check catches any site that reintroduces the hazard.
    private func assertPreservationStaysInCurrentFrame(depth: Int, caller: StaticString = #function) {
        #if DEBUG
            guard let frame = try? controlStack.currentFrame() else { return }
            for offset in 0..<Swift.min(depth, valueStack.valueHeight) {
                let index = valueStack.valueHeight - 1 - offset
                guard index < frame.valueStackHeight else { continue }
                assert(
                    valueStack.isMaterialized(at: index),
                    "[\(caller)] value at stack index \(index) belongs to an enclosing"
                        + " control frame (which starts at \(frame.valueStackHeight)); its"
                        + " copy would not dominate all later reads of the slot"
                )
            }
        #endif
    }

    /// Emit copy instructions to ensure local and constant values on the logical
    /// stack are on the physical stack.
    ///
    /// > Important: This permanently rewrites the affected value-stack entries to
    /// > ``MetaValueOnStack/stack(_:)``, so every later reference to them reads the
    /// > physical slot. The copies emitted here must therefore dominate the rest of
    /// > the block, which is why block-like constructs preserve the *whole* stack on
    /// > entry rather than just their parameters: a branch nested inside the block
    /// > would otherwise materialize an enclosing frame's value on its own path only,
    /// > leaving the slot undefined on the paths that skip it.
    private mutating func preserveOnStack(depth: Int, site: StaticString = #function) {
        assertPreservationStaysInCurrentFrame(depth: depth, caller: site)
        preserveLocalsOnStack(depth: depth)
        for (value, dest, type) in valueStack.preserveConstsOnStack(depth: depth) {
            // A `copyStack` out of the constant pool, not a `const32` into the
            // slot: issue 025 fuses exactly this copy into the branch that
            // follows it (`copy r5 <- rC ; br_if`), and a `const32` has no
            // source register for `brIfCopy` to take over. So the constant does
            // get a pool slot here -- it is only the *operand* uses that the
            // immediate forms take away.
            emitCopyValueSlots(type, from: stackLayout.constReg(constantSlots.allocate(value)), to: dest)
        }
    }

    private mutating func preserveLocalsOnStack(_ localIndex: LocalIndex) {
        assertPreservationStaysInCurrentFrame(depth: valueStack.valueHeight)
        for (copyTo, type) in valueStack.preserveLocalsOnStack(localIndex) {
            emitCopyValueSlots(type, from: localReg(localIndex), to: copyTo)
        }
    }

    /// Emit copy instructions to ensure local variable values on the logical
    /// stack are on the physical stack.
    ///
    /// - Parameter depth: The depth of the logical stack to ensure the values
    ///   are on the physical stack.
    private mutating func preserveLocalsOnStack(depth: Int) {
        for (sourceLocal, destReg, type) in valueStack.preserveLocalsOnStack(depth: depth) {
            emitCopyValueSlots(type, from: localReg(sourceLocal), to: destReg)
        }
    }

    /// Perform a precondition check for pop operation on value stack.
    ///
    /// - Parameter typeHint: A type expected to be popped. Only used for diagnostic purpose.
    /// - Returns: `true` if check succeed. `false` if the pop operation is going to be performed in unreachable code path.
    private func checkBeforePop(typeHint: ValueType?, depth: Int = 0, controlFrame: ControlStack.ControlFrame) throws(WasmKitError) -> Bool {
        if _slowPath(valueStack.valueHeight - depth <= controlFrame.valueStackHeight) {
            if controlFrame.reachable {
                throw WasmKitError(message: .expectedTypeOnStackButEmpty(expected: typeHint))
            }
            // Too many pop on unreachable path is ignored
            return false
        }
        return true
    }
    private func checkBeforePop(typeHint: ValueType?, depth: Int = 0) throws(WasmKitError) -> Bool {
        let controlFrame = try controlStack.currentFrame()
        return try self.checkBeforePop(typeHint: typeHint, depth: depth, controlFrame: controlFrame)
    }
    /// Writes a constant straight into `result` with `const32`/`const64`.
    ///
    /// Used for `local.set $x (i32.const c)`, the one place a constant reaches a
    /// fixed slot without a copy that some later fusion wants to absorb. The
    /// preserve/argument/result paths deliberately copy out of the constant pool
    /// instead; see `preserveOnStack`.
    private mutating func emitConstant(_ value: UntypedValue, type: ValueType, to result: VReg) {
        let is32Bit = type == .i32 || type == .f32
        if is32Bit {
            emit(.const32(Instruction.Const32Operand(value: UInt32(truncatingIfNeeded: value.storage), result: LVReg(result))))
        } else {
            emit(.const64(Instruction.Const64Operand(value: value, result: LLVReg(result))))
        }
    }

    /// The frame slot `source` already occupies, or `nil` for a constant that
    /// does not have a pool slot yet.
    ///
    /// The non-allocating half of ``ensureOnVReg(_:)``, for the accumulator
    /// peephole: matching an operand against the register the previous
    /// instruction wrote must not hand a pool slot to a constant that the
    /// immediate form is about to encode instead (issue 003's ordering). Unlike
    /// ``ValueSource/stackRegister`` it also reports a **local**'s slot, which
    /// is what issue 031 needs -- a value issue 008 relinked into a local is
    /// read back as `.local(i)`, not as the temporary the producer nominally
    /// wrote.
    private func existingSlot(of source: ValueSource) -> VReg? {
        switch source {
        case .vreg(let register): return register
        case .local(let index): return localReg(index)
        case .const: return nil
        }
    }

    private mutating func ensureOnVReg(_ source: ValueSource) -> VReg {
        // TODO: Copy to stack if source is on preg
        // let copyTo = valueStack.stackRegBase + VReg(slotIndex: valueStack.slotHeight)
        switch source {
        case .vreg(let register):
            return register
        case .local(let index):
            return stackLayout.localReg(index)
        case .const(let value, _):
            // The constant is read as a register here, so it does need a pool
            // slot; this is the only place one is handed out.
            return stackLayout.constReg(constantSlots.allocate(value))
        }
    }
    private mutating func ensureOnStack(_ source: ValueSource, type: ValueType) -> VReg {
        let copyTo = valueStack.stackRegBase + VReg(slotIndex: valueStack.slotHeight)
        switch source {
        case .vreg(let vReg):
            return vReg
        case .local(let localIndex):
            emitCopyValueSlots(type, from: localReg(localIndex), to: copyTo)
            return copyTo
        case .const(let value, _):
            // See `preserveOnStack` for why this copies out of the pool rather
            // than materializing the constant in place.
            emitCopyValueSlots(type, from: stackLayout.constReg(constantSlots.allocate(value)), to: copyTo)
            return copyTo
        }
    }
    private mutating func popOperand(_ type: ValueType) throws(WasmKitError) -> ValueSource? {
        guard try checkBeforePop(typeHint: type) else {
            return nil
        }
        let source = try valueStack.pop(type)
        // Audit (issue 008): this used to reset unconditionally. Only the pop
        // of the last emission's own result has to close the window -- popping
        // anything else leaves the emission the last instruction in the buffer
        // and therefore still a legal relink / fusion / inverse-copy candidate.
        iseqBuilder.resetLastEmission(ifResultIs: source.stackRegister)
        return source
    }

    private mutating func popOnStackOperand(_ type: ValueType) throws(WasmKitError) -> VReg? {
        guard let op = try popOperand(type) else { return nil }
        return ensureOnStack(op, type: type)
    }

    private mutating func popVRegOperand(_ type: ValueType) throws(WasmKitError) -> VReg? {
        guard let op = try popOperand(type) else { return nil }
        return ensureOnVReg(op)
    }

    private mutating func popAnyOperand() throws(WasmKitError) -> (MetaValue, ValueSource?) {
        guard try checkBeforePop(typeHint: nil) else {
            return (.unknown, nil)
        }
        let popped = try valueStack.pop()
        // See `popOperand` for why this is conditional.
        iseqBuilder.resetLastEmission(ifResultIs: popped.1.stackRegister)
        return popped
    }

    @discardableResult
    private mutating func popPushValues(_ valueTypes: [ValueType]) throws(WasmKitError) -> (valueHeight: Int, slotHeight: Int) {
        var values: [ValueSource?] = []
        for type in valueTypes.reversed() {
            values.append(try popOperand(type))
        }
        let stackHeight = (valueHeight: self.valueStack.valueHeight, slotHeight: self.valueStack.slotHeight)
        for (type, value) in zip(valueTypes, values.reversed()) {
            switch value {
            case .local(let localIndex):
                // Re-push local variables to the stack
                _ = try valueStack.pushLocal(localIndex, locals: &locals)
            case .vreg, nil:
                _ = valueStack.push(type)
            case .const(let value, let type):
                valueStack.pushConst(value, type: type)
            }
        }
        return stackHeight
    }

    private func checkStackTop(_ valueTypes: [ValueType]) throws(WasmKitError) {
        for (stackDepth, type) in valueTypes.reversed().enumerated() {
            guard try checkBeforePop(typeHint: type, depth: stackDepth) else { return }
            let actual = valueStack.peekType(depth: stackDepth)
            switch actual {
            case .some(let actualType):
                guard actualType == type else {
                    throw WasmKitError(message: .expectedTypeOnStack(expected: type, actual: actualType))
                }
            case .unknown: break
            }
        }
    }

    private mutating func visitReturnLike() throws(WasmKitError) {
        try copyValuesIntoResultSlots(self.type.results, frameHeader: stackLayout.frameHeader)
    }

    /// Pop values from the stack and copy them to the return slots.
    ///
    /// - Parameter valueTypes: The types of the values to copy.
    private mutating func copyValuesIntoResultSlots(_ valueTypes: [ValueType], frameHeader: FrameHeaderLayout) throws(WasmKitError) {
        var copies: [(source: VReg, dest: VReg, type: ValueType)] = []
        for (index, resultType) in valueTypes.enumerated().reversed() {
            guard let operand = try popOperand(resultType) else { continue }
            var source = ensureOnVReg(operand)
            if case .local(let localIndex) = operand, stackLayout.isParameter(localIndex) {
                // Parameter space is shared with return values, so we need to copy it to the stack
                // before copying to the return slot to avoid overwriting the parameter value.
                let copyTo = valueStack.stackRegBase + VReg(slotIndex: valueStack.slotHeight)
                emitCopyValueSlots(resultType, from: localReg(localIndex), to: copyTo)
                source = copyTo
            }
            let dest = frameHeader.returnReg(index)
            copies.append((source, dest, resultType))
        }
        for (source, dest, type) in copies {
            emitCopyValueSlots(type, from: source, to: dest)
        }
    }

    /// Pop values from the stack and copy them to the parameter slots.
    ///
    /// This is used by `return_call`-like instructions which rewrite the current frame header
    /// to the callee's frame header layout.
    private mutating func copyValuesIntoParamSlots(_ valueTypes: [ValueType], frameHeader: FrameHeaderLayout) throws(WasmKitError) {
        var copies: [(source: VReg, dest: VReg, type: ValueType)] = []
        for (index, paramType) in valueTypes.enumerated().reversed() {
            guard let operand = try popOperand(paramType) else { continue }
            var source = ensureOnVReg(operand)
            if case .local(let localIndex) = operand, stackLayout.isParameter(localIndex) {
                // Parameter space is shared with frame header slots, so copy to stack first
                // to avoid overwriting when the destination is also in the frame header.
                let copyTo = valueStack.stackRegBase + VReg(slotIndex: valueStack.slotHeight)
                emitCopyValueSlots(paramType, from: localReg(localIndex), to: copyTo)
                source = copyTo
            }
            let dest = frameHeader.paramReg(index)
            copies.append((source, dest, paramType))
        }
        for (source, dest, type) in copies {
            emitCopyValueSlots(type, from: source, to: dest)
        }
    }

    @discardableResult
    private mutating func copyOnBranch(targetFrame frame: ControlStack.ControlFrame) throws(WasmKitError) -> Bool {
        let depthValues = min(frame.copyTypes.count, valueStack.valueHeight - frame.valueStackHeight)
        preserveOnStack(depth: depthValues)
        let copyCount = Int(frame.copySlotCount)
        let sourceBase = valueStack.stackRegBase + VReg(slotIndex: valueStack.slotHeight)
        let destBase = valueStack.stackRegBase + VReg(slotIndex: frame.slotStackHeight)
        var emittedCopy = false
        for i in (0..<copyCount).reversed() {
            let source = sourceBase + VReg(slotIndex: -1 - i)
            let dest: VReg
            if case .block(root: true) = frame.kind {
                guard frame.copySlotCount > 0 else { continue }
                dest = returnReg(0) + VReg(slotIndex: copyCount - 1 - i)
            } else {
                dest = destBase + VReg(slotIndex: copyCount - 1 - i)
            }
            let copied = emitCopyStack(from: source, to: dest)
            emittedCopy = emittedCopy || copied
        }
        return emittedCopy
    }
    private mutating func translateReturn() throws(WasmKitError) {
        if isIntercepting {
            // Emit `onExit` instruction before every `return` instruction
            emit(.onExit(functionIndex))
        }
        // Clean up all exception handlers before returning from the function
        let handlersToUnwind = controlStack.catchHandlersToUnwind(
            relativeDepth: UInt32(controlStack.numberOfFrames - 1)
        )
        if handlersToUnwind > 0 {
            emit(.catchHandlersEnd(Instruction.CatchHandlersEndOperand(count: handlersToUnwind)))
        }
        try visitReturnLike()
        let oldPC = iseqBuilder.insertingPC
        iseqBuilder.emit(._return(returnOperand))
        self.updateInstructionMapping(from: oldPC)
    }
    private mutating func markUnreachable() throws(WasmKitError) {
        try controlStack.markUnreachable()
        let currentFrame = try controlStack.currentFrame()
        try valueStack.truncate(height: currentFrame.valueStackHeight)
    }

    /// The extent of the frame this function addresses, as the closed range
    /// `[lowest, highest]` of slot indices relative to `sp`.
    ///
    /// The lowest is the start of the frame header (parameters and results live
    /// below `sp`); the highest is the top of the value stack, or the `spAddend`
    /// of the widest call, whichever reaches further.
    private var frameSlotIndexExtent: (lowest: Int, highest: Int) {
        (
            lowest: -stackLayout.frameHeader.size,
            highest: max(maxFrameSlotIndex, stackLayout.stackRegBaseSlotIndex + valueStack.maxSlotHeight)
        )
    }

    /// Rejects a function whose frame does not fit the pre-shifted ``VReg``
    /// encoding.
    ///
    /// ``VReg`` stores a slot's byte offset rather than its index, which saves an
    /// `lsl #3` per 32-bit operand access at the cost of three bits of range: only
    /// slots `VReg.minSlotIndex...VReg.maxSlotIndex` are addressable. Out-of-range
    /// indices wrap silently while a function is being translated, so this check
    /// runs before the instruction sequence built from them is handed out.
    private func checkFrameFitsVRegRange() throws(WasmKitError) {
        let extent = frameSlotIndexExtent
        guard VReg.canRepresent(slotIndex: extent.lowest), VReg.canRepresent(slotIndex: extent.highest) else {
            throw WasmKitError(
                "The frame of this function is too large for the interpreter: it needs slots "
                    + "\(extent.lowest)...\(extent.highest), but only "
                    + "\(VReg.minSlotIndex)...\(VReg.maxSlotIndex) are addressable"
            )
        }
    }

    /// Rejects a function whose instruction sequence is longer than a
    /// ``BrOffset`` can address.
    ///
    /// Branch offsets are pre-scaled byte deltas (issue 026), so an `Int32`
    /// covers +-2 GiB of sequence, i.e. 268 M code slots -- five orders of
    /// magnitude more than the largest function in any module in the benchmark
    /// suite, but the encoding wraps rather than traps, so the sequence length
    /// is validated once here, exactly like ``checkFrameFitsVRegRange`` does for
    /// ``VReg``. Any offset inside the sequence is bounded by its length.
    private static func checkIseqFitsBrOffsetRange(slotCount: Int) throws(WasmKitError) {
        guard slotCount <= BrOffset.maxIseqSlotCount else {
            throw WasmKitError(
                "The instruction sequence of this function is too large for the interpreter: "
                    + "\(slotCount) code slots, but branches can only address \(BrOffset.maxIseqSlotCount)"
            )
        }
    }

    private consuming func finalize() throws(WasmKitError) -> InstructionSequence {
        if controlStack.numberOfFrames > 1 {
            throw WasmKitError(message: .expectedMoreEndInstructions(count: controlStack.numberOfFrames - 1))
        }
        try checkFrameFitsVRegRange()
        // Check dangling labels
        try iseqBuilder.assertDanglingLabels()

        let oldPC = iseqBuilder.insertingPC
        iseqBuilder.emit(._return(returnOperand))
        self.updateInstructionMapping(from: oldPC)
        let instructions = iseqBuilder.finalize()
        try Self.checkIseqFitsBrOffsetRange(slotCount: instructions.count)
        // TODO: Figure out a way to avoid the copy here while keeping the execution performance.
        let buffer = allocator.allocateInstructions(capacity: instructions.count)
        let initializedElementsIndex = buffer.initialize(fromContentsOf: instructions)
        assert(initializedElementsIndex == instructions.endIndex)

        #if WasmDebuggingSupport
            for (iseq, canonical, emitting) in self.iseqToWasmMapping {
                self.module.withValue {
                    let absoluteIseq = iseq + buffer.baseAddress.unsafelyUnwrapped
                    $0.instructionMapping.add(canonical: canonical, emitting: emitting, iseq: absoluteIseq)
                }
            }
        #endif

        let frameInit = allocator.allocateFrameInit(
            zeroSlots: stackLayout.numberOfNonParameterLocalSlots,
            constants: self.constantSlots.values
        )
        return InstructionSequence(
            instructions: buffer,
            maxStackHeight: stackLayout.stackRegBaseSlotIndex + valueStack.maxSlotHeight,
            frameInit: frameInit
        )
    }

    /// Drops the debug mapping entries of instructions removed by a rewind.
    ///
    /// Without this the mapping would keep pointing a Wasm offset at bytecode
    /// that no longer exists (or, worse, at whatever gets emitted in its place).
    private mutating func rewindInstructionMapping(to position: MetaProgramCounter) {
        #if WasmDebuggingSupport
            while let last = self.iseqToWasmMapping.last, last.iseq >= position.offsetFromHead {
                self.iseqToWasmMapping.removeLast()
            }
        #endif
    }

    /// Maps the instruction head emitted at `oldPC`. Operand slots are omitted.
    private mutating func updateInstructionMapping(from oldPC: MetaProgramCounter) {
        #if WasmDebuggingSupport
            guard self.module.isDebuggable, let canonical = self.currentRunStartWasm,
                oldPC.offsetFromHead < self.iseqBuilder.insertingPC.offsetFromHead
            else { return }

            self.iseqToWasmMapping.append((oldPC.offsetFromHead, canonical, self.binaryOffset))
            self.hasEmittedSinceLastInstruction = true
        #endif
    }

    // MARK: Main entry point

    /// Translate a Wasm expression into a sequence of instructions.
    consuming func translate(code: Code) throws(WasmKitError) -> InstructionSequence {
        if isIntercepting {
            // Emit `onEnter` instruction at the beginning of the function
            emit(.onEnter(functionIndex))
        }
        var parser = ExpressionParser(code: code)
        while let visit = try WasmKitError.wrap({ () throws(WasmParserError) in try parser.parse() }) {
            do throws(WasmKitError) {
                try visit(visitor: &self)
            } catch {
                var errorWithOffset = error
                if errorWithOffset.location == nil {
                    errorWithOffset.location = self.binaryOffset
                }
                throw errorWithOffset
            }
        }
        return try finalize()
    }

    // MARK: - Visitor

    mutating func visitUnreachable() throws(WasmKitError) -> Output {
        emit(.unreachable)
        try markUnreachable()
    }
    mutating func visitNop() -> Output {
        emit(.nop)
    }

    mutating func visitBlock(blockType: WasmParser.BlockType) throws(WasmKitError) -> Output {
        let blockType = try module.resolveBlockType(blockType)
        let endLabel = iseqBuilder.allocLabel()
        self.preserveOnStack(depth: self.valueStack.valueHeight)
        let stackHeight = try popPushValues(blockType.parameters)
        controlStack.pushFrame(
            ControlStack.ControlFrame(
                blockType: blockType,
                valueStackHeight: stackHeight.valueHeight,
                slotStackHeight: stackHeight.slotHeight,
                continuation: endLabel,
                kind: .block
            )
        )
    }

    mutating func visitLoop(blockType: WasmParser.BlockType) throws(WasmKitError) -> Output {
        let blockType = try module.resolveBlockType(blockType)
        preserveOnStack(depth: self.valueStack.valueHeight)
        for param in blockType.parameters.reversed() {
            _ = try popOperand(param)
        }
        // Audit (issue 008): the reset that used to sit before this `putLabel`
        // is subsumed by it. Pinning the loop header raises
        // `highestPinnedLabelOffset` above anything emitted before the loop, so
        // `relinkLastInstructionResult(from:to:)` (and `canRewind`) refuse to
        // touch an instruction from outside the body -- which is exactly the
        // hazard the reset existed for: the body runs many times, the producer
        // once.
        let stackHeight = (valueHeight: self.valueStack.valueHeight, slotHeight: self.valueStack.slotHeight)
        // Issue 012 stage 1b: seed `ireg` with the loop's last block parameter
        // *before* the header label, so that every path into the body -- the
        // entry edge here and every back edge -- delivers it in the register.
        // The seed costs one dispatch per loop entry and is wasted when the
        // body's first instruction turns out not to read the parameter, which
        // is why only a `loop` that actually has a scalar integer parameter
        // gets one. See `ControlFrame.accParameter`.
        let accParameter = self.accLoopParameter(blockType, slotHeight: stackHeight.slotHeight)
        if let accParameter {
            emit(
                .slotToAcc(Instruction.AccOperand(operand: accParameter.slot)),
                accHolds: accParameter.slot)
        }
        let headLabel = iseqBuilder.putLabel()
        for param in blockType.parameters {
            _ = valueStack.push(param)
        }
        var frame = ControlStack.ControlFrame(
            blockType: blockType,
            valueStackHeight: stackHeight.valueHeight,
            slotStackHeight: stackHeight.slotHeight,
            continuation: headLabel,
            kind: .loop
        )
        frame.accParameter = accParameter
        frame.bodyStart = iseqBuilder.insertingPC
        controlStack.pushFrame(frame)
    }

    /// The slot and type of the block parameter a `loop` may carry round its
    /// back edge in the integer accumulator, or `nil` when it may not.
    ///
    /// Only the *last* parameter qualifies: it is the top of the operand stack
    /// at the header, so it is the one the body's first instruction pops.
    private func accLoopParameter(
        _ blockType: FunctionType, slotHeight: Int
    ) -> (slot: VReg, type: ValueType)? {
        guard usesAccumulator, let last = blockType.parameters.last else { return nil }
        // In unreachable code the parameters were never really popped, so the
        // slot computed below would sit above the frame. Nothing would execute
        // it, but there is no reason to emit it.
        guard (try? controlStack.currentFrame())?.reachable == true else { return nil }
        guard last == .i32 || last == .i64 else { return nil }
        let slotCount = blockType.parameters.reduce(into: 0) { $0 += $1.stackSlotCount }
        let base = valueStack.stackRegBase + VReg(slotIndex: slotHeight)
        return (base + VReg(slotIndex: slotCount - last.stackSlotCount), last)
    }

    /// The `VReg` a value stack entry lives in, without materializing anything.
    ///
    /// `nil` for a constant that has not been given a pool slot yet (issue 003
    /// hands one out only when the constant is read as a register). The only
    /// caller compares the result against the register a previous *instruction*
    /// wrote, which a constant never is, so `nil` is simply "not that register".
    private func vreg(of source: ValueSource) -> VReg? {
        switch source {
        case .vreg(let register): return register
        case .local(let index): return stackLayout.localReg(index)
        case .const: return nil
        }
    }

    /// The slot of the enclosing loop's accumulator parameter, when the
    /// instruction about to be emitted is the *first* of the loop body and may
    /// therefore read it out of `ireg`.
    ///
    /// Being first is what makes the value's live range one dispatch long on
    /// every path into the header -- the entry edge's `slotToAcc` and every
    /// back edge end immediately before it -- which is the property the ABI's
    /// "the accumulator is dead everywhere else" rule needs.
    private func accLoopParameterToTake(_ type: ValueType) -> VReg? {
        guard usesAccumulator, let frame = try? controlStack.currentFrame() else { return nil }
        guard case .loop = frame.kind, !frame.accParameterTaken else { return nil }
        guard let accParameter = frame.accParameter, accParameter.type == type else { return nil }
        guard frame.bodyStart?.offsetFromHead == iseqBuilder.insertingPC.offsetFromHead else {
            return nil
        }
        return accParameter.slot
    }

    /// Whether a branch to `frame` already has the loop's accumulator parameter
    /// in `ireg`, so that neither the copy into its slot nor a refill is needed.
    private func accBackEdgeIsSatisfied(targetFrame frame: ControlStack.ControlFrame) -> Bool {
        guard frame.accParameterTaken, frame.accParameter != nil else { return false }
        guard let held = iseqBuilder.accHeld else { return false }
        guard valueStack.valueHeight > frame.valueStackHeight else { return false }
        return held == vreg(of: valueStack.peek(depth: 0))
    }

    /// Undoes the loop-carried accumulator of the branch target: the body's
    /// first instruction goes back to reading the parameter's frame slot.
    ///
    /// Called from a back edge that cannot leave the value in `ireg` -- a body
    /// that called out or pinned a label, a `br_table` (whose handler hands on
    /// an indeterminate accumulator), an unwind between the two. Refilling
    /// instead would cost a dispatch *and* put back the store-to-load hop the
    /// fold removed, and would keep issue 016's landing pad alive.
    ///
    /// Sound because the parameter's frame slot is still written on every edge:
    /// nothing about the copies changed when the fold was taken. The only thing
    /// to undo is the header instruction, and its accumulator form encodes in
    /// exactly the same number of code slots as its slot form, so the patch is
    /// in place -- the same trick ``ISeqBuilder/relinkLastInstructionResult``
    /// uses. The `slotToAcc` seed on the entry edge is left where it is; it
    /// writes a register nothing reads.
    private mutating func revertAccParameter(relativeDepth: UInt32) {
        guard let revert = controlStack.takeAccParameterRevert(relativeDepth: relativeDepth)
        else { return }
        iseqBuilder.patch(at: revert.position, revert.makePlain(revert.result))
    }

    mutating func visitIf(blockType: WasmParser.BlockType) throws(WasmKitError) -> Output {
        // Captured before `popVRegOperand`, which resets the last emission.
        let fusable = iseqBuilder.fusableEmission
        let accCandidate = iseqBuilder.accProducer
        // Pop condition value
        let condition = try popVRegOperand(.i32)
        let blockType = try module.resolveBlockType(blockType)
        self.preserveOnStack(depth: self.valueStack.valueHeight)
        let endLabel = iseqBuilder.allocLabel()
        let elseLabel = iseqBuilder.allocLabel()
        for param in blockType.parameters.reversed() {
            _ = try popOperand(param)
        }
        let stackHeight = (valueHeight: self.valueStack.valueHeight, slotHeight: self.valueStack.slotHeight)
        for param in blockType.parameters {
            _ = valueStack.push(param)
        }
        controlStack.pushFrame(
            ControlStack.ControlFrame(
                blockType: blockType,
                valueStackHeight: stackHeight.valueHeight,
                slotStackHeight: stackHeight.slotHeight,
                continuation: endLabel,
                kind: .if(elseLabel: elseLabel, endLabel: endLabel, isElse: false)
            )
        )
        guard let condition = condition else { return }
        // NOTE: `preserveOnStack` above may have emitted copies; when it did,
        // `canRewind` refuses and we fall back to the unfused form.
        if let makeFused = fuseCompareIntoBranch(fusable, condition: condition) {
            let oldPC = iseqBuilder.insertingPC
            iseqBuilder.emitBranchWithLabel(endLabel, immediateSlots: makeFused.immediateSlots) { iseqBuilder, anchor, endPC in
                let targetPC = iseqBuilder.resolveLabel(elseLabel) ?? endPC
                return makeFused.make(.ifFalse, BrOffset(from: anchor, to: targetPC))
            }
            self.updateInstructionMapping(from: oldPC)
            return
        }
        // The condition may instead have been produced by the instruction right
        // before the `if`, in which case it travels in the accumulator.
        // `preserveOnStack` above may have emitted copies; `canRewind` refuses
        // when it did.
        if let producer = accConditionProducer(accCandidate, condition: condition) {
            rewindProducerIntoAccumulator(producer.producer, producer.reemit)
            let oldPC = iseqBuilder.insertingPC
            iseqBuilder.emitWithLabel(Instruction.brIfNotAcc, endLabel) { iseqBuilder, anchor, endPC in
                let targetPC = iseqBuilder.resolveLabel(elseLabel) ?? endPC
                return Instruction.BrIfAccOperand(
                    offset: BrOffset(from: anchor, to: targetPC))
            }
            self.updateInstructionMapping(from: oldPC)
            return
        }
        // `preserveOnStack` above materializes the whole stack unconditionally,
        // so its last copy folds into the condition check. Only attempted after
        // the comparison fusion has been ruled out; see `visitBrIf`.
        if let copy = takeCopyToFuseIntoBranch() {
            let oldPC = iseqBuilder.insertingPC
            emitBrIfCopy(copy, condition: condition, polarity: .ifFalse, to: endLabel) { builder, endPC in
                builder.resolveLabel(elseLabel) ?? endPC
            }
            self.updateInstructionMapping(from: oldPC)
            return
        }
        let oldPC = iseqBuilder.insertingPC
        iseqBuilder.emitWithLabel(Instruction.brIfNot, endLabel) { iseqBuilder, anchor, endPC in
            let targetPC: MetaProgramCounter
            if let elsePC = iseqBuilder.resolveLabel(elseLabel) {
                targetPC = elsePC
            } else {
                targetPC = endPC
            }
            let elseOrEnd = BrOffset(from: anchor, to: targetPC)
            return Instruction.BrIfOperand(condition: LVReg(condition), offset: elseOrEnd)
        }
        self.updateInstructionMapping(from: oldPC)
    }

    mutating func visitElse() throws(WasmKitError) -> Output {
        var frame = try controlStack.currentFrame()
        guard case .if(let elseLabel, let endLabel, _) = frame.kind else {
            throw WasmKitError(message: .expectedIfControlFrame)
        }
        preserveOnStack(depth: valueStack.valueHeight - frame.valueStackHeight)
        try controlStack.resetReachability()
        // Audit (issue 008): no reset needed. The `br` emitted right below goes
        // through `emitWithLabel`, which advances the insertion point without
        // recording a last emission, so every consumer's
        // "nothing emitted since" check already fails; and `elseLabel` is
        // pinned at the end of this function, above anything in the `then` arm.
        // The `then` arm's results were just materialized by `preserveOnStack`;
        // the last of those copies folds into the jump over the `else` arm.
        let fusedCopy = takeCopyToFuseIntoBranch()
        let oldPC = iseqBuilder.insertingPC
        if let fusedCopy {
            emitBrCopy(fusedCopy, to: endLabel)
        } else {
            iseqBuilder.emitWithLabel(Instruction.br, endLabel) { _, anchor, endPC in
                BrOffset(from: anchor, to: endPC)
            }
        }
        self.updateInstructionMapping(from: oldPC)
        for result in frame.blockType.results.reversed() {
            guard try checkBeforePop(typeHint: result, controlFrame: frame) else { continue }
            _ = try valueStack.pop(result)
        }
        guard valueStack.valueHeight == frame.valueStackHeight else {
            throw WasmKitError(message: .valuesRemainingAtEndOfBlock)
        }
        guard valueStack.slotHeight == frame.slotStackHeight else {
            throw WasmKitError(message: .valuesRemainingAtEndOfBlock)
        }
        _ = controlStack.popFrame()
        frame.kind = .if(elseLabel: elseLabel, endLabel: endLabel, isElse: true)
        frame.reachable = true
        controlStack.pushFrame(frame)

        // Re-push parameters
        for parameter in frame.blockType.parameters {
            _ = valueStack.push(parameter)
        }
        try iseqBuilder.pinLabelHere(elseLabel)
    }

    mutating func visitEnd() throws(WasmKitError) -> Output {
        let toBePopped = try controlStack.currentFrame()
        // Audit (issue 008): this one is load-bearing and stays. Ending a
        // `loop` pins no label, so without it an instruction emitted inside the
        // body would still look relinkable to a `local.set` *after* the loop --
        // and redirecting it would make every iteration write that local,
        // clobbering it for the reads earlier in the body.
        iseqBuilder.resetLastEmission()
        if case .block(root: true) = toBePopped.kind {
            try translateReturn()
            guard valueStack.valueHeight == toBePopped.valueStackHeight else {
                throw WasmKitError(message: .valuesRemainingAtEndOfBlock)
            }
            guard valueStack.slotHeight == toBePopped.slotStackHeight else {
                throw WasmKitError(message: .valuesRemainingAtEndOfBlock)
            }
            try iseqBuilder.pinLabelHere(toBePopped.continuation)
            return
        }

        if case .if(_, _, isElse: false) = toBePopped.kind {
            let blockType = toBePopped.blockType
            guard blockType.parameters == blockType.results else {
                throw WasmKitError(message: .parameterResultTypeMismatch(blockType: blockType))
            }
        }

        preserveOnStack(depth: Int(valueStack.valueHeight - toBePopped.valueStackHeight))
        switch toBePopped.kind {
        case .block:
            try iseqBuilder.pinLabelHere(toBePopped.continuation)
        case .loop: break
        case .if:
            try iseqBuilder.pinLabelHere(toBePopped.continuation)
        case .tryTable(let catchCount):
            emit(.catchHandlersEnd(Instruction.CatchHandlersEndOperand(count: catchCount)))
            try iseqBuilder.pinLabelHere(toBePopped.continuation)
        }
        for result in toBePopped.blockType.results.reversed() {
            guard try checkBeforePop(typeHint: result, controlFrame: toBePopped) else { continue }
            _ = try valueStack.pop(result)
        }
        guard valueStack.valueHeight == toBePopped.valueStackHeight else {
            throw WasmKitError(message: .valuesRemainingAtEndOfBlock)
        }
        guard valueStack.slotHeight == toBePopped.slotStackHeight else {
            throw WasmKitError(message: .valuesRemainingAtEndOfBlock)
        }
        for result in toBePopped.blockType.results {
            _ = valueStack.push(result)
        }
        _ = controlStack.popFrame()
    }

    private static func computePopCount(
        destination: ControlStack.ControlFrame,
        currentFrame: ControlStack.ControlFrame,
        currentHeight: Int
    ) throws(WasmKitError) -> UInt32 {
        let popCount: UInt32
        if _fastPath(currentFrame.reachable) {
            let count = currentHeight - Int(destination.copySlotCount) - destination.slotStackHeight
            guard count >= 0 else {
                throw WasmKitError(message: .stackHeightUnderflow(available: currentHeight, required: destination.slotStackHeight + Int(destination.copySlotCount)))
            }
            popCount = UInt32(count)
        } else {
            // Slow path: This path is taken when "br" is placed after "unreachable"
            // It's ok to put the fake popCount because it will not be executed at runtime.
            popCount = 0
        }
        return popCount
    }

    /// Which way a conditional branch tests the popped `i32` condition.
    fileprivate enum FusedBranchPolarity {
        /// Branch when the condition is non-zero (`brIf`).
        case ifTrue
        /// Branch when the condition is zero (`brIfNot`).
        case ifFalse

        var flipped: FusedBranchPolarity { self == .ifTrue ? .ifFalse : .ifTrue }
    }

    /// Builds a fused compare+branch for a given polarity and pc-relative offset.
    ///
    /// The polarity is supplied at emission time so that a branch already
    /// emitted as `ifFalse` can be re-emitted as `ifTrue` if the landing pad it
    /// skipped over turns out to be empty (see ``visitBrIf(relativeDepth:)``).
    ///
    /// `immediateSlots` has to be known *before* `make` runs, because the
    /// instruction's slots are reserved when the branch is emitted while the
    /// offset (and therefore the instruction itself) is only known once the
    /// target label is pinned. Every fused branch immediate is one code slot
    /// except the compare-with-a-constant forms, whose 32-bit immediate does
    /// not fit next to a 32-bit offset (see ``BrIfCmpImmOperand``).
    private struct FusedBranchFactory {
        let immediateSlots: Int
        let make: (_ polarity: FusedBranchPolarity, _ offset: BrOffset) -> Instruction
    }

    /// Folds a just-emitted comparison into the conditional branch about to be
    /// emitted.
    ///
    /// When `candidate` computes exactly the branch's `condition` register and
    /// is still the last thing in the instruction buffer, the comparison is
    /// removed from the buffer and a factory for the fused branch is returned.
    /// The caller must then emit that instruction at the current (rewound)
    /// insertion point; the offset it is given follows the same pc-relative
    /// convention as `brIf`.
    ///
    /// The comparison result is a temporary pushed by the comparison and popped
    /// by the branch, so dropping the write is safe: `local.set`/`local.tee`
    /// and anything else that could keep the slot alive either relinks or
    /// resets the last emission, or emits its own instruction (which makes
    /// ``ISeqBuilder/canRewind(to:)`` refuse).
    private mutating func fuseCompareIntoBranch(
        _ candidate: FusableEmission?,
        condition: VReg
    ) -> FusedBranchFactory? {
        guard let candidate, candidate.result == condition else { return nil }
        guard iseqBuilder.canRewind(to: candidate) else { return nil }

        // The comparison's own operand may itself have been produced by the
        // instruction immediately before it. When the buffer can be rewound that
        // far as well, both go: the producer comes back in its
        // accumulator-producing form and the branch reads `ireg` instead of a
        // second slot. When it cannot -- a label pinned between the two -- the
        // plain compare+branch fusion below still applies, which is why this is
        // recorded separately from the ``FusableCondition``.
        if usesAccumulator, let acc = candidate.accCompare,
            iseqBuilder.canRewind(to: acc.producerPosition)
        {
            let makeBranch = acc.makeBranch
            // The producer keeps its own guest address; see `reemitProducer`.
            reemitProducer(at: acc.producerPosition, acc.reemitProducer)
            return FusedBranchFactory(immediateSlots: 1) { polarity, offset in
                makeBranch(polarity, offset)
            }
        }

        let factory = Self.fusedBranchFactory(for: candidate.condition)
        iseqBuilder.rewind(to: candidate.position)
        self.rewindInstructionMapping(to: candidate.position)
        // The candidate was reading its left operand out of the accumulator, so
        // the rewind removed its producer too; put the producer back in its
        // plain form, which writes the operand to the slot the fused branch
        // reads. See `FusableEmission.prefix`.
        if let prefix = candidate.prefix {
            emit(prefix())
        }
        return factory
    }

    /// Folds the comparison immediately preceding the insertion point into the
    /// `select` about to be emitted there (issue 049).
    ///
    /// The same shape as ``fuseCompareIntoBranch(_:condition:)`` and with the
    /// same soundness argument: the comparison's boolean is a temporary the
    /// `select` pops, and ``ISeqBuilder/canRewind(to:)`` refuses when anything
    /// (a `preserveOnStack` copy, a constant materialization from
    /// `ensureOnVReg`) has been emitted since or when a label is pinned between
    /// the two.
    ///
    /// Unlike a branch, a `select` reads *both* of its candidates from frame
    /// slots either way, so the accumulator variant of the fusion
    /// (``ISeqBuilder/AccCompare``) is deliberately not taken here: there is no
    /// operand for `ireg` to save. The comparison is simply replaced.
    ///
    /// Returns a factory over the result register (so the emission can carry a
    /// `resultRelink`), or `nil` -- having changed nothing -- when the condition
    /// is not a fusable integer comparison.
    private mutating func fuseCompareIntoSelect(
        _ candidate: FusableEmission?,
        condition: VReg,
        onTrue: VReg,
        onFalse: VReg
    ) -> ((VReg) -> Instruction)? {
        guard let candidate, candidate.result == condition else { return nil }
        guard iseqBuilder.canRewind(to: candidate) else { return nil }
        guard
            let factory = Self.selectCmpFactory(
                for: candidate.condition, onTrue: onTrue, onFalse: onFalse)
        else { return nil }
        iseqBuilder.rewind(to: candidate.position)
        self.rewindInstructionMapping(to: candidate.position)
        // The comparison was reading its left operand out of the accumulator, so
        // the rewind removed its producer too; put the producer back in its
        // plain form. See `FusableEmission.prefix`.
        if let prefix = candidate.prefix {
            emit(prefix())
        }
        return factory
    }

    /// The fused `select` for a condition, as a factory over the result
    /// register, or `nil` when the condition has no fused `select` form.
    ///
    /// The bit tests (``FusableCondition/and``) are deliberately absent: their
    /// producer is an `i32.and`/`i64.and`, which *does* have an
    /// accumulator-producing form, so `emitSelect` reaches them through
    /// `selectAcc` (issue 029) for one code slot instead of two. Float
    /// comparisons have no family here at all, for the NaN reason
    /// `brIfCmpOps` records.
    private static func selectCmpFactory(
        for condition: FusableCondition, onTrue: VReg, onFalse: VReg
    ) -> ((VReg) -> Instruction)? {
        switch condition {
        case .compare(let kind, let lhs, let rhs):
            return kind.makeSelect(lhs: lhs, rhs: rhs, onTrue: onTrue, onFalse: onFalse)
        case .compareImm(let kind, let lhs, let imm):
            return kind.makeSelectImm(lhs: lhs, imm: imm, onTrue: onTrue, onFalse: onFalse)
        case .i32Eqz(let input):
            // `x == 0` with the constant in the instruction, which is exactly
            // what `i32.eqz` computes and what `selectI32EqImm` tests.
            return FusedCmpKind.i32Eq.makeSelectImm(
                lhs: input, imm: 0, onTrue: onTrue, onFalse: onFalse)
        case .i64Eqz(let input):
            return FusedCmpKind.i64Eq.makeSelectImm(
                lhs: input, imm: 0, onTrue: onTrue, onFalse: onFalse)
        case .negated(let inner):
            // `i32.eqz` of a condition: the same comparison with the two
            // candidates exchanged. The boolean the comparison produced is 0 or
            // 1 and `eqz` inverts it exactly, so this is not a NaN-unsafe
            // predicate complement.
            return selectCmpFactory(for: inner, onTrue: onFalse, onFalse: onTrue)
        case .and, .andImm, .floatCompare:
            return nil
        }
    }

    /// The fused branch that tests `condition`, as a function of the branch
    /// polarity and the pc-relative offset.
    private static func fusedBranchFactory(for condition: FusableCondition) -> FusedBranchFactory {
        switch condition {
        case .compare(let kind, let lhs, let rhs):
            return FusedBranchFactory(immediateSlots: 1) { polarity, offset in
                let fused = polarity == .ifTrue ? kind : kind.complement
                return fused.makeBrIf(Instruction.BrIfCmpOperand(lhs: lhs, rhs: rhs, offset: offset))
            }
        case .compareImm(let kind, let lhs, let imm):
            return FusedBranchFactory(immediateSlots: 2) { polarity, offset in
                let fused = polarity == .ifTrue ? kind : kind.complement
                return fused.makeBrIfImm(
                    Instruction.BrIfCmpImmOperand(lhs: lhs, imm: imm, offset: offset)
                )
            }
        case .floatCompare(let kind, let lhs, let rhs):
            // The polarity is part of the opcode here; see `FusedFCmpKind`.
            return FusedBranchFactory(immediateSlots: 1) { polarity, offset in
                kind.makeBrIf(polarity: polarity, lhs: lhs, rhs: rhs, offset: offset)
            }
        case .and(let width, let lhs, let rhs):
            // The polarity is part of the opcode here; see `FusedAndWidth`.
            return FusedBranchFactory(immediateSlots: 1) { polarity, offset in
                width.makeBrIf(polarity: polarity, lhs: lhs, rhs: rhs, offset: offset)
            }
        case .andImm(let width, let lhs, let imm):
            return FusedBranchFactory(immediateSlots: 2) { polarity, offset in
                width.makeBrIfImm(polarity: polarity, lhs: lhs, imm: imm, offset: offset)
            }
        case .i32Eqz(let input):
            // `eqz(x)` is non-zero exactly when `x` is zero, so the fused form
            // is just the plain branch with the opposite polarity on `x`.
            // `brIf`/`brIfNot` test `sp[i32:]`, which is exactly the width of
            // an `i32.eqz` input.
            return FusedBranchFactory(immediateSlots: 1) { polarity, offset in
                let operand = Instruction.BrIfOperand(condition: LVReg(input), offset: offset)
                switch polarity {
                case .ifTrue: return Instruction.brIfNot(operand)
                case .ifFalse: return Instruction.brIf(operand)
                }
            }
        case .i64Eqz(let input):
            // Same shape, but `brIf`/`brIfNot` would only look at the low 32
            // bits of the slot (0x1_0000_0000 is not zero yet has a zero low
            // half), so the 64-bit opcodes are used instead.
            return FusedBranchFactory(immediateSlots: 1) { polarity, offset in
                let operand = Instruction.BrIfOperand(condition: LVReg(input), offset: offset)
                switch polarity {
                case .ifTrue: return Instruction.brIfI64Eqz(operand)
                case .ifFalse: return Instruction.brIfI64Nez(operand)
                }
            }
        case .negated(let inner):
            // `i32.eqz` of a condition: the same branch with the polarity
            // flipped. This is *not* a NaN-unsafe predicate complement -- the
            // boolean the comparison produced is 0 or 1, and `eqz` inverts it
            // exactly -- so it is correct for float comparisons too.
            let innerFactory = fusedBranchFactory(for: inner)
            return FusedBranchFactory(immediateSlots: innerFactory.immediateSlots) { polarity, offset in
                innerFactory.make(polarity.flipped, offset)
            }
        }
    }

    /// A `copyStack` lifted back out of the instruction buffer so that the
    /// branch about to be emitted in its place can perform the copy itself.
    ///
    /// See ``ISeqBuilder/takeFusableCopy()`` for when this is allowed. The
    /// resulting instruction starts at ``position``, which is where the copy
    /// used to be, so a caller that maps instructions for the debugger must map
    /// the fused instruction from there.
    fileprivate struct FusedCopy {
        let source: VReg
        let dest: VReg
        let position: MetaProgramCounter
    }

    /// Folds the `copyStack` immediately preceding the insertion point into the
    /// branch about to be emitted, when there is one.
    ///
    /// Copies that carry values across a block or branch edge are emitted right
    /// before the branch (or as the tail of a landing pad the branch is the only
    /// exit of), so the pair is one dispatch more than it needs to be. The copy
    /// is unconditional with respect to the branch in both positions -- the
    /// branch is only ever reached by falling out of it -- which is what makes
    /// this a pure peephole rather than a claim about liveness: the fused
    /// handler copies and then branches, exactly as the pair did.
    private mutating func takeCopyToFuseIntoBranch() -> FusedCopy? {
        guard let copy = iseqBuilder.takeFusableCopy() else { return nil }
        // The debug mapping is deliberately *not* rewound. The replacement
        // instruction starts at the same slot and begins by performing the same
        // copy, so an entry pointing a Wasm offset at that slot still points at
        // bytecode that does what it did -- and dropping it would leave the
        // Wasm instruction that emitted the copy with no mapping at all, which
        // is how a debugger resolves a breakpoint on it. Two Wasm instructions
        // sharing one bytecode slot is what `DebuggerInstructionMapping`'s
        // canonical-run bookkeeping is for.
        return FusedCopy(source: copy.source, dest: copy.dest, position: copy.position)
    }

    /// Emit the fused copy + conditional branch replacing `copy` followed by a
    /// `brIf` (`.ifTrue`) or `brIfNot` (`.ifFalse`) on `condition`.
    ///
    /// `resolve` maps the label's pinned position to the position actually
    /// branched to, for `if`, whose branch targets the `else` when there is one.
    private mutating func emitBrIfCopy(
        _ copy: FusedCopy,
        condition: VReg,
        polarity: FusedBranchPolarity,
        to ref: LabelRef,
        resolve: @escaping (borrowing ISeqBuilder, MetaProgramCounter) -> MetaProgramCounter = { _, target in target }
    ) {
        let makeInstruction = polarity == .ifTrue ? Instruction.brIfCopy : Instruction.brIfNotCopy
        // The handler tests the condition *before* performing the copy, which
        // is what keeps its guest branch a real branch rather than a pair of
        // `csel`s. That is only equivalent to `copy ; br_if` if the copy cannot
        // change the condition slot, so when the branch tests the very slot the
        // copy writes, test the copy's source instead: after the copy the two
        // hold the same value, and the copy never writes its own source
        // (`emitCopyStack` drops `copy A <- A`).
        let condition = condition == copy.dest ? copy.source : condition
        iseqBuilder.emitWithLabel(makeInstruction, ref) { builder, anchor, target in
            let targetPC = resolve(builder, target)
            return Instruction.BrIfCopyOperand(
                source: LVReg(copy.source), dest: LVReg(copy.dest),
                condition: LVReg(condition),
                offset: BrOffset(from: anchor, to: targetPC)
            )
        }
    }

    /// Emit the fused copy + unconditional branch replacing `copy` followed by
    /// a `br`.
    private mutating func emitBrCopy(_ copy: FusedCopy, to ref: LabelRef) {
        iseqBuilder.emitWithLabel(Instruction.brCopy, ref) { _, anchor, target in
            Instruction.BrCopyOperand(
                source: LVReg(copy.source), dest: LVReg(copy.dest),
                offset: BrOffset(from: anchor, to: target)
            )
        }
    }

    private mutating func emitBranch<Immediate: InstructionImmediate>(
        _ makeInstruction: @escaping (Immediate) -> Instruction,
        relativeDepth: UInt32,
        make: @escaping (_ offset: BrOffset, _ copyCount: UInt32, _ popCount: UInt32) -> Immediate
    ) throws(WasmKitError) {
        let frame = try controlStack.branchTarget(relativeDepth: relativeDepth)
        let copyCount = frame.copySlotCount
        let popCount = try Self.computePopCount(
            destination: frame,
            currentFrame: try controlStack.currentFrame(),
            currentHeight: valueStack.slotHeight
        )

        let oldPC = iseqBuilder.insertingPC
        iseqBuilder.emitWithLabel(makeInstruction, frame.continuation) { _, anchor, continuation in
            make(BrOffset(from: anchor, to: continuation), UInt32(copyCount), popCount)
        }
        self.updateInstructionMapping(from: oldPC)
    }
    /// Emit `catchHandlersEnd` instructions for any `try_table` blocks that
    /// would be exited by branching to the given relative depth.
    private mutating func emitCatchHandlersUnwind(relativeDepth: UInt32) {
        let count = controlStack.catchHandlersToUnwind(relativeDepth: relativeDepth)
        if count > 0 {
            emit(.catchHandlersEnd(Instruction.CatchHandlersEndOperand(count: count)))
        }
    }

    mutating func visitBr(relativeDepth: UInt32) throws(WasmKitError) -> Output {
        let frame = try controlStack.branchTarget(relativeDepth: relativeDepth)

        // Copy from the stack top to the bottom to avoid overwrites
        //              [BLOCK1]
        //              [      ]
        //              [      ]
        //              [BLOCK2] () -> (i32, i64)
        // copy [1] +-->[  i32 ]
        //          +---[  i32 ]<--+ copy [2]
        //              [  i64 ]---+
        // Issue 012 stage 1b: a back edge to a loop that reads its parameter
        // out of `ireg` must leave the value there. Usually it already is --
        // the body's last accumulator instruction put it there -- and then the
        // copy into the parameter slot goes away with it.
        let accSkip = accBackEdgeIsSatisfied(targetFrame: frame)
        let handlersToUnwind = controlStack.catchHandlersToUnwind(relativeDepth: relativeDepth)
        try copyOnBranch(targetFrame: frame)
        emitCatchHandlersUnwind(relativeDepth: relativeDepth)
        // `catchHandlersEnd` hands the next handler an indeterminate
        // accumulator, so an edge behind an unwind can never deliver it either.
        if frame.accParameterTaken, !accSkip || handlersToUnwind > 0 {
            revertAccParameter(relativeDepth: relativeDepth)
        }
        if let copy = takeCopyToFuseIntoBranch() {
            let oldPC = iseqBuilder.insertingPC
            emitBrCopy(copy, to: frame.continuation)
            self.updateInstructionMapping(from: oldPC)
        } else {
            try emitBranch(Instruction.br, relativeDepth: relativeDepth) { offset, copyCount, popCount in
                return offset
            }
        }
        for type in frame.copyTypes.reversed() {
            _ = try popOperand(type)
        }
        try markUnreachable()
    }

    /// The last emission when a conditional branch emitted right here can read
    /// `condition` out of the accumulator instead of loading it from a slot.
    ///
    /// The candidate must have produced exactly this condition, still be the
    /// last thing in the buffer, and be an `i32`: `br_if` takes a Wasm `i32`
    /// condition, and `brIfAcc` accordingly tests only the accumulator's low
    /// half, exactly as `brIf` tests only `sp[i32:]` of its condition slot.
    private func accConditionProducer(
        _ candidate: ISeqBuilder.AccProducer?, condition: VReg
    ) -> (producer: ISeqBuilder.AccProducer, reemit: () -> Instruction)? {
        guard usesAccumulator, let candidate, candidate.type == .i32,
            let toIreg = candidate.toIreg,
            candidate.result == condition, iseqBuilder.canRewind(to: candidate)
        else { return nil }
        return (candidate, toIreg)
    }

    /// Rewinds `producer` into its accumulator form and emits `brIfAcc` /
    /// `brIfNotAcc` in place of the `brIf` / `brIfNot` that would have loaded
    /// the condition back out of a frame slot.
    private mutating func emitBrIfAcc(
        _ producer: (producer: ISeqBuilder.AccProducer, reemit: () -> Instruction),
        polarity: FusedBranchPolarity,
        to ref: LabelRef
    ) {
        rewindProducerIntoAccumulator(producer.producer, producer.reemit)
        let branchPC = iseqBuilder.insertingPC
        let makeInstruction = polarity == .ifTrue ? Instruction.brIfAcc : Instruction.brIfNotAcc
        iseqBuilder.emitWithLabel(makeInstruction, ref) { _, anchor, target in
            Instruction.BrIfAccOperand(
                offset: BrOffset(from: anchor, to: target))
        }
        self.updateInstructionMapping(from: branchPC)
    }

    mutating func visitBrIf(relativeDepth: UInt32) throws(WasmKitError) -> Output {
        // Captured before `popVRegOperand`, which resets the last emission.
        let fusable = iseqBuilder.fusableEmission
        let accCandidate = iseqBuilder.accProducer
        let frame = try controlStack.branchTarget(relativeDepth: relativeDepth)
        let condition = try popVRegOperand(.i32)
        let handlersToUnwind = controlStack.catchHandlersToUnwind(relativeDepth: relativeDepth)

        if frame.copySlotCount == 0 && handlersToUnwind == 0 {
            guard let condition else { return }
            // Optimization where we don't need copying values when the branch taken
            // and no exception handlers need unwinding.
            if let makeFused = fuseCompareIntoBranch(fusable, condition: condition) {
                let oldPC = iseqBuilder.insertingPC
                iseqBuilder.emitBranchWithLabel(frame.continuation, immediateSlots: makeFused.immediateSlots) { _, anchor, continuation in
                    makeFused.make(.ifTrue, BrOffset(from: anchor, to: continuation))
                }
                self.updateInstructionMapping(from: oldPC)
                return
            }
            // The condition was not a comparison, but it may still have been
            // computed by the instruction immediately before this one -- an
            // arithmetic result or a `global.get` used directly as a truth
            // value. Hand it over in the accumulator instead of storing and
            // reloading it.
            if let producer = accConditionProducer(accCandidate, condition: condition) {
                emitBrIfAcc(producer, polarity: .ifTrue, to: frame.continuation)
                return
            }
            // Only attempted after the comparison fusion has been ruled out:
            // taking the copy away would move the insertion point back onto the
            // comparison, and `fuseCompareIntoBranch` would then delete the
            // comparison *and* the copy.
            if let copy = takeCopyToFuseIntoBranch() {
                let oldPC = iseqBuilder.insertingPC
                emitBrIfCopy(copy, condition: condition, polarity: .ifTrue, to: frame.continuation)
                self.updateInstructionMapping(from: oldPC)
                return
            }
            let oldPC = iseqBuilder.insertingPC
            iseqBuilder.emitWithLabel(Instruction.brIf, frame.continuation) { _, anchor, continuation in
                Instruction.BrIfOperand(
                    condition: LVReg(condition), offset: BrOffset(from: anchor, to: continuation)
                )
            }
            self.updateInstructionMapping(from: oldPC)
            return
        }
        // Issue 012 stage 1b: read before `preserveOnStack`, which turns the
        // value stack top into a plain slot reference and would hide which
        // slot's value `ireg` is holding.
        let accSkip = accBackEdgeIsSatisfied(targetFrame: frame)
        preserveOnStack(depth: valueStack.valueHeight - frame.valueStackHeight)

        if let condition {
            // If branch taken, fallthrough to landing pad, copy stack values,
            // clean up exception handlers (if any), then branch to the actual place.
            // If branch not taken, branch to the next of the landing pad.
            //
            // (block (result i32)
            //   (i32.const 42)
            //   (i32.const 24)
            //   (local.get 0)
            //   (br_if 0) ------+
            //   (local.get 1)   |
            // )         <-------+
            //
            // [0x00] (i32.const 42 reg:0)
            // [0x01] (i32.const 24 reg:1)
            // [0x02] (local.get 0 result=reg:2)
            // [0x03] (br_if_z offset=+0x3 cond=reg:2) --+
            // [0x04] (stack.copy reg:1 -> reg:0)        |
            //        (catchHandlersEnd count=N)?        |  // only if handlersToUnwind > 0
            // [0x05] (br offset=+0x2) --------+         |
            // [0x06] (local.get 1 reg:2) <----|---------+
            // [0x07] ...              <-------+
            let onBranchNotTaken = iseqBuilder.allocLabel()
            // NOTE: `preserveOnStack` above may have emitted copies; when it did,
            // `canRewind` refuses and we fall back to the unfused form.
            let makeFused = fuseCompareIntoBranch(fusable, condition: condition)
            // Same idea as the copy-free path: the condition may have been
            // produced by the instruction right before the check, in which case
            // it travels in the accumulator. `preserveOnStack` above may have
            // emitted copies, and `canRewind` refuses when it did.
            let accProducer =
                makeFused == nil
                ? accConditionProducer(accCandidate, condition: condition) : nil
            // `preserveOnStack` above materializes the branch's operands
            // unconditionally, so its last copy can be folded into the
            // condition check. Only attempted when neither the comparison nor
            // the accumulator was used: see the note at the copy-free path.
            let fusedCopy =
                makeFused == nil && accProducer == nil ? takeCopyToFuseIntoBranch() : nil
            if let accProducer {
                // Rewinding the producer moves the insertion point back onto it,
                // so the condition check's position is only known afterwards.
                rewindProducerIntoAccumulator(accProducer.producer, accProducer.reemit)
            }
            let conditionCheckPC = iseqBuilder.insertingPC
            if let makeFused {
                iseqBuilder.emitBranchWithLabel(onBranchNotTaken, immediateSlots: makeFused.immediateSlots) { _, conditionCheckAt, continuation in
                    makeFused.make(.ifFalse, BrOffset(from: conditionCheckAt, to: continuation))
                }
            } else if accProducer != nil {
                iseqBuilder.emitWithLabel(Instruction.brIfNotAcc, onBranchNotTaken) { _, conditionCheckAt, continuation in
                    Instruction.BrIfAccOperand(
                        offset: BrOffset(from: conditionCheckAt, to: continuation))
                }
            } else if let fusedCopy {
                emitBrIfCopy(fusedCopy, condition: condition, polarity: .ifFalse, to: onBranchNotTaken)
            } else {
                iseqBuilder.emitWithLabel(Instruction.brIfNot, onBranchNotTaken) { _, conditionCheckAt, continuation in
                    return Instruction.BrIfOperand(
                        condition: LVReg(condition),
                        offset: BrOffset(from: conditionCheckAt, to: continuation)
                    )
                }
            }
            self.updateInstructionMapping(from: conditionCheckPC)
            let landingPadPC = iseqBuilder.insertingPC
            try copyOnBranch(targetFrame: frame)
            // See `visitBr`: a back edge that cannot hand the value on in
            // `ireg` undoes the fold rather than paying for a refill.
            if frame.accParameterTaken, !accSkip || handlersToUnwind > 0 {
                revertAccParameter(relativeDepth: relativeDepth)
            }

            // The landing pad only exists to run the copies (and the handler
            // unwind) on the taken path. `frame.copySlotCount != 0` does *not*
            // imply that any copy is emitted: for a `loop (param ...)`
            // back-edge the operands usually already sit in the destination
            // slots, so `copyOnBranch` emits nothing and the pad degenerates
            // into `brIfNot cond, +2 ; br target` -- two dispatches for one
            // guest branch. Collapse that into a single conditional branch
            // (fused, when the condition came from a comparison) straight to
            // the real destination.
            //
            // Only the "no copy was emitted" case is collapsed. When copies
            // *were* emitted they cannot be hoisted above the branch: they
            // write the branch target's slots, which are below the current
            // stack top and generally still live on the fall-through path (in
            // the example above reg:0 must keep holding 42 when the branch is
            // not taken). Proving those slots dead needs liveness information
            // this single-pass translator does not have, so the copying case
            // keeps the landing pad.
            let collapseLandingPad =
                handlersToUnwind == 0
                && iseqBuilder.insertingPC.offsetFromHead == landingPadPC.offsetFromHead
                && iseqBuilder.canRewind(to: conditionCheckPC)
            if collapseLandingPad {
                // The conditional branch just emitted is the only user of the
                // landing pad's label, and it is about to be removed.
                iseqBuilder.discardUnpinnedLabel(onBranchNotTaken)
                iseqBuilder.rewind(to: conditionCheckPC)
                self.rewindInstructionMapping(to: conditionCheckPC)
                if let makeFused {
                    iseqBuilder.emitBranchWithLabel(frame.continuation, immediateSlots: makeFused.immediateSlots) { _, anchor, continuation in
                        makeFused.make(.ifTrue, BrOffset(from: anchor, to: continuation))
                    }
                } else if accProducer != nil {
                    // The producer's accumulator form was emitted before the
                    // condition check and is *below* `conditionCheckPC`, so the
                    // rewind above left it in place; only the branch is
                    // re-emitted, with the polarity the collapse needs.
                    iseqBuilder.emitWithLabel(Instruction.brIfAcc, frame.continuation) { _, anchor, continuation in
                        Instruction.BrIfAccOperand(
                            offset: BrOffset(from: anchor, to: continuation))
                    }
                } else if let fusedCopy {
                    // The copy folded into the condition check is still owed;
                    // re-emit it as part of the replacement branch rather than
                    // losing it with the rewound `brIfNotCopy`.
                    emitBrIfCopy(fusedCopy, condition: condition, polarity: .ifTrue, to: frame.continuation)
                } else {
                    iseqBuilder.emitWithLabel(Instruction.brIf, frame.continuation) { _, anchor, continuation in
                        Instruction.BrIfOperand(
                            condition: LVReg(condition), offset: BrOffset(from: anchor, to: continuation)
                        )
                    }
                }
                self.updateInstructionMapping(from: conditionCheckPC)
            } else {
                if handlersToUnwind > 0 {
                    emit(.catchHandlersEnd(Instruction.CatchHandlersEndOperand(count: handlersToUnwind)))
                }
                // The pad's last copy folds into the `br` that ends it: the
                // branch is reached only by falling out of that copy.
                if let padCopy = takeCopyToFuseIntoBranch() {
                    let oldPC = iseqBuilder.insertingPC
                    emitBrCopy(padCopy, to: frame.continuation)
                    self.updateInstructionMapping(from: oldPC)
                } else {
                    try emitBranch(Instruction.br, relativeDepth: relativeDepth) { offset, copyCount, popCount in
                        return offset
                    }
                }
                try iseqBuilder.pinLabelHere(onBranchNotTaken)
            }
        }
        try popPushValues(frame.copyTypes)
    }

    mutating func visitBrTable(targets: WasmParser.BrTable) throws(WasmKitError) -> Output {
        guard let index = try popVRegOperand(.i32) else { return }

        let defaultFrame = try controlStack.branchTarget(relativeDepth: targets.defaultIndex)

        // If this instruction is unreachable, copyCount might be greater than the actual stack height
        try preserveOnStack(
            depth: min(
                defaultFrame.copyTypes.count,
                valueStack.valueHeight - controlStack.currentFrame().valueStackHeight
            )
        )
        let allLabelIndices = targets.labelIndices + [targets.defaultIndex]
        let tableBuffer = allocator.allocateBrTable(capacity: allLabelIndices.count)
        let operand = Instruction.BrTableOperand(
            baseAddress: tableBuffer.baseAddress!,
            count: UInt16(tableBuffer.count), index: index
        )
        let oldPC = iseqBuilder.insertingPC
        iseqBuilder.emit(.brTable(operand))
        self.updateInstructionMapping(from: oldPC)
        // Every table entry is a `BrOffset`, and a `BrOffset`'s anchor is the
        // branching instruction's *first immediate* slot -- one past the opcode
        // `oldPC` addresses -- not the slot after the instruction (issue 026).
        let brTableAt = oldPC.advanced(by: 1)

        //
        // (block $l1 (result i32)
        //   (i32.const 63)
        //   (block $l2 (result i32)
        //     (i32.const 42)
        //     (i32.const 24)
        //     (local.get 0)
        //     (br_table $l1 $l2) ---+
        //                           |
        //   )               <-------+
        //   (i32.const 36)          |
        // )              <----------+
        //
        //
        //           [0x00] (i32.const 63 reg:0)
        //           [0x01] (i32.const 42 reg:1)
        //           [0x02] (i32.const 24 reg:2)
        //           [0x03] (local.get 0 result=reg:3)
        //           [0x04] (br_table index=reg:3 offsets=[
        //                    +0x01       -----------------+
        //                    +0x03       -----------------|----+
        //                  ])                             |    |
        //           [0x05] (stack.copy reg:2 -> reg:0) <--+    |
        //  +------- [0x06] (br offset=+0x03)                   |
        //  |        [0x07] (stack.copy reg:2 -> reg:1)  <------+
        //  |  +---- [0x08] (br offset=+0x03)
        //  +--|---> [0x09] (i32.const 36 reg:2)
        //     |     [0x0a] (stack.copy reg:2 -> reg:0)
        //     +---> [0x0b] ...
        for (entryIndex, labelIndex) in allLabelIndices.enumerated() {
            let frame = try controlStack.branchTarget(relativeDepth: labelIndex)

            // Check copyTypes consistency
            guard frame.copyTypes.count == defaultFrame.copyTypes.count else {
                throw WasmKitError(
                    message:
                        .expectedSameCopyTypes(
                            frameCopyTypes: frame.copyTypes,
                            defaultFrameCopyTypes: defaultFrame.copyTypes
                        )
                )
            }
            try checkStackTop(frame.copyTypes)

            let handlersToUnwind = controlStack.catchHandlersToUnwind(relativeDepth: labelIndex)

            do {
                tableBuffer[entryIndex] = Instruction.BrTableOperand.Entry(
                    offset: BrOffset(from: brTableAt, to: iseqBuilder.insertingPC)
                )
            }
            // `brTable`'s handler contains a real call and therefore hands on
            // an indeterminate accumulator, so a `br_table` edge can never
            // deliver a loop-carried one: undo the fold in its target.
            revertAccParameter(relativeDepth: labelIndex)
            let emittedCopy = try copyOnBranch(targetFrame: frame)
            if emittedCopy || handlersToUnwind > 0 {
                if handlersToUnwind > 0 {
                    emit(.catchHandlersEnd(Instruction.CatchHandlersEndOperand(count: handlersToUnwind)))
                }
                // The entry's last copy folds into the `br` that ends its pad:
                // the branch is reached only by falling out of that copy. The
                // table entry recorded above points at the head of the pad,
                // which the fused instruction still starts at.
                let padCopy = handlersToUnwind == 0 ? takeCopyToFuseIntoBranch() : nil
                let oldPC = iseqBuilder.insertingPC
                if let padCopy {
                    emitBrCopy(padCopy, to: frame.continuation)
                } else {
                    iseqBuilder.emitWithLabel(Instruction.br, frame.continuation) { _, brAt, continuation in
                        BrOffset(from: brAt, to: continuation)
                    }
                }
                self.updateInstructionMapping(from: oldPC)
            } else {
                // Optimization: If no value is copied and no handlers to unwind,
                // we can directly jump to the target
                iseqBuilder.fillBrTableEntry(frame.continuation, table: tableBuffer, index: entryIndex) { _, continuation in
                    return Instruction.BrTableOperand.Entry(offset: BrOffset(from: brTableAt, to: continuation))
                }
            }
        }
        // Pop branch copy values for type checking
        for type in defaultFrame.copyTypes.reversed() {
            _ = try popOperand(type)
        }
        try markUnreachable()
    }

    mutating func visitReturn() throws(WasmKitError) -> Output {
        try translateReturn()
        try markUnreachable()
    }

    private mutating func visitCallLike(calleeType: FunctionType) throws(WasmKitError) -> VReg? {
        for parameter in calleeType.parameters.reversed() {
            guard (try popOnStackOperand(parameter)) != nil else { return nil }
        }

        let spAddendSlots =
            stackLayout.stackRegBaseSlotIndex + valueStack.slotHeight
            + FrameHeaderLayout.size(of: calleeType)
        self.maxFrameSlotIndex = max(self.maxFrameSlotIndex, spAddendSlots)

        for result in calleeType.results {
            _ = valueStack.push(result)
        }
        return VReg(slotIndex: spAddendSlots)
    }
    mutating func visitCall(functionIndex: UInt32) throws(WasmKitError) -> Output {
        let calleeType = try self.module.functionType(functionIndex, interner: funcTypeInterner)
        guard let spAddend = try visitCallLike(calleeType: calleeType) else { return }
        guard let callee = self.module.resolveCallee(functionIndex) else {
            // Skip actual code emission if validation-only mode
            return
        }
        if callee.isWasm {
            if module.isSameInstance(callee.wasm.instance) {
                emit(.compilingCall(Instruction.CallOperand(callee: callee, spAddend: spAddend)))
                return
            }
        }
        emit(.call(Instruction.CallOperand(callee: callee, spAddend: spAddend)))
    }

    mutating func visitCallIndirect(typeIndex: UInt32, tableIndex: UInt32) throws(WasmKitError) -> Output {
        let addressType = try module.addressType(tableIndex: tableIndex)
        let address = try popVRegOperand(addressType)  // function address
        let calleeType = try self.module.resolveType(typeIndex)
        guard let spAddend = try visitCallLike(calleeType: calleeType) else { return }
        guard let address = address else { return }
        let internType = funcTypeInterner.intern(calleeType)
        // The table handle and the caller's instance are fixed for the lifetime of
        // this function, so bake both into the immediate rather than chasing
        // `sp[-3] -> function entity -> instance -> tables[i]` on every call.
        let table = try module.tables[validating: Int(tableIndex)]
        let operand = Instruction.CallIndirectOperand(
            table: table,
            callerInstance: module,
            type: internType,
            index: address,
            spAddend: spAddend,
            slowHandler: callIndirectSlowHandler
        )
        emit(.callIndirect(operand))
    }

    /// Emit instructions to prepare the frame header for a return call to replace the
    /// current frame header with the callee's frame header layout.
    ///
    /// The frame header should have the callee's frame header layout and parameter
    /// slots are filled with arguments on the caller's stack.
    ///
    /// - Parameters:
    ///   - calleeType: The type of the callee function.
    ///   - stackTopHeightToCopy: The height of the stack top needed to be available at the
    ///     return-call-like instruction point.
    private mutating func prepareFrameHeaderForReturnCall(calleeType: FunctionType, stackTopHeightToCopy: Int) throws(WasmKitError) {
        let calleeFrameHeader = FrameHeaderLayout(type: calleeType)
        if calleeType == self.type {
            // Fast path: If the callee and the caller have the same signature, we can
            // skip reconstructing the frame header and we can just copy the parameters.
        } else {
            // Ensure all parameters are on stack to avoid conflicting with the next resize.
            preserveOnStack(depth: calleeType.parameters.count)
            // Resize the current frame header while moving stack slots after the header
            // to the resized positions
            let newHeaderSize = FrameHeaderLayout.size(of: calleeType)
            let delta = newHeaderSize - FrameHeaderLayout.size(of: type)
            let slotsToCopy =
                FrameHeaderLayout.numberOfSavingSlots + stackLayout.stackRegBaseSlotIndex + stackTopHeightToCopy
            self.maxFrameSlotIndex = max(self.maxFrameSlotIndex, slotsToCopy)
            guard VReg.canRepresent(slotIndex: delta), let sizeToCopy = UInt16(exactly: slotsToCopy) else {
                throw WasmKitError("The frame header of a return_call is too large to encode")
            }
            emit(.resizeFrameHeader(Instruction.ResizeFrameHeaderOperand(delta: VReg(slotIndex: delta), sizeToCopy: sizeToCopy)))
        }
        try copyValuesIntoParamSlots(calleeType.parameters, frameHeader: calleeFrameHeader)
    }

    mutating func visitReturnCall(functionIndex: UInt32) throws(WasmKitError) {
        let calleeType = try self.module.functionType(functionIndex, interner: funcTypeInterner)
        try validator.validateReturnCallLike(calleeType: calleeType, callerType: type)

        guard let callee = self.module.resolveCallee(functionIndex) else {
            // Skip actual code emission if validation-only mode
            return
        }
        // Clean up all exception handlers before the tail call
        let handlersToUnwind = controlStack.catchHandlersToUnwind(
            relativeDepth: UInt32(controlStack.numberOfFrames - 1)
        )
        if handlersToUnwind > 0 {
            emit(.catchHandlersEnd(Instruction.CatchHandlersEndOperand(count: handlersToUnwind)))
        }
        try prepareFrameHeaderForReturnCall(calleeType: calleeType, stackTopHeightToCopy: valueStack.slotHeight)
        emit(.returnCall(Instruction.ReturnCallOperand(callee: callee)))
        try markUnreachable()
    }

    mutating func visitReturnCallIndirect(typeIndex: UInt32, tableIndex: UInt32) throws(WasmKitError) {
        let stackTopHeightToCopy = valueStack.slotHeight
        let addressType = try module.addressType(tableIndex: tableIndex)
        // Preserve function index slot on stack
        let address = try popOnStackOperand(addressType)  // function address
        guard let address = address else { return }

        let calleeType = try self.module.resolveType(typeIndex)
        let internType = funcTypeInterner.intern(calleeType)

        // Clean up all exception handlers before the tail call
        let handlersToUnwind = controlStack.catchHandlersToUnwind(
            relativeDepth: UInt32(controlStack.numberOfFrames - 1)
        )
        if handlersToUnwind > 0 {
            emit(.catchHandlersEnd(Instruction.CatchHandlersEndOperand(count: handlersToUnwind)))
        }
        try prepareFrameHeaderForReturnCall(
            calleeType: calleeType,
            // Keep the stack space including the function index slot to be
            // accessible at the `return_call_indirect` instruction point.
            stackTopHeightToCopy: stackTopHeightToCopy
        )

        let table = try module.tables[validating: Int(tableIndex)]
        let operand = Instruction.ReturnCallIndirectOperand(
            table: table,
            callerInstance: module,
            type: internType,
            index: address
        )
        emit(.returnCallIndirect(operand))
        try markUnreachable()
    }

    // MARK: - Exception handling

    mutating func visitThrow(tagIndex: UInt32) throws(WasmKitError) -> Output {
        let tag = try module.tags[validating: Int(tagIndex)]
        let tagType = funcTypeInterner.resolve(tag.type)
        // Pop tag parameter values and ensure they're on the physical stack
        for param in tagType.parameters.reversed() {
            guard (try popOnStackOperand(param)) != nil else { return }
        }
        let payloadBase = valueStack.stackRegBase + VReg(slotIndex: valueStack.slotHeight)
        // Push the parameter values back (they've been popped for on-stack guarantee)
        for param in tagType.parameters {
            _ = valueStack.push(param)
        }
        emit(.throwTag(Instruction.ThrowTagOperand(tagIndex: tagIndex, payloadBase: payloadBase)))
        try markUnreachable()
    }

    mutating func visitThrowRef() throws(WasmKitError) -> Output {
        guard let exnRef = try popVRegOperand(.ref(.init(isNullable: true, heapType: .abstract(.exnRef)))) else { return }
        emit(.throwRef(Instruction.ThrowRefOperand(exnRef: exnRef)))
        try markUnreachable()
    }

    mutating func visitTryTable(blockType: WasmParser.BlockType, tryCatch: WasmParser.TryCatch) throws(WasmKitError) -> Output {
        let blockType = try module.resolveBlockType(blockType)
        let endLabel = iseqBuilder.allocLabel()

        self.preserveOnStack(depth: self.valueStack.valueHeight)
        let stackHeight = try popPushValues(blockType.parameters)

        let catchCount = UInt16(tryCatch.catches.count)

        // Allocate the catch table
        let catchTable = allocator.allocateCatchTable(capacity: tryCatch.catches.count)

        // Emit the catchHandlers instruction first so we know its PC position.
        let operand = Instruction.CatchHandlersOperand(
            baseAddress: UnsafePointer(catchTable.baseAddress!),
            count: catchCount
        )
        emit(.catchHandlers(operand))

        // After emission, insertingPC points past the catchHandlers instruction.
        // This is the reference point for pcOffset values.
        let catchHandlersEndPC = iseqBuilder.insertingPC

        // Process catch clauses BEFORE pushing the try_table frame, because
        // catch clause label depths are relative to the enclosing scope
        // (the try_table's own label is not in scope for catch clauses per spec).
        for (i, clause) in tryCatch.catches.enumerated() {
            let tagIndex: UInt32?
            let labelDepth: UInt32
            let isRef: Bool

            switch clause {
            case .catch(let tIdx, let lIdx):
                tagIndex = tIdx
                labelDepth = lIdx
                isRef = false
            case .catchRef(let tIdx, let lIdx):
                tagIndex = tIdx
                labelDepth = lIdx
                isRef = true
            case .catchAll(let lIdx):
                tagIndex = nil
                labelDepth = lIdx
                isRef = false
            case .catchAllRef(let lIdx):
                tagIndex = nil
                labelDepth = lIdx
                isRef = true
            }

            let targetFrame = try controlStack.branchTarget(relativeDepth: labelDepth)

            // Resolve the tag to get the InternalTag handle
            let tag: InternalTag?
            var catchTypes: [ValueType]
            if let tagIndex {
                tag = try module.tags[validating: Int(tagIndex)]
                let tagType = funcTypeInterner.resolve(tag!.type)
                catchTypes = tagType.parameters
            } else {
                tag = nil
                catchTypes = []
            }
            if isRef {
                catchTypes.append(.ref(.init(isNullable: true, heapType: .abstract(.exnRef))))
            }

            // Validate that the caught value types match the target label's copy types
            guard catchTypes == targetFrame.copyTypes else {
                throw WasmKitError(message: .catchTypeMismatch)
            }

            // The payload register base is where the handler will write values.
            // This is at the target frame's stack base.
            let payloadRegBase = valueStack.stackRegBase + VReg(slotIndex: targetFrame.slotStackHeight)

            // Initialize the entry with a placeholder pcOffset (will be resolved)
            catchTable[i] = CatchTableEntry(
                tag: tag,
                isRef: isRef,
                pcOffset: 0,  // placeholder
                payloadRegBase: payloadRegBase
            )

            // Schedule the pcOffset to be filled when the target label is resolved.
            // The offset is relative to catchHandlersEndPC.
            iseqBuilder.fillCatchTableEntry(
                targetFrame.continuation, table: catchTable, index: i,
                catchHandlersPC: catchHandlersEndPC
            )
        }

        // Push the try_table frame AFTER processing catch clauses.
        // The try_table's own label is only in scope for the body instructions.
        controlStack.pushFrame(
            ControlStack.ControlFrame(
                blockType: blockType,
                valueStackHeight: stackHeight.valueHeight,
                slotStackHeight: stackHeight.slotHeight,
                continuation: endLabel,
                kind: .tryTable(catchCount: catchCount)
            )
        )
    }

    mutating func visitDrop() throws(WasmKitError) -> Output {
        // Audit (issue 008): the explicit reset that used to be here duplicated
        // `popAnyOperand`'s, which already closes the window when the dropped
        // value is the last emission's result.
        _ = try popAnyOperand()
    }
    mutating func visitSelect() throws(WasmKitError) -> Output {
        // Captured before `popVRegOperand`, which resets the last emission.
        let fusable = iseqBuilder.fusableEmission
        let accCandidate = iseqBuilder.accProducer
        let condition = try popVRegOperand(.i32)
        let (value1Type, value1) = try popAnyOperand()
        let (value2Type, value2) = try popAnyOperand()
        switch (value1Type, value2Type) {
        case (.some(.ref(_)), _), (_, .some(.ref(_))):
            throw WasmKitError(message: .cannotSelectOnReferenceTypes)
        case (.some(let type1), .some(let type2)):
            guard type1 == type2 else {
                throw WasmKitError(message: .typeMismatchOnSelect(expected: type1, actual: type2))
            }
        case (.unknown, _), (_, .unknown):
            break
        }
        let result = valueStack.push(value1Type)
        if let condition = condition, let value1 = value1, let value2 = value2 {
            let onTrue = ensureOnVReg(value2)
            let onFalse = ensureOnVReg(value1)
            emitSelect(
                result: result, condition: condition, onTrue: onTrue, onFalse: onFalse,
                isV128: value1Type.concreteType == .v128, fusable: fusable,
                accCandidate: accCandidate)
        }
    }
    mutating func visitTypedSelect(type: WasmTypes.ValueType) throws(WasmKitError) -> Output {
        // Captured before `popVRegOperand`, which resets the last emission.
        let fusable = iseqBuilder.fusableEmission
        let accCandidate = iseqBuilder.accProducer
        let condition = try popVRegOperand(.i32)
        let (value1Type, value1) = try popAnyOperand()
        let (_, value2) = try popAnyOperand()
        // TODO: Perform actual validation
        // guard value1 == ValueType(type) else {
        //     throw WasmKitError("Type mismatch on `select`. Expected \(value1) and \(type) to be same")
        // }
        // guard value2 == ValueType(type) else {
        //     throw WasmKitError("Type mismatch on `select`. Expected \(value2) and \(type) to be same")
        // }
        let result = valueStack.push(value1Type)
        if let condition = condition, let value1 = value1, let value2 = value2 {
            let onTrue = ensureOnVReg(value2)
            let onFalse = ensureOnVReg(value1)
            emitSelect(
                result: result, condition: condition, onTrue: onTrue, onFalse: onFalse,
                isV128: type == .v128, fusable: fusable, accCandidate: accCandidate)
        }
    }

    /// Emits `select`, giving it a `resultRelink` and folding its condition into
    /// the accumulator when the instruction that produced it can write `ireg`
    /// (issue 029).
    ///
    /// The `resultRelink` is what stops a `local.set` after a `select` from
    /// copying the result away: `select` was the one producer in the translator
    /// that did not pass one, which cost CoreMark 73.4 M `copyStack` dispatches
    /// (81% of all its `select`s were immediately followed by a copy of their
    /// own result). It is withheld from the `v128` case, which is *two*
    /// instructions writing two slots and so has no single relinkable result.
    ///
    /// The accumulator fold is the same rewind `br_if` uses: if the condition is
    /// exactly the value the immediately preceding instruction produced, and
    /// that instruction has an accumulator-producing form, rewind it into that
    /// form and read the condition out of `ireg`. `canRewind` refuses when
    /// anything (a `preserveOnStack` copy, a constant materialization from
    /// `ensureOnVReg`) has been emitted since, so no dataflow analysis is
    /// needed.
    private mutating func emitSelect(
        result: VReg, condition: VReg, onTrue: VReg, onFalse: VReg,
        isV128: Bool, fusable: FusableEmission?, accCandidate: ISeqBuilder.AccProducer?
    ) {
        if isV128 {
            emit(.select(.init(result: result, condition: condition, onTrue: onTrue, onFalse: onFalse)))
            emit(.select(.init(result: result.nextSlot, condition: condition, onTrue: onTrue.nextSlot, onFalse: onFalse.nextSlot)))
            return
        }
        // Issue 049: the condition is a comparison, which has no
        // accumulator-producing form and would otherwise pay for a frame slot.
        // Tried first, per issue 022's priority order (superinstruction >
        // accumulator): a comparison never offers an `accProducer`, so the two
        // routes never compete for the same emission.
        if let makeFused = fuseCompareIntoSelect(
            fusable, condition: condition, onTrue: onTrue, onFalse: onFalse)
        {
            emit(
                makeFused(result),
                resultRelink: { newResult in makeFused(newResult) },
                result: result)
            return
        }
        if let acc = accConditionProducer(accCandidate, condition: condition) {
            rewindProducerIntoAccumulator(acc.producer, acc.reemit)
            emit(
                .selectAcc(.init(result: result, onTrue: onTrue, onFalse: onFalse)),
                resultRelink: { newResult in
                    .selectAcc(.init(result: newResult, onTrue: onTrue, onFalse: onFalse))
                },
                result: result)
            return
        }
        emit(
            .select(.init(result: result, condition: condition, onTrue: onTrue, onFalse: onFalse)),
            resultRelink: { newResult in
                .select(.init(result: newResult, condition: condition, onTrue: onTrue, onFalse: onFalse))
            },
            result: result)
    }
    mutating func visitLocalGet(localIndex: UInt32) throws(WasmKitError) -> Output {
        // Audit (issue 008): the reset that used to be here guarded against a
        // following `local.set`/`br_if` mistaking the pushed local for the last
        // emission's result. `relinkLastInstructionResult(from:to:)` and
        // `fuseCompareIntoBranch` now compare the register explicitly, and a
        // local's slot is never a stack temporary (locals sit below
        // `stackRegBase`), so the check can never match.
        try valueStack.pushLocal(localIndex, locals: &locals)
    }
    /// Shared lowering of `local.set` and `local.tee`. `local.tee` differs
    /// only in that its caller re-pushes the local afterwards.
    mutating func visitLocalSetOrTee(localIndex: UInt32) throws(WasmKitError) {
        preserveLocalsOnStack(localIndex)
        let type = try locals.type(of: localIndex)
        let result = localReg(localIndex)

        guard try checkBeforePop(typeHint: type) else { return }
        let op = try valueStack.pop(type)

        if case .const(let value, _) = op {
            // Optimize (local.set $x (i32.const $c)) to reg:$x = 42 rather than through const slot
            emitConstant(value, type: type, to: result)
            return
        }

        let value = ensureOnVReg(op)
        guard try controlStack.currentFrame().reachable else { return }
        // Relink the producing instruction to write the local's slot directly,
        // dropping the copy that would otherwise move the value there.
        //
        // `local.tee` is included: the value it leaves on the stack is pushed
        // back as `.local(localIndex)` by `visitLocalTee`, i.e. it *already*
        // aliases the local's slot whether the value got there by a copy or by
        // the producer writing it. A later write to the same local before the
        // tee'd value is consumed is handled by the existing
        // `preserveLocalsOnStack` mechanism, exactly as it is for `local.get`.
        //
        // `v128` is included as well: a v128 producer writes both slots of its
        // result from one base register (`sp.storeV128(_:at:)`), and a v128
        // local owns two consecutive slots, so redirecting the base register is
        // all that is needed -- there is nothing per-slot to relink.
        //
        // Note that when `preserveLocalsOnStack(localIndex)` above emitted
        // copies, the relink is refused (those copies are the last emission,
        // and they carry no `resultRelink`). That is load-bearing rather than
        // accidental: those copies read the local's *old* value, and relinking
        // would move the write of its new value before them.
        let relinkedPosition = iseqBuilder.lastEmissionPosition
        if iseqBuilder.relinkLastInstructionResult(from: value, to: result) {
            // The loop-header instruction's revert has to name the slot the
            // instruction now writes (issue 012 stage 1b).
            if let relinkedPosition {
                controlStack.updateAccHeaderResult(at: relinkedPosition, to: result)
            }
            // Good news, copyStack is optimized out :)
            return
        }
        emitCopyValueSlots(type, from: value, to: result)
    }
    mutating func visitLocalSet(localIndex: UInt32) throws(WasmKitError) -> Output {
        try visitLocalSetOrTee(localIndex: localIndex)
    }
    mutating func visitLocalTee(localIndex: UInt32) throws(WasmKitError) -> Output {
        try visitLocalSetOrTee(localIndex: localIndex)
        _ = try valueStack.pushLocal(localIndex, locals: &locals)
    }
    mutating func visitGlobalGet(globalIndex: UInt32) throws(WasmKitError) -> Output {
        let type = try module.globalType(globalIndex)
        if try reuseValueStoredByPrecedingGlobalSet(globalIndex: globalIndex, type: type) {
            return
        }
        let result = valueStack.push(type)
        guard let global = module.resolveGlobal(globalIndex) else {
            // Skip actual code emission if validation-only mode
            return
        }
        let operand = Instruction.GlobalAndVRegOperand(reg: LLVReg(result), global: global)
        // The shape of a global never changes, so pick the handler here instead
        // of testing the value's tag on every access.
        if type == .v128 {
            emit(.globalGetV128(operand))
            return
        }
        emit(
            .globalGet(operand),
            result: result,
            // A scalar `global.get` whose value the next instruction pops can
            // load straight into the accumulator, skipping the frame slot
            // entirely -- `counter-global`'s loop is exactly that shape. Only
            // integers: `freg` is stage 2, and a float would need its own form.
            accProducer: usesAccumulator && (type == .i32 || type == .i64)
                ? (
                    type, { .globalGetToAcc(Instruction.GlobalOperand(global: global)) }, nil,
                    { .globalGet(operand) }
                )
                : nil
        )
    }

    /// Issue 024: elide a `global.get g` that reloads exactly what the
    /// immediately preceding `global.set g` stored.
    ///
    /// The load is redundant by construction of the store that just ran, so
    /// instead of emitting a `globalGet` the value the `global.set` consumed is
    /// pushed back onto the value stack, as the very same kind of entry:
    ///
    /// - a **local** is re-pushed with ``ValueStack/pushLocal(_:locals:)``, i.e.
    ///   exactly what `local.get` produces. A later write to that local before
    ///   the value is consumed is materialized by `preserveLocalsOnStack`,
    ///   unchanged;
    /// - a **constant** is re-pushed as a constant-slot reference, as
    ///   `visitConst` would;
    /// - a **temporary** was popped by the `global.set`, which lowered the
    ///   stack's slot height back to that temporary's own slot. Requiring the
    ///   value stack to still be at exactly that height means the push below
    ///   allocates the identical slot, so the value is already there and
    ///   nothing has to be re-materialized. The same requirement rules out any
    ///   instruction in between having pushed (and so overwritten) that slot.
    ///
    /// ``ISeqBuilder/lastGlobalSet`` supplies the rest of the preconditions:
    /// the `global.set` must still be the last thing in the instruction buffer
    /// (nothing emitted since -- no other `global.set`, no call whose imported
    /// callee could write the global, no branch), and no label may be pinned at
    /// the insertion point (control must be unable to reach the `global.get`
    /// without having executed the store).
    ///
    /// The store itself is kept, so a later trap and any host observation of
    /// the global still see the written value.
    ///
    /// - Returns: whether the `global.get` was elided.
    private mutating func reuseValueStoredByPrecedingGlobalSet(
        globalIndex: UInt32, type: ValueType
    ) throws(WasmKitError) -> Bool {
        guard let pending = iseqBuilder.lastGlobalSet, pending.globalIndex == globalIndex else {
            return false
        }
        guard pending.valueHeight == valueStack.valueHeight,
            pending.slotHeight == valueStack.slotHeight
        else { return false }

        switch pending.source {
        case .local(let localIndex):
            try valueStack.pushLocal(localIndex, locals: &locals)
        case .const(let index, let constType):
            valueStack.pushConst(index, type: constType)
        case .vreg(let register):
            let result = valueStack.push(type)
            // The stack was popped back to this temporary's own slot by the
            // `global.set` and has not moved since, so the push must hand back
            // the very same slot -- including for `v128`, whose two slots are
            // allocated from the same base.
            assert(result == register, "global.get reuse landed on \(result) instead of \(register)")
        }
        // The `global.set` is no longer the last emission for peephole
        // purposes: the value it stored now lives on the value stack, and a
        // second `global.get` of the same global would have to alias the same
        // slot, which the value stack cannot express.
        iseqBuilder.resetLastEmission()
        return true
    }

    mutating func visitGlobalSet(globalIndex: UInt32) throws(WasmKitError) -> Output {
        let type = try module.globalType(globalIndex)
        guard let source = try popOperand(type) else { return }
        // Heights *after* the pop: see `LastEmission.globalSet`.
        let valueHeight = valueStack.valueHeight
        let slotHeight = valueStack.slotHeight
        let value = ensureOnVReg(source)
        guard let global = module.resolveGlobal(globalIndex) else {
            // Skip actual code emission if validation-only mode
            return
        }
        try validator.validateGlobalSet(global.globalType)
        let operand = Instruction.GlobalAndVRegOperand(reg: LLVReg(value), global: global)
        emit(
            type == .v128 ? .globalSetV128(operand) : .globalSet(operand),
            globalSet: (
                globalIndex: globalIndex, source: source,
                valueHeight: valueHeight, slotHeight: slotHeight
            )
        )
    }

    private mutating func pushEmit(
        _ type: ValueType,
        _ instruction: @escaping (VReg) -> Instruction
    ) {
        let register = valueStack.push(type)
        emit(
            instruction(register),
            resultRelink: { newResult in
                instruction(newResult)
            }, result: register)
    }
    private mutating func popPushEmit(
        _ pop: ValueType,
        _ push: ValueType,
        _ instruction: @escaping (_ popped: VReg, _ result: VReg) -> Instruction
    ) throws(WasmKitError) {
        let value = try popVRegOperand(pop)
        let result = valueStack.push(push)
        if let value = value {
            emit(
                instruction(value, result),
                resultRelink: { newResult in
                    instruction(value, newResult)
                }, result: result)
        }
    }

    private mutating func pop3Emit(
        _ pops: (ValueType, ValueType, ValueType),
        _ instruction: (
            _ popped: (VReg, VReg, VReg),
            inout ValueStack
        ) -> Instruction
    ) throws(WasmKitError) {
        guard let pop1 = try popVRegOperand(pops.0),
            let pop2 = try popVRegOperand(pops.1),
            let pop3 = try popVRegOperand(pops.2)
        else { return }
        emit(instruction((pop1, pop2, pop3), &valueStack))
    }

    private mutating func pop2Emit(
        _ pops: (ValueType, ValueType),
        _ instruction: (
            _ popped: (VReg, VReg),
            inout ValueStack
        ) -> Instruction
    ) throws(WasmKitError) {
        guard let pop1 = try popVRegOperand(pops.0),
            let pop2 = try popVRegOperand(pops.1)
        else { return }
        emit(instruction((pop1, pop2), &valueStack))
    }

    private mutating func pop2PushEmit(
        _ pops: (ValueType, ValueType),
        _ push: ValueType,
        _ instruction:
            @escaping (
                _ popped: (VReg, VReg),
                _ result: VReg
            ) -> Instruction
    ) throws(WasmKitError) {
        guard let pop1 = try popVRegOperand(pops.0),
            let pop2 = try popVRegOperand(pops.1)
        else { return }
        let result = valueStack.push(push)
        emit(
            instruction((pop1, pop2), result),
            resultRelink: { newResult in
                instruction((pop1, pop2), newResult)
            }, result: result)
    }

    private mutating func pop3PushEmit(
        _ pops: (ValueType, ValueType, ValueType),
        _ push: ValueType,
        _ instruction: @escaping (_ popped: (VReg, VReg, VReg), _ result: VReg) -> Instruction
    ) throws(WasmKitError) {
        guard let pop1 = try popVRegOperand(pops.0),
            let pop2 = try popVRegOperand(pops.1),
            let pop3 = try popVRegOperand(pops.2)
        else { return }
        let result = valueStack.push(push)
        emit(
            instruction((pop1, pop2, pop3), result),
            resultRelink: { newResult in
                instruction((pop1, pop2, pop3), newResult)
            }, result: result)
    }

    /// Whether to emit the two-code-slot form of a load/store.
    ///
    /// Direct threading only. Under token threading every opcode is a case of one large
    /// `switch`, which the compiler lowers to a tree of range checks over jump tables, so
    /// adding hot opcodes there costs more mispredicted dispatch branches than the smaller
    /// encoding saves: measured on the wasmi-benchmarks suite, emitting the narrow forms
    /// under token threading cost ~7% on the execute geomean and ~10% on CoreMark, while
    /// under direct threading (which has no such switch) it gains ~4% and ~1%.
    private var emitsNarrowMemoryAccess: Bool {
        engineConfiguration.emitsNarrowMemoryAccess
            ?? (engineConfiguration.threadingModel == .direct)
    }

    /// The three accumulator forms of a narrow load (issue 012 stage 3).
    ///
    /// | form | meaning |
    /// |---|---|
    /// | `toAcc` | `ireg = load(sp[pointer] + offset)` -- the head of a chain |
    /// | `fromAcc` | `sp[result] = load(ireg + offset)` -- the address arrives in `ireg` |
    /// | `inAcc` | `ireg = load(ireg + offset)` -- a pointer-chase link |
    fileprivate struct AccLoadForms {
        let toAcc: (Instruction.AccMemoryPointerOperand) -> Instruction
        let fromAcc: (Instruction.AccMemoryResultOperand) -> Instruction
        let inAcc: (Instruction.AccMemoryOffsetOperand) -> Instruction
        /// `freg = load(sp[pointer] + offset)`, and `freg = load(ireg + offset)`
        /// -- the same two heads with the value handed to float arithmetic
        /// instead of to `ireg` (issue 012 stage 2). `f64.load` only.
        var toFAcc: ((Instruction.AccMemoryPointerOperand) -> Instruction)? = nil
        var fromAccToFAcc: ((Instruction.AccMemoryOffsetOperand) -> Instruction)? = nil
        /// `sp[result] = ireg = load(sp[pointer] + offset)` (issue 031): the
        /// loaded value reaches its slot for a later reader *and* the next
        /// handler in `ireg`. `i32.load` is the largest producer population in
        /// the corpus census, and most of its results are not single-use.
        var toAccAndSlot: ((Instruction.LoadOperandNarrow) -> Instruction)? = nil
    }

    /// The two accumulator forms of a narrow store (issue 012 stage 3):
    /// `store(sp[pointer] + offset) = ireg` and `store(ireg + offset) = sp[value]`.
    fileprivate struct AccStoreForms {
        let fromAcc: (Instruction.AccMemoryPointerOperand) -> Instruction
        let addrFromAcc: (Instruction.AccMemoryValueOperand) -> Instruction
        /// `store(sp[pointer] + offset) = freg` (issue 012 stage 2).
        /// `f64.store` only, and used only when the value's producer cannot
        /// reach `ireg` -- i.e. when it is float arithmetic.
        var fromFAcc: ((Instruction.AccMemoryPointerOperand) -> Instruction)? = nil
    }

    /// The form of `load` that also performs the `copyStack` that fed it
    /// (issue 049), or `nil` for the SIMD and atomic loads, which have none.
    fileprivate static func withCopyLoadForm(
        _ load: WasmParser.Instruction.Load
    ) -> ((Instruction.LoadOperandNarrowWithCopy) -> Instruction)? {
        switch load {
        case .i32Load: return Instruction.i32LoadNarrowWithCopy
        case .i64Load: return Instruction.i64LoadNarrowWithCopy
        case .f32Load: return Instruction.f32LoadNarrowWithCopy
        case .f64Load: return Instruction.f64LoadNarrowWithCopy
        case .i32Load8S: return Instruction.i32Load8SNarrowWithCopy
        case .i32Load8U: return Instruction.i32Load8UNarrowWithCopy
        case .i32Load16S: return Instruction.i32Load16SNarrowWithCopy
        case .i32Load16U: return Instruction.i32Load16UNarrowWithCopy
        case .i64Load8S: return Instruction.i64Load8SNarrowWithCopy
        case .i64Load8U: return Instruction.i64Load8UNarrowWithCopy
        case .i64Load16S: return Instruction.i64Load16SNarrowWithCopy
        case .i64Load16U: return Instruction.i64Load16UNarrowWithCopy
        case .i64Load32S: return Instruction.i64Load32SNarrowWithCopy
        case .i64Load32U: return Instruction.i64Load32UNarrowWithCopy
        default: return nil
        }
    }

    /// The accumulator forms of `load`, or `nil` for the SIMD and atomic loads,
    /// which have none.
    fileprivate static func accLoadForms(_ load: WasmParser.Instruction.Load) -> AccLoadForms? {
        switch load {
        case .i32Load:
            return AccLoadForms(toAcc: Instruction.i32LoadToAcc, fromAcc: Instruction.i32LoadFromAcc, inAcc: Instruction.i32LoadInAcc,
                toAccAndSlot: Instruction.i32LoadToAccAndSlot)
        case .i64Load:
            return AccLoadForms(toAcc: Instruction.i64LoadToAcc, fromAcc: Instruction.i64LoadFromAcc, inAcc: Instruction.i64LoadInAcc,
                toAccAndSlot: Instruction.i64LoadToAccAndSlot)
        case .f32Load:
            return AccLoadForms(toAcc: Instruction.f32LoadToAcc, fromAcc: Instruction.f32LoadFromAcc, inAcc: Instruction.f32LoadInAcc,
                toAccAndSlot: Instruction.f32LoadToAccAndSlot)
        case .f64Load:
            return AccLoadForms(
                toAcc: Instruction.f64LoadToAcc, fromAcc: Instruction.f64LoadFromAcc,
                inAcc: Instruction.f64LoadInAcc,
                toFAcc: Instruction.f64LoadToFAcc,
                fromAccToFAcc: Instruction.f64LoadFromAccToFAcc,
                toAccAndSlot: Instruction.f64LoadToAccAndSlot)
        case .i32Load8S:
            return AccLoadForms(toAcc: Instruction.i32Load8SToAcc, fromAcc: Instruction.i32Load8SFromAcc, inAcc: Instruction.i32Load8SInAcc,
                toAccAndSlot: Instruction.i32Load8SToAccAndSlot)
        case .i32Load8U:
            return AccLoadForms(toAcc: Instruction.i32Load8UToAcc, fromAcc: Instruction.i32Load8UFromAcc, inAcc: Instruction.i32Load8UInAcc,
                toAccAndSlot: Instruction.i32Load8UToAccAndSlot)
        case .i32Load16S:
            return AccLoadForms(toAcc: Instruction.i32Load16SToAcc, fromAcc: Instruction.i32Load16SFromAcc, inAcc: Instruction.i32Load16SInAcc,
                toAccAndSlot: Instruction.i32Load16SToAccAndSlot)
        case .i32Load16U:
            return AccLoadForms(toAcc: Instruction.i32Load16UToAcc, fromAcc: Instruction.i32Load16UFromAcc, inAcc: Instruction.i32Load16UInAcc,
                toAccAndSlot: Instruction.i32Load16UToAccAndSlot)
        case .i64Load8S:
            return AccLoadForms(toAcc: Instruction.i64Load8SToAcc, fromAcc: Instruction.i64Load8SFromAcc, inAcc: Instruction.i64Load8SInAcc,
                toAccAndSlot: Instruction.i64Load8SToAccAndSlot)
        case .i64Load8U:
            return AccLoadForms(toAcc: Instruction.i64Load8UToAcc, fromAcc: Instruction.i64Load8UFromAcc, inAcc: Instruction.i64Load8UInAcc,
                toAccAndSlot: Instruction.i64Load8UToAccAndSlot)
        case .i64Load16S:
            return AccLoadForms(toAcc: Instruction.i64Load16SToAcc, fromAcc: Instruction.i64Load16SFromAcc, inAcc: Instruction.i64Load16SInAcc,
                toAccAndSlot: Instruction.i64Load16SToAccAndSlot)
        case .i64Load16U:
            return AccLoadForms(toAcc: Instruction.i64Load16UToAcc, fromAcc: Instruction.i64Load16UFromAcc, inAcc: Instruction.i64Load16UInAcc,
                toAccAndSlot: Instruction.i64Load16UToAccAndSlot)
        case .i64Load32S:
            return AccLoadForms(toAcc: Instruction.i64Load32SToAcc, fromAcc: Instruction.i64Load32SFromAcc, inAcc: Instruction.i64Load32SInAcc,
                toAccAndSlot: Instruction.i64Load32SToAccAndSlot)
        case .i64Load32U:
            return AccLoadForms(toAcc: Instruction.i64Load32UToAcc, fromAcc: Instruction.i64Load32UFromAcc, inAcc: Instruction.i64Load32UInAcc,
                toAccAndSlot: Instruction.i64Load32UToAccAndSlot)
        default:
            return nil
        }
    }

    /// The accumulator forms of `store`, or `nil` for the SIMD and atomic
    /// stores, which have none.
    fileprivate static func accStoreForms(_ store: WasmParser.Instruction.Store) -> AccStoreForms? {
        switch store {
        case .i32Store:
            return AccStoreForms(fromAcc: Instruction.i32StoreFromAcc, addrFromAcc: Instruction.i32StoreAddrFromAcc)
        case .i64Store:
            return AccStoreForms(fromAcc: Instruction.i64StoreFromAcc, addrFromAcc: Instruction.i64StoreAddrFromAcc)
        case .f32Store:
            return AccStoreForms(fromAcc: Instruction.f32StoreFromAcc, addrFromAcc: Instruction.f32StoreAddrFromAcc)
        case .f64Store:
            return AccStoreForms(
                fromAcc: Instruction.f64StoreFromAcc, addrFromAcc: Instruction.f64StoreAddrFromAcc,
                fromFAcc: Instruction.f64StoreFromFAcc)
        case .i32Store8:
            return AccStoreForms(fromAcc: Instruction.i32Store8FromAcc, addrFromAcc: Instruction.i32Store8AddrFromAcc)
        case .i32Store16:
            return AccStoreForms(fromAcc: Instruction.i32Store16FromAcc, addrFromAcc: Instruction.i32Store16AddrFromAcc)
        case .i64Store8:
            return AccStoreForms(fromAcc: Instruction.i64Store8FromAcc, addrFromAcc: Instruction.i64Store8AddrFromAcc)
        case .i64Store16:
            return AccStoreForms(fromAcc: Instruction.i64Store16FromAcc, addrFromAcc: Instruction.i64Store16AddrFromAcc)
        case .i64Store32:
            return AccStoreForms(fromAcc: Instruction.i64Store32FromAcc, addrFromAcc: Instruction.i64Store32AddrFromAcc)
        default:
            return nil
        }
    }

    private mutating func visitLoad(
        _ memarg: MemArg,
        _ type: ValueType,
        _ naturalAlignment: Int,
        _ instruction: @escaping (Instruction.LoadOperand) -> Instruction,
        narrow narrowInstruction: ((Instruction.LoadOperandNarrow) -> Instruction)? = nil,
        withCopy withCopyInstruction: ((Instruction.LoadOperandNarrowWithCopy) -> Instruction)? = nil,
        acc accForms: AccLoadForms? = nil
    ) throws(WasmKitError) {
        let isMemory64 = try module.isMemory64(memoryIndex: 0)
        try validator.validateMemArg(memarg, naturalAlignment: naturalAlignment)
        // Two code slots instead of three whenever the offset fits beside the registers,
        // which is every load a 32-bit-memory guest emits. See `emitsNarrowMemoryAccess`.
        if emitsNarrowMemoryAccess, !isMemory64, let narrowInstruction, let offset = UInt32(exactly: memarg.offset) {
            let acc = usesAccumulator ? accForms : nil
            // Captured before `popVRegOperand`, which resets the last emission.
            let accCandidate = acc != nil ? iseqBuilder.accProducer : nil
            let pointer = try popVRegOperand(.address(isMemory64: false))
            let result = valueStack.push(type)
            guard let pointer else { return }
            // The guest index was computed by the instruction immediately before
            // this one: take it out of `ireg` instead of its frame slot. The
            // address then needs no load at all and stays a plain two-register
            // `add` available in the handler's first cycle (`AGENTS.md`,
            // issues 015/020).
            if let acc, let accCandidate, accCandidate.type == .i32,
                let accToIreg = accCandidate.toIreg,
                accCandidate.result == pointer, iseqBuilder.canRewind(to: accCandidate)
            {
                rewindProducerIntoAccumulator(accCandidate, accToIreg)
                let accForm = acc.fromAcc(
                    Instruction.AccMemoryResultOperand(result: result, offset: offset))
                emit(
                    accForm,
                    resultRelink: { newResult in
                        acc.fromAcc(Instruction.AccMemoryResultOperand(result: newResult, offset: offset))
                    },
                    result: result,
                    // A load whose address came from `ireg` and whose result is
                    // popped by the very next instruction becomes the chaining
                    // form, which touches no frame slot at all -- into `ireg`
                    // for a pointer chase, into `freg` when a float operation
                    // pops it.
                    accProducer: (
                        type,
                        { acc.inAcc(Instruction.AccMemoryOffsetOperand(offset: offset)) },
                        usesFloatAccumulator
                            ? acc.fromAccToFAcc.map { make in
                                { make(Instruction.AccMemoryOffsetOperand(offset: offset)) }
                            } : nil,
                        { accForm }
                    )
                )
                return
            }
            // Issue 049: the guest address came out of a `copyStack` that is
            // still the last instruction in the buffer, so the load can read the
            // copy's *source* -- the same value -- and perform the copy itself.
            // `copy dest <- src ; result = load(dest + off)` is 74.1 M dispatches
            // in CoreMark, 98% of the whole copy-into-consumer census: it is
            // `core_list_reverse`'s loop, which goes from four dispatches per
            // list node to three.
            //
            // Tried after the accumulator address fold above and before the
            // plain form, per issue 022's priority order. The two cannot
            // compete: a `copyStack` records no `accProducer`, so `accCandidate`
            // is `nil` whenever this fires.
            if let withCopyInstruction, let copy = iseqBuilder.lastCopy, copy.dest == pointer,
                let taken = iseqBuilder.takeFusableCopy()
            {
                let makeFused = { (r: VReg) in
                    withCopyInstruction(
                        Instruction.LoadOperandNarrowWithCopy(
                            pointer: taken.source, result: r, offset: offset,
                            copyDest: taken.dest))
                }
                // No `accHolds`: a load is not the leaf a `copyStack` is, and the
                // plain narrow load below does not claim to carry the
                // accumulator either.
                iseqBuilder.emit(
                    makeFused(result),
                    resultRelink: { newResult in makeFused(newResult) },
                    result: result
                )
                // The debug mapping is deliberately not rewound, for the reason
                // `takeCopyToFuseIntoBranch` records: the replacement starts at
                // the same slot and begins with the same copy.
                self.updateInstructionMapping(from: taken.position)
                return
            }
            let plainForm = narrowInstruction(
                Instruction.LoadOperandNarrow(pointer: pointer, result: result, offset: offset))
            emit(
                plainForm,
                resultRelink: { newResult in
                    narrowInstruction(
                        Instruction.LoadOperandNarrow(pointer: pointer, result: newResult, offset: offset))
                },
                result: result,
                accProducer: acc.map { acc in
                    (
                        type,
                        { acc.toAcc(Instruction.AccMemoryPointerOperand(pointer: pointer, offset: offset)) },
                        usesFloatAccumulator
                            ? acc.toFAcc.map { make in
                                { make(Instruction.AccMemoryPointerOperand(pointer: pointer, offset: offset)) }
                            } : nil,
                        { plainForm }
                    )
                },
                // Issue 031: the loaded value goes into a local, or has a second
                // reader, so it cannot take `toAcc` (which writes no slot) --
                // but it can still be handed to the next handler in `ireg`.
                accAndSlot: (usesSlotAndAccumulator ? acc?.toAccAndSlot : nil).map { make in
                    (
                        type: type,
                        make: { (r: VReg) in
                            make(
                                Instruction.LoadOperandNarrow(
                                    pointer: pointer, result: r, offset: offset))
                        },
                        reemitPlain: { (r: VReg) in
                            narrowInstruction(
                                Instruction.LoadOperandNarrow(
                                    pointer: pointer, result: r, offset: offset))
                        }
                    )
                }
            )
            return
        }
        try popPushEmit(.address(isMemory64: isMemory64), type) { value, result in
            let loadOperand = Instruction.LoadOperand(
                offset: memarg.offset,
                pointer: value,
                result: result
            )
            return instruction(loadOperand)
        }
    }
    private mutating func visitStore(
        _ memarg: MemArg,
        _ type: ValueType,
        _ naturalAlignment: Int,
        _ instruction: (Instruction.StoreOperand) -> Instruction,
        narrow narrowInstruction: ((Instruction.StoreOperandNarrow) -> Instruction)? = nil,
        acc accForms: AccStoreForms? = nil
    ) throws(WasmKitError) {
        let isMemory64 = try module.isMemory64(memoryIndex: 0)
        try validator.validateMemArg(memarg, naturalAlignment: naturalAlignment)
        // See `visitLoad`: the narrow encoding, and with it the accumulator
        // forms, applies to a 32-bit memory whose static offset fits in `UInt32`.
        let narrowOffset: UInt32? =
            emitsNarrowMemoryAccess && !isMemory64 && narrowInstruction != nil
            ? UInt32(exactly: memarg.offset) : nil
        let acc = (usesAccumulator && narrowOffset != nil) ? accForms : nil
        // Captured before `popVRegOperand`, which resets the last emission.
        let accCandidate = acc != nil ? iseqBuilder.accProducer : nil
        let value = try popVRegOperand(type)
        let pointer = try popVRegOperand(.address(isMemory64: isMemory64))
        if let value = value, let pointer = pointer {
            if let narrowInstruction, let offset = narrowOffset {
                if let acc, let accCandidate, iseqBuilder.canRewind(to: accCandidate) {
                    // The stored value was produced by the instruction right
                    // before this one -- the commonest shape in the corpus,
                    // since a store's value is pushed last.
                    if accCandidate.result == value, value != pointer, accCandidate.type == type {
                        // `ireg` first: it is a raw 64-bit copy, so it serves
                        // every producer that can reach it, including an
                        // `f64.load` (issue 012 stage 3). `freg` is for the
                        // producers that cannot -- float arithmetic -- where a
                        // general-purpose accumulator would need an `fmov`.
                        if let accToIreg = accCandidate.toIreg {
                            rewindProducerIntoAccumulator(accCandidate, accToIreg)
                            emit(
                                acc.fromAcc(
                                    Instruction.AccMemoryPointerOperand(pointer: pointer, offset: offset)))
                            return
                        }
                        if usesFloatAccumulator, let accToFreg = accCandidate.toFreg,
                            let fromFAcc = acc.fromFAcc
                        {
                            rewindProducerIntoAccumulator(accCandidate, accToFreg)
                            emit(
                                fromFAcc(
                                    Instruction.AccMemoryPointerOperand(pointer: pointer, offset: offset)))
                            return
                        }
                    }
                    // ... or the guest address was, which happens when the value
                    // itself is a local or a constant and needs no instruction.
                    if accCandidate.result == pointer, pointer != value, accCandidate.type == .i32,
                        let accToIreg = accCandidate.toIreg
                    {
                        rewindProducerIntoAccumulator(accCandidate, accToIreg)
                        emit(
                            acc.addrFromAcc(
                                Instruction.AccMemoryValueOperand(value: value, offset: offset)))
                        return
                    }
                }
                emit(
                    narrowInstruction(
                        Instruction.StoreOperandNarrow(pointer: pointer, value: value, offset: offset)
                    ))
                return
            }
            let storeOperand = Instruction.StoreOperand(
                offset: memarg.offset,
                pointer: pointer,
                value: value
            )
            emit(instruction(storeOperand))
        }
    }

    mutating func visitLoad(_ load: WasmParser.Instruction.Load, memarg: MemArg) throws(WasmKitError) {
        let instruction: (Instruction.LoadOperand) -> Instruction
        /// The two-code-slot form, when this load has one (the atomic loads do not).
        var narrowInstruction: ((Instruction.LoadOperandNarrow) -> Instruction)? = nil
        switch load {
        case .i32Load:
            instruction = Instruction.i32Load
            narrowInstruction = Instruction.i32LoadNarrow
        case .i64Load:
            instruction = Instruction.i64Load
            narrowInstruction = Instruction.i64LoadNarrow
        case .f32Load:
            instruction = Instruction.f32Load
            narrowInstruction = Instruction.f32LoadNarrow
        case .f64Load:
            instruction = Instruction.f64Load
            narrowInstruction = Instruction.f64LoadNarrow
        case .v128Load, .v128Load8X8S, .v128Load8X8U, .v128Load16X4S, .v128Load16X4U,
            .v128Load32X2S, .v128Load32X2U, .v128Load8Splat, .v128Load16Splat, .v128Load32Splat,
            .v128Load64Splat, .v128Load32Zero, .v128Load64Zero:
            let isMemory64 = try module.isMemory64(memoryIndex: 0)
            try validator.validateMemArg(memarg, naturalAlignment: load.naturalAlignment)
            guard let opcode = SIMDOpcode.fromLoad(load) else { preconditionFailure("missing SIMDOpcode mapping: \(load)") }
            try popPushEmit(.address(isMemory64: isMemory64), .v128) { pointer, result in
                .simd(
                    Instruction.SimdOperand(
                        opcode: opcode.rawValue,
                        lane: 0,
                        reserved: 0,
                        offset: memarg.offset,
                        input0: pointer,
                        input1: .zero,
                        input2: .zero,
                        result: result
                    ))
            }
            return
        case .i32Load8S:
            instruction = Instruction.i32Load8S
            narrowInstruction = Instruction.i32Load8SNarrow
        case .i32Load8U:
            instruction = Instruction.i32Load8U
            narrowInstruction = Instruction.i32Load8UNarrow
        case .i32Load16S:
            instruction = Instruction.i32Load16S
            narrowInstruction = Instruction.i32Load16SNarrow
        case .i32Load16U:
            instruction = Instruction.i32Load16U
            narrowInstruction = Instruction.i32Load16UNarrow
        case .i64Load8S:
            instruction = Instruction.i64Load8S
            narrowInstruction = Instruction.i64Load8SNarrow
        case .i64Load8U:
            instruction = Instruction.i64Load8U
            narrowInstruction = Instruction.i64Load8UNarrow
        case .i64Load16S:
            instruction = Instruction.i64Load16S
            narrowInstruction = Instruction.i64Load16SNarrow
        case .i64Load16U:
            instruction = Instruction.i64Load16U
            narrowInstruction = Instruction.i64Load16UNarrow
        case .i64Load32S:
            instruction = Instruction.i64Load32S
            narrowInstruction = Instruction.i64Load32SNarrow
        case .i64Load32U:
            instruction = Instruction.i64Load32U
            narrowInstruction = Instruction.i64Load32UNarrow
        case .i32AtomicLoad: instruction = Instruction.i32AtomicLoad
        case .i64AtomicLoad: instruction = Instruction.i64AtomicLoad
        case .i32AtomicLoad8U: instruction = Instruction.i32AtomicLoad8U
        case .i32AtomicLoad16U: instruction = Instruction.i32AtomicLoad16U
        case .i64AtomicLoad8U: instruction = Instruction.i64AtomicLoad8U
        case .i64AtomicLoad16U: instruction = Instruction.i64AtomicLoad16U
        case .i64AtomicLoad32U: instruction = Instruction.i64AtomicLoad32U

        }
        try visitLoad(
            memarg, load.type, load.naturalAlignment, instruction, narrow: narrowInstruction,
            withCopy: Self.withCopyLoadForm(load), acc: Self.accLoadForms(load))
    }

    mutating func visitStore(_ store: WasmParser.Instruction.Store, memarg: MemArg) throws(WasmKitError) {
        let instruction: (Instruction.StoreOperand) -> Instruction
        /// The two-code-slot form, when this store has one (the atomic stores do not).
        var narrowInstruction: ((Instruction.StoreOperandNarrow) -> Instruction)? = nil
        switch store {
        case .i32Store:
            instruction = Instruction.i32Store
            narrowInstruction = Instruction.i32StoreNarrow
        case .i64Store:
            instruction = Instruction.i64Store
            narrowInstruction = Instruction.i64StoreNarrow
        case .f32Store:
            instruction = Instruction.f32Store
            narrowInstruction = Instruction.f32StoreNarrow
        case .f64Store:
            instruction = Instruction.f64Store
            narrowInstruction = Instruction.f64StoreNarrow
        case .v128Store:
            let isMemory64 = try module.isMemory64(memoryIndex: 0)
            try validator.validateMemArg(memarg, naturalAlignment: store.naturalAlignment)
            guard let opcode = SIMDOpcode.fromStore(store) else { preconditionFailure("missing SIMDOpcode mapping: \(store)") }
            let value = try popVRegOperand(.v128)
            let pointer = try popVRegOperand(.address(isMemory64: isMemory64))
            if let value = value, let pointer = pointer {
                emit(
                    .simd(
                        Instruction.SimdOperand(
                            opcode: opcode.rawValue,
                            lane: 0,
                            reserved: 0,
                            offset: memarg.offset,
                            input0: pointer,
                            input1: value,
                            input2: .zero,
                            result: .zero
                        )))
            }
            return
        case .i32Store8:
            instruction = Instruction.i32Store8
            narrowInstruction = Instruction.i32Store8Narrow
        case .i32Store16:
            instruction = Instruction.i32Store16
            narrowInstruction = Instruction.i32Store16Narrow
        case .i64Store8:
            instruction = Instruction.i64Store8
            narrowInstruction = Instruction.i64Store8Narrow
        case .i64Store16:
            instruction = Instruction.i64Store16
            narrowInstruction = Instruction.i64Store16Narrow
        case .i64Store32:
            instruction = Instruction.i64Store32
            narrowInstruction = Instruction.i64Store32Narrow
        case .i32AtomicStore: instruction = Instruction.i32AtomicStore
        case .i64AtomicStore: instruction = Instruction.i64AtomicStore
        case .i32AtomicStore8: instruction = Instruction.i32AtomicStore8
        case .i32AtomicStore16: instruction = Instruction.i32AtomicStore16
        case .i64AtomicStore8: instruction = Instruction.i64AtomicStore8
        case .i64AtomicStore16: instruction = Instruction.i64AtomicStore16
        case .i64AtomicStore32: instruction = Instruction.i64AtomicStore32
        }
        try visitStore(
            memarg, store.type, store.naturalAlignment, instruction, narrow: narrowInstruction,
            acc: Self.accStoreForms(store))
    }

    mutating func visitV128Const(value: V128) throws(WasmKitError) {
        let storage = V128Storage(value)
        pushEmit(.v128) { result in
            .v128Const(.init(lo: storage.lo, hi: storage.hi, result: result))
        }
    }

    mutating func visitI8x16Shuffle(lanes: V128ShuffleMask) throws(WasmKitError) {
        for lane in lanes.lanes where lane >= 32 {
            throw WasmKitError(message: .invalidLaneIndex(lane: lane, laneCount: 32))
        }
        try pop2PushEmit((.v128, .v128), .v128) { popped, result in
            let rhs = popped.0
            let lhs = popped.1
            let ls = lanes.lanes
            precondition(ls.count == 16)
            return .i8x16Shuffle(
                .init(
                    lane0: ls[0], lane1: ls[1], lane2: ls[2], lane3: ls[3],
                    lane4: ls[4], lane5: ls[5], lane6: ls[6], lane7: ls[7],
                    lane8: ls[8], lane9: ls[9], lane10: ls[10], lane11: ls[11],
                    lane12: ls[12], lane13: ls[13], lane14: ls[14], lane15: ls[15],
                    lhs: lhs, rhs: rhs, result: result
                ))
        }
    }

    mutating func visitSimd(_ simd: WasmParser.Instruction.Simd) throws(WasmKitError) {
        guard let opcode = SIMDOpcode.fromSimd(simd) else { preconditionFailure("missing SIMDOpcode mapping: \(simd)") }
        func emitUnaryV128() throws(WasmKitError) {
            try popPushEmit(.v128, .v128) { v0, result in
                .simd(.init(opcode: opcode.rawValue, lane: 0, reserved: 0, offset: 0, input0: v0, input1: .zero, input2: .zero, result: result))
            }
        }
        func emitBinaryV128() throws(WasmKitError) {
            try pop2PushEmit((.v128, .v128), .v128) { popped, result in
                let rhs = popped.0
                let lhs = popped.1
                return .simd(.init(opcode: opcode.rawValue, lane: 0, reserved: 0, offset: 0, input0: lhs, input1: rhs, input2: .zero, result: result))
            }
        }
        func emitTernaryV128() throws(WasmKitError) {
            try pop3PushEmit((.v128, .v128, .v128), .v128) { popped, result in
                let mask = popped.0
                let b = popped.1
                let a = popped.2
                return .simd(.init(opcode: opcode.rawValue, lane: 0, reserved: 0, offset: 0, input0: a, input1: b, input2: mask, result: result))
            }
        }
        func emitUnaryI32() throws(WasmKitError) {
            try popPushEmit(.v128, .i32) { v0, result in
                .simd(.init(opcode: opcode.rawValue, lane: 0, reserved: 0, offset: 0, input0: v0, input1: .zero, input2: .zero, result: result))
            }
        }
        func emitShift() throws(WasmKitError) {
            try pop2PushEmit((.i32, .v128), .v128) { popped, result in
                let shift = popped.0
                let vec = popped.1
                return .simd(.init(opcode: opcode.rawValue, lane: 0, reserved: 0, offset: 0, input0: vec, input1: shift, input2: .zero, result: result))
            }
        }

        switch simd {
        case .i8x16Splat, .i16x8Splat, .i32x4Splat:
            try popPushEmit(.i32, .v128) { scalar, result in
                .simd(.init(opcode: opcode.rawValue, lane: 0, reserved: 0, offset: 0, input0: scalar, input1: .zero, input2: .zero, result: result))
            }
        case .i64x2Splat:
            try popPushEmit(.i64, .v128) { scalar, result in
                .simd(.init(opcode: opcode.rawValue, lane: 0, reserved: 0, offset: 0, input0: scalar, input1: .zero, input2: .zero, result: result))
            }
        case .f32x4Splat:
            try popPushEmit(.f32, .v128) { scalar, result in
                .simd(.init(opcode: opcode.rawValue, lane: 0, reserved: 0, offset: 0, input0: scalar, input1: .zero, input2: .zero, result: result))
            }
        case .f64x2Splat:
            try popPushEmit(.f64, .v128) { scalar, result in
                .simd(.init(opcode: opcode.rawValue, lane: 0, reserved: 0, offset: 0, input0: scalar, input1: .zero, input2: .zero, result: result))
            }

        case .v128Bitselect:
            try emitTernaryV128()

        case .v128AnyTrue, .i8x16AllTrue, .i8x16Bitmask, .i16x8AllTrue, .i16x8Bitmask, .i32x4AllTrue, .i32x4Bitmask, .i64x2AllTrue, .i64x2Bitmask:
            try emitUnaryI32()

        case .i8x16Shl, .i8x16ShrS, .i8x16ShrU,
            .i16x8Shl, .i16x8ShrS, .i16x8ShrU,
            .i32x4Shl, .i32x4ShrS, .i32x4ShrU,
            .i64x2Shl, .i64x2ShrS, .i64x2ShrU:
            try emitShift()

        case .v128Not,
            .i8x16Abs, .i8x16Neg,
            .i16x8Abs, .i16x8Neg,
            .i32x4Abs, .i32x4Neg,
            .i64x2Abs, .i64x2Neg,
            .f32x4Ceil, .f32x4Floor, .f32x4Trunc, .f32x4Nearest,
            .f64x2Ceil, .f64x2Floor, .f64x2Trunc, .f64x2Nearest,
            .f32x4Abs, .f32x4Neg, .f32x4Sqrt,
            .f64x2Abs, .f64x2Neg, .f64x2Sqrt,
            .i32x4TruncSatF32X4S, .i32x4TruncSatF32X4U,
            .f32x4ConvertI32X4S, .f32x4ConvertI32X4U,
            .f64x2ConvertLowI32X4S, .f64x2ConvertLowI32X4U,
            .i32x4TruncSatF64X2SZero, .i32x4TruncSatF64X2UZero,
            .f32x4DemoteF64X2Zero, .f64x2PromoteLowF32X4,
            .i8x16Popcnt,
            .i16x8ExtaddPairwiseI8X16S, .i16x8ExtaddPairwiseI8X16U,
            .i32x4ExtaddPairwiseI16X8S, .i32x4ExtaddPairwiseI16X8U,
            .i16x8ExtendLowI8X16S, .i16x8ExtendHighI8X16S, .i16x8ExtendLowI8X16U, .i16x8ExtendHighI8X16U,
            .i32x4ExtendLowI16X8S, .i32x4ExtendHighI16X8S, .i32x4ExtendLowI16X8U, .i32x4ExtendHighI16X8U,
            .i64x2ExtendLowI32X4S, .i64x2ExtendHighI32X4S, .i64x2ExtendLowI32X4U, .i64x2ExtendHighI32X4U:
            try emitUnaryV128()

        case .v128And, .v128Andnot, .v128Or, .v128Xor,
            .i8x16Swizzle,
            .i8x16Eq, .i8x16Ne, .i8x16LtS, .i8x16LtU, .i8x16GtS, .i8x16GtU, .i8x16LeS, .i8x16LeU, .i8x16GeS, .i8x16GeU,
            .i16x8Eq, .i16x8Ne, .i16x8LtS, .i16x8LtU, .i16x8GtS, .i16x8GtU, .i16x8LeS, .i16x8LeU, .i16x8GeS, .i16x8GeU,
            .i32x4Eq, .i32x4Ne, .i32x4LtS, .i32x4LtU, .i32x4GtS, .i32x4GtU, .i32x4LeS, .i32x4LeU, .i32x4GeS, .i32x4GeU,
            .i64x2Eq, .i64x2Ne, .i64x2LtS, .i64x2GtS, .i64x2LeS, .i64x2GeS,
            .f32x4Eq, .f32x4Ne, .f32x4Lt, .f32x4Gt, .f32x4Le, .f32x4Ge,
            .f64x2Eq, .f64x2Ne, .f64x2Lt, .f64x2Gt, .f64x2Le, .f64x2Ge,
            .i8x16NarrowI16X8S, .i8x16NarrowI16X8U,
            .i16x8NarrowI32X4S, .i16x8NarrowI32X4U,
            .i8x16Add, .i8x16AddSatS, .i8x16AddSatU, .i8x16Sub, .i8x16SubSatS, .i8x16SubSatU, .i8x16MinS, .i8x16MinU, .i8x16MaxS, .i8x16MaxU, .i8x16AvgrU,
            .i16x8Add, .i16x8AddSatS, .i16x8AddSatU, .i16x8Sub, .i16x8SubSatS, .i16x8SubSatU, .i16x8Mul, .i16x8MinS, .i16x8MinU, .i16x8MaxS, .i16x8MaxU, .i16x8AvgrU,
            .i32x4Add, .i32x4Sub, .i32x4Mul, .i32x4MinS, .i32x4MinU, .i32x4MaxS, .i32x4MaxU,
            .i64x2Add, .i64x2Sub, .i64x2Mul,
            .f32x4Add, .f32x4Sub, .f32x4Mul, .f32x4Div, .f32x4Min, .f32x4Max, .f32x4Pmin, .f32x4Pmax,
            .f64x2Add, .f64x2Sub, .f64x2Mul, .f64x2Div, .f64x2Min, .f64x2Max, .f64x2Pmin, .f64x2Pmax,
            .i32x4DotI16X8S,
            .i16x8ExtmulLowI8X16S, .i16x8ExtmulHighI8X16S, .i16x8ExtmulLowI8X16U, .i16x8ExtmulHighI8X16U,
            .i32x4ExtmulLowI16X8S, .i32x4ExtmulHighI16X8S, .i32x4ExtmulLowI16X8U, .i32x4ExtmulHighI16X8U,
            .i64x2ExtmulLowI32X4S, .i64x2ExtmulHighI32X4S, .i64x2ExtmulLowI32X4U, .i64x2ExtmulHighI32X4U,
            .i16x8Q15MulrSatS:
            try emitBinaryV128()

        case .i32x4RelaxedTruncF32X4S, .i32x4RelaxedTruncF32X4U,
            .i32x4RelaxedTruncF64X2SZero, .i32x4RelaxedTruncF64X2UZero:
            try emitUnaryV128()
        case .i8x16RelaxedSwizzle,
            .f32x4RelaxedMin, .f32x4RelaxedMax, .f64x2RelaxedMin, .f64x2RelaxedMax,
            .i16x8RelaxedQ15MulrS, .i16x8RelaxedDotI8X16I7X16S:
            try emitBinaryV128()
        case .i8x16RelaxedLaneselect, .i16x8RelaxedLaneselect, .i32x4RelaxedLaneselect, .i64x2RelaxedLaneselect,
            .f32x4RelaxedMadd, .f32x4RelaxedNmadd, .f64x2RelaxedMadd, .f64x2RelaxedNmadd,
            .i32x4RelaxedDotI8X16I7X16AddS:
            try emitTernaryV128()
        }
    }

    mutating func visitSimdLane(_ simdLane: WasmParser.Instruction.SimdLane, lane: UInt8) throws(WasmKitError) {
        guard let opcode = SIMDOpcode.fromSimdLane(simdLane) else { preconditionFailure("missing SIMDOpcode mapping: \(simdLane)") }
        let laneCount: UInt8
        switch simdLane {
        case .i8x16ExtractLaneS, .i8x16ExtractLaneU, .i8x16ReplaceLane: laneCount = 16
        case .i16x8ExtractLaneS, .i16x8ExtractLaneU, .i16x8ReplaceLane: laneCount = 8
        case .i32x4ExtractLane, .i32x4ReplaceLane, .f32x4ExtractLane, .f32x4ReplaceLane: laneCount = 4
        case .i64x2ExtractLane, .i64x2ReplaceLane, .f64x2ExtractLane, .f64x2ReplaceLane: laneCount = 2
        }
        if lane >= laneCount {
            throw WasmKitError(message: .invalidLaneIndex(lane: lane, laneCount: laneCount))
        }
        switch simdLane {
        case .i8x16ExtractLaneS, .i8x16ExtractLaneU, .i16x8ExtractLaneS, .i16x8ExtractLaneU, .i32x4ExtractLane:
            try popPushEmit(.v128, .i32) { vec, result in
                .simd(.init(opcode: opcode.rawValue, lane: lane, reserved: 0, offset: 0, input0: vec, input1: .zero, input2: .zero, result: result))
            }
        case .i64x2ExtractLane:
            try popPushEmit(.v128, .i64) { vec, result in
                .simd(.init(opcode: opcode.rawValue, lane: lane, reserved: 0, offset: 0, input0: vec, input1: .zero, input2: .zero, result: result))
            }
        case .f32x4ExtractLane:
            try popPushEmit(.v128, .f32) { vec, result in
                .simd(.init(opcode: opcode.rawValue, lane: lane, reserved: 0, offset: 0, input0: vec, input1: .zero, input2: .zero, result: result))
            }
        case .f64x2ExtractLane:
            try popPushEmit(.v128, .f64) { vec, result in
                .simd(.init(opcode: opcode.rawValue, lane: lane, reserved: 0, offset: 0, input0: vec, input1: .zero, input2: .zero, result: result))
            }
        case .i8x16ReplaceLane:
            try pop2PushEmit((.i32, .v128), .v128) { popped, result in
                .simd(.init(opcode: opcode.rawValue, lane: lane, reserved: 0, offset: 0, input0: popped.1, input1: popped.0, input2: .zero, result: result))
            }
        case .i16x8ReplaceLane, .i32x4ReplaceLane:
            try pop2PushEmit((.i32, .v128), .v128) { popped, result in
                .simd(.init(opcode: opcode.rawValue, lane: lane, reserved: 0, offset: 0, input0: popped.1, input1: popped.0, input2: .zero, result: result))
            }
        case .i64x2ReplaceLane:
            try pop2PushEmit((.i64, .v128), .v128) { popped, result in
                .simd(.init(opcode: opcode.rawValue, lane: lane, reserved: 0, offset: 0, input0: popped.1, input1: popped.0, input2: .zero, result: result))
            }
        case .f32x4ReplaceLane:
            try pop2PushEmit((.f32, .v128), .v128) { popped, result in
                .simd(.init(opcode: opcode.rawValue, lane: lane, reserved: 0, offset: 0, input0: popped.1, input1: popped.0, input2: .zero, result: result))
            }
        case .f64x2ReplaceLane:
            try pop2PushEmit((.f64, .v128), .v128) { popped, result in
                .simd(.init(opcode: opcode.rawValue, lane: lane, reserved: 0, offset: 0, input0: popped.1, input1: popped.0, input2: .zero, result: result))
            }
        }
    }

    mutating func visitSimdMemLane(_ simdMemLane: WasmParser.Instruction.SimdMemLane, memarg: MemArg, lane: UInt8) throws(WasmKitError) {
        let isMemory64 = try module.isMemory64(memoryIndex: 0)
        guard let opcode = SIMDOpcode.fromSimdMemLane(simdMemLane) else { preconditionFailure("missing SIMDOpcode mapping: \(simdMemLane)") }
        let naturalAlignment: Int
        let laneCount: UInt8
        switch simdMemLane {
        case .v128Load8Lane, .v128Store8Lane: (naturalAlignment, laneCount) = (0, 16)
        case .v128Load16Lane, .v128Store16Lane: (naturalAlignment, laneCount) = (1, 8)
        case .v128Load32Lane, .v128Store32Lane: (naturalAlignment, laneCount) = (2, 4)
        case .v128Load64Lane, .v128Store64Lane: (naturalAlignment, laneCount) = (3, 2)
        }
        if lane >= laneCount {
            throw WasmKitError(message: .invalidLaneIndex(lane: lane, laneCount: laneCount))
        }
        try validator.validateMemArg(memarg, naturalAlignment: naturalAlignment)

        switch simdMemLane {
        case .v128Load8Lane, .v128Load16Lane, .v128Load32Lane, .v128Load64Lane:
            try pop2PushEmit((.v128, .address(isMemory64: isMemory64)), .v128) { popped, result in
                let vec = popped.0
                let ptr = popped.1
                return .simd(.init(opcode: opcode.rawValue, lane: lane, reserved: 0, offset: memarg.offset, input0: ptr, input1: vec, input2: .zero, result: result))
            }
        case .v128Store8Lane, .v128Store16Lane, .v128Store32Lane, .v128Store64Lane:
            let vec = try popVRegOperand(.v128)
            let ptr = try popVRegOperand(.address(isMemory64: isMemory64))
            if let vec = vec, let ptr = ptr {
                emit(.simd(.init(opcode: opcode.rawValue, lane: lane, reserved: 0, offset: memarg.offset, input0: ptr, input1: vec, input2: .zero, result: .zero)))
            }
        }
    }

    mutating func visitMemorySize(memory: UInt32) throws(WasmKitError) -> Output {
        let sizeType: ValueType = try module.isMemory64(memoryIndex: memory) ? .i64 : .i32
        pushEmit(sizeType, { .memorySize(Instruction.MemorySizeOperand(memoryIndex: memory, result: LVReg($0))) })
    }
    mutating func visitMemoryGrow(memory: UInt32) throws(WasmKitError) -> Output {
        let isMemory64 = try module.isMemory64(memoryIndex: memory)
        let sizeType = ValueType.address(isMemory64: isMemory64)
        // Just pop/push the same type (i64 or i32) value
        try popPushEmit(sizeType, sizeType) { value, result in
            .memoryGrow(
                Instruction.MemoryGrowOperand(
                    result: result, delta: value, memory: memory
                ))
        }
    }

    private mutating func visitConst(_ type: ValueType, _ value: Value) {
        // The constant is not emitted here: it is pushed on the value stack as
        // a constant, and whoever consumes it decides how it materializes -- as
        // an instruction immediate (issue 003), as a `const32`/`const64` into a
        // local or a stack slot, or, only if it is read as a register operand,
        // as a constant-pool slot. `reserve` fails only when the pool is
        // already full, in which case the constant has to be materialized here
        // while there is still a stack slot for it.
        let untyped = UntypedValue(value)
        if constantSlots.reserve(untyped) {
            // Audit (issue 008): no reset needed, for the same reason as
            // `visitLocalGet` -- a constant slot is never a stack temporary, so
            // it can never be mistaken for the last emission's result.
            valueStack.pushConst(untyped, type: type)
            return
        }
        let is32Bit = type == .i32 || type == .f32
        if is32Bit {
            pushEmit(
                type,
                {
                    .const32(
                        Instruction.Const32Operand(
                            value: UInt32(truncatingIfNeeded: untyped.storage), result: LVReg($0)))
                })
        } else {
            pushEmit(type, { .const64(Instruction.Const64Operand(value: untyped, result: LLVReg($0))) })
        }
    }
    mutating func visitI32Const(value: Int32) -> Output { visitConst(.i32, .i32(UInt32(bitPattern: value))) }
    mutating func visitI64Const(value: Int64) -> Output { visitConst(.i64, .i64(UInt64(bitPattern: value))) }
    mutating func visitF32Const(value: IEEE754.Float32) -> Output { visitConst(.f32, .f32(value.bitPattern)) }
    mutating func visitF64Const(value: IEEE754.Float64) -> Output { visitConst(.f64, .f64(value.bitPattern)) }
    mutating func visitRefNull(type: HeapType) throws(WasmKitError) {
        guard case .abstract(let abstractType) = type else {
            throw WasmKitError("concrete heap type is not implemented yet")
        }
        let typeToPush = ReferenceType(isNullable: true, heapType: type)
        pushEmit(.ref(typeToPush), { .refNull(Instruction.RefNullOperand(result: $0, type: abstractType)) })
    }
    mutating func visitRefIsNull() throws(WasmKitError) -> Output {
        let value = try valueStack.popRef()
        let result = valueStack.push(.i32)
        emit(.refIsNull(Instruction.RefIsNullOperand(value: LVReg(ensureOnVReg(value)), result: LVReg(result))))
    }
    mutating func visitRefFunc(functionIndex: UInt32) throws(WasmKitError) -> Output {
        try validator.validateRefFunc(functionIndex: functionIndex)
        pushEmit(.ref(.funcRef), { .refFunc(Instruction.RefFuncOperand(index: functionIndex, result: LVReg($0))) })
    }

    private mutating func visitUnary(
        _ operand: ValueType,
        _ instruction: @escaping (Instruction.UnaryOperand) -> Instruction,
        accToFreg: ((Instruction.AccOperand) -> Instruction)? = nil
    ) throws(WasmKitError) {
        try visitUnaryOrConversion(operand, operand, instruction, accToFreg: accToFreg)
    }

    /// The body shared by ``visitUnary(_:_:accToFreg:)`` and
    /// ``visitConversion(_:_:_:accToFreg:)``.
    ///
    /// `accToFreg`, when given, is the form that writes the result straight
    /// into the float accumulator (issue 012 stage 2). The plain instruction is
    /// still what gets emitted; the accumulator form only replaces it if the
    /// very next instruction pops the result, which is what the recorded
    /// `accProducer` lets that instruction do.
    private mutating func visitUnaryOrConversion(
        _ from: ValueType,
        _ to: ValueType,
        _ instruction: @escaping (Instruction.UnaryOperand) -> Instruction,
        accToFreg: ((Instruction.AccOperand) -> Instruction)?
    ) throws(WasmKitError) {
        let value = try popVRegOperand(from)
        let result = valueStack.push(to)
        guard let value else { return }
        let plainForm = instruction(
            Instruction.UnaryOperand(result: LVReg(result), input: LVReg(value)))
        emit(
            plainForm,
            resultRelink: { newResult in
                instruction(Instruction.UnaryOperand(result: LVReg(newResult), input: LVReg(value)))
            },
            result: result,
            accProducer: (usesFloatAccumulator ? accToFreg : nil).map { make in
                (to, nil, { make(Instruction.AccOperand(operand: value)) }, { plainForm })
            }
        )
    }
    /// Whether to emit the immediate-operand integer forms (`i32AddImm`,
    /// `brIfI32NeImm`, ...).
    ///
    /// Direct threading only, for the same reason as ``usesAccumulator``,
    /// ``foldsBinaryPairs(of:)`` and issue 015's narrow memory accesses. Under
    /// token threading every opcode is a
    /// case of one large `switch` inlined into `Execution.execute`, and
    /// dispatching to a case the compiler places at the far end of that
    /// function costs far more than the one stack load an immediate removes --
    /// a dispatch is the expensive part there, and only the fused
    /// compare-with-a-constant branches remove one. Measured on the
    /// wasmi-benchmarks suite, emitting these forms under token threading cost
    /// **21% on the execute geomean and 23% on CoreMark** (`matrix-mul` 1.40x,
    /// `spectralnorm` 1.49x), while under direct threading they gain ~3% and
    /// ~4%. The opcodes stay in the ISA either way, so a token-threaded engine
    /// still executes them correctly if handed such an instruction sequence.
    private var emitsImmediateOperandForms: Bool {
        engineConfiguration.emitsImmediateOperands
            ?? (engineConfiguration.threadingModel == .direct)
    }

    /// The constant a value-stack operand holds, when it is a constant-pool
    /// entry rather than a materialized value.
    private func constantOperand(_ source: ValueSource) -> UInt64? {
        guard case .const(let value, _) = source else { return nil }
        return value.storage
    }

    /// The `Int32` immediate field encoding `raw` as an operand of `type`, or
    /// `nil` when the constant does not fit.
    ///
    /// An `i32` operand is the low 32 bits of the slot, so *every* `i32`
    /// constant is representable. An `i64` operand is the whole slot and the
    /// immediate is **sign-extended**, so only constants that survive a
    /// truncate-to-32-and-sign-extend round trip fit; the rest keep using the
    /// constant pool. Measured over the benchmark corpus, 46% of the `i64`
    /// two-operand instructions with a constant operand fall back this way
    /// (66% over the whole 20-module corpus, which is dominated by
    /// float-bit-twiddling masks in `ffmpeg`/`spidermonkey`).
    private static func immediateEncoding(of raw: UInt64, as type: ValueType) -> Int32? {
        let low = Int32(bitPattern: UInt32(truncatingIfNeeded: raw))
        switch type {
        case .i32: return low
        case .i64: return UInt64(bitPattern: Int64(low)) == raw ? low : nil
        default: return nil
        }
    }

    /// The immediate-operand form of a fusable binary operation, and whether
    /// the constant has to be negated first.
    ///
    /// `x - c` is emitted as `x + (-c)` (as wasmi does), so there is no
    /// `*SubImm` opcode. Float operations and the trapping `div`/`rem` have no
    /// immediate form at all.
    fileprivate static func immediateOperation(
        of op: BinBinOp
    ) -> (op: IntBinImmOp, negateConstant: Bool)? {
        switch op {
        case .add: return (.add, false)
        case .sub: return (.add, true)
        case .mul: return (.mul, false)
        case .and: return (.and, false)
        case .or: return (.or, false)
        case .xor: return (.xor, false)
        case .shl: return (.shl, false)
        case .shrS: return (.shrS, false)
        case .shrU: return (.shrU, false)
        case .rotl: return (.rotl, false)
        case .rotr: return (.rotr, false)
        // Float-only operations (`div`, and anything added later) have no
        // immediate form: `immediateEncoding(of:as:)` would reject them anyway,
        // but saying so here keeps the switch honest.
        default: return nil
        }
    }

    /// Picks the immediate-operand encoding of an integer binary operation, if
    /// one of its operands is a constant that fits.
    private mutating func immediateBinaryForm(
        type: ValueType,
        immOp: (op: IntBinImmOp, negateConstant: Bool),
        lhs lhsSource: ValueSource,
        rhs rhsSource: ValueSource
    ) -> (op: IntBinImmOp, lhs: VReg, imm: Int32, constant: UntypedValue?)? {
        guard emitsImmediateOperandForms else { return nil }
        if let raw = constantOperand(rhsSource) {
            // `x - c` is emitted as `x + (-c)`, like wasmi, so that no
            // `*SubImm` opcode has to exist. The negation is done on the
            // wrapping unsigned bit pattern, which makes it exact for every
            // constant -- `Int32.min` included, since `x - 0x8000_0000` and
            // `x + 0x8000_0000` are the same value modulo 2^32. For `i64` the
            // fit check below is applied to the *negated* constant, so
            // e.g. `x - 0x8000_0000` still encodes (as `+(-2^31)`) even though
            // `0x8000_0000` itself does not.
            // The negation is done on the wrapping unsigned bit pattern, so it
            // is exact for every constant including `Int32.min`. It is narrowed
            // back to the operand width so that the pool entry a
            // superinstruction may later need has the same shape `visitConst`
            // would have given it -- otherwise `-3` as an `i32` would occupy a
            // second slot next to the one `i32.const -3` already has.
            var value = immOp.negateConstant ? (0 &- raw) : raw
            if type == .i32 { value = UInt64(UInt32(truncatingIfNeeded: value)) }
            if let imm = Self.immediateEncoding(of: value, as: type) {
                return (immOp.op, ensureOnVReg(lhsSource), imm, UntypedValue(storage: value))
            }
        }
        // A constant *left* operand only reaches the immediate position when
        // the operation commutes. This never combines with the `sub` rewrite:
        // `c - x` is not `(-c) + x`.
        if !immOp.negateConstant, immOp.op.isCommutative,
            let raw = constantOperand(lhsSource),
            let imm = Self.immediateEncoding(of: raw, as: type)
        {
            return (immOp.op, ensureOnVReg(rhsSource), imm, UntypedValue(storage: raw))
        }
        return nil
    }

    /// The plain, unfused form. Only the operations that cannot take part in a
    /// superinstruction come here: `div`/`rem`, which trap, and the float
    /// `div`/`min`/`max`/`copysign`, which have no fused opcode. Everything
    /// else goes through ``visitFusableBinary(_:_:_:fusableCondition:)``.
    private mutating func visitBinary(
        _ operand: ValueType,
        _ result: ValueType,
        _ instruction: @escaping (Instruction.BinaryOperand) -> Instruction
    ) throws(WasmKitError) {
        let rhs = try popVRegOperand(operand)
        let lhs = try popVRegOperand(operand)
        let result = valueStack.push(result)
        guard let lhs = lhs, let rhs = rhs else { return }
        emit(
            instruction(Instruction.BinaryOperand(result: LVReg(result), lhs: lhs, rhs: rhs)),
            resultRelink: { newResult in
                return instruction(Instruction.BinaryOperand(result: LVReg(newResult), lhs: lhs, rhs: rhs))
            },
            result: result
        )
    }
    /// Whether an adjacent pair of `type` operations may be folded into a
    /// two-operation superinstruction.
    ///
    /// The integer family is direct-threading only. Under token threading every
    /// opcode is an arm of one large `switch` in `doExecute`, which the compiler
    /// lowers to a tree of range checks over jump tables; the 33 integer
    /// superinstructions grow that tree enough to cost more in dispatch than the
    /// fold saves. Measured on the wasmi-benchmarks suite: emitting them under
    /// token threading is a 6.5% `execute/*` geomean regression, including on
    /// cases with no foldable pair at all, while under direct threading (which
    /// has no such switch) they gain 5.6%. Same trade-off, same resolution as
    /// ``emitsNarrowMemoryAccess``.
    ///
    /// The 18 float superinstructions predate this and are *not* gated: they
    /// measured as an improvement under both models (issue 019 Part B).
    private func foldsBinaryPairs(of type: ValueType) -> Bool {
        switch type {
        case .f32, .f64: return true
        default:
            return engineConfiguration.foldsIntegerOperationPairs
                ?? (engineConfiguration.threadingModel == .direct)
        }
    }

    /// Whether the translator hands an integer value from its producer to its
    /// consumer in the accumulator register rather than through a frame slot
    /// (issue 012).
    ///
    /// Gated to direct threading for the same reason as ``foldsBinaryPairs(of:)``
    /// and issue 015's narrow memory accesses: under token threading every
    /// opcode is an arm of one big `switch` in `doExecute`, and 89 more arms cost
    /// dispatch on every instruction, including in functions that contain no
    /// foldable pair at all. Direct threading has no such switch -- the handler
    /// table is indexed, not searched -- so it pays only for what it uses.
    ///
    /// **Never for a debuggable module.** An accumulator hand-off is a pair of
    /// instructions that has to run as a unit: the value lives only in a
    /// register, and a breakpoint stop unwinds out of `runDirectThreaded` and
    /// resumes through `wasmkit_tc_start`, which seeds `ireg`/`freg` afresh. Any
    /// stop between the producer and the consumer -- a host breakpoint, or one
    /// of the breakpoints `Debugger.step()` puts on the next instruction --
    /// would therefore hand the consumer a zero. The instruction mapping already
    /// makes a *host* breakpoint resolve to the producer (the pair collapses
    /// onto one guest address), but `step()` predicts from the run's head, which
    /// is the producer rather than the branch, and a loop whose whole body is
    /// one such pair then steps straight past its own back edge
    /// (`DebuggerTests.runPreservingBrIfBreakpoint`). Rather than teach four
    /// places about the pair, the accumulator is simply not emitted when the
    /// module is being debugged: the debugger sees the plain slot forms, which
    /// are the same computation.
    private var usesAccumulator: Bool {
        guard !module.isDebuggable else { return false }
        return engineConfiguration.usesAccumulator
            ?? (engineConfiguration.threadingModel == .direct)
    }

    /// Whether an `f64` chain travels through the float accumulator `freg`
    /// (issue 012 stage 2).
    ///
    /// Always the same as ``usesAccumulator``; it exists as a separate property
    /// so that the layout control of a benchmark A/B can turn stage 2's
    /// *emission* off while keeping its 43 opcodes in the table, which is the
    /// only way to tell the mechanism apart from the handler-layout shift that
    /// adding opcodes causes (issues 022, 025).
    private var usesFloatAccumulator: Bool { usesAccumulator }

    /// Whether a value that is *also* read after its consumer is handed on in
    /// `ireg` as well as written to its slot (issue 031).
    ///
    /// Always the same as ``usesAccumulator``; it exists as a separate property
    /// for the same reason ``usesFloatAccumulator`` does -- a benchmark A/B
    /// needs a control binary that carries issue 031's 85 opcodes in the table
    /// but takes none of its folds, because adding opcodes moves handler code
    /// around and that alone shifts the geomean (issues 022, 025, 027). Flip
    /// this to `false`, rebuild, and the difference against the real build is
    /// the mechanism rather than the layout.
    private var usesSlotAndAccumulator: Bool { usesAccumulator }

    /// Rewinds the accumulator producer `producer` away and re-emits it in its
    /// accumulator-producing form, leaving the insertion point where the
    /// consumer's accumulator-reading form must go.
    ///
    /// The producer and the consumer end up adjacent in the buffer, which is
    /// what keeps the accumulator live for exactly one dispatch -- the property
    /// the ABI's "dead everywhere else" rule (`WASMKIT_DEAD_ACCUMULATORS` in
    /// `_CWasmKit.h`) is built on. The caller must emit the consumer
    /// immediately; leaving the buffer short would drop the producer.
    private mutating func rewindProducerIntoAccumulator(
        _ producer: ISeqBuilder.AccProducer, _ reemit: () -> Instruction
    ) {
        reemitProducer(at: producer.position, reemit)
    }

    /// Rewinds to `position` and re-emits the instruction there in its
    /// accumulator-producing form.
    ///
    /// The replacement inherits the *consumer's* guest address, because
    /// ``rewindInstructionMapping(to:)`` drops the producer's own entry and the
    /// re-emission happens while the consumer is being translated. That is
    /// deliberate and load-bearing: the pair has to be entered at the producer,
    /// so the whole run must resolve to this slot and nothing may resolve
    /// *between* the two. (It is also why the accumulator is not emitted for a
    /// debuggable module at all -- see ``usesAccumulator``.)
    private mutating func reemitProducer(
        at position: MetaProgramCounter, _ reemit: () -> Instruction
    ) {
        iseqBuilder.rewind(to: position)
        self.rewindInstructionMapping(to: position)
        emit(reemit())
    }

    /// Emits a binary arithmetic operation, folding it with the operation that
    /// produced one of its operands whenever the ISA has a superinstruction for
    /// the pair.
    ///
    /// The fold applies when the previous instruction is a foldable binary
    /// operation of the same type, is still the last thing in the instruction
    /// buffer, and its result is exactly one of this operation's two operands.
    /// That result is a value-stack temporary this operation pops, so nothing
    /// else can read it and the write to its slot can simply disappear -- the
    /// same argument (and the same ``ISeqBuilder/canRewind(to:)`` guards) as
    /// the compare+branch fusion.
    ///
    /// All three operand positions the ISA covers are tried, in this order:
    /// - the intermediate as the **left** operand of the consumer, the plain
    ///   `(x op1 y) op2 z` encoding;
    /// - the intermediate as the **right** operand of a *commutative* consumer,
    ///   which is the same encoding with the two operands swapped;
    /// - the intermediate as the right operand of a non-commutative consumer,
    ///   which needs a dedicated reversed opcode (`z op2 (x op1 y)`); only
    ///   `i32.mul -> i32.sub` has one.
    ///
    /// `makeCondition`, when given, records the operation as a candidate for
    /// fusion into a following conditional branch (``FusableCondition/and`` is
    /// the only one today; see issue 023). A *fused* emission
    /// records none: the branch fusion would have to re-materialize the
    /// producer this instruction just absorbed. Both foldings save the same
    /// dispatch, so the 2% of `i32.and`s where the two compete (33 of 1559
    /// `brIfAnd` sites in the benchmark corpus) come out even either way.
    private mutating func visitFusableBinary(
        _ type: ValueType,
        _ op: BinBinOp,
        _ instruction: @escaping (Instruction.BinaryOperand) -> Instruction,
        fusableCondition makeCondition: ((_ lhs: VReg, _ rhs: VReg) -> FusableCondition)? = nil,
        fusableImmCondition makeImmCondition: ((_ lhs: VReg, _ imm: Int32) -> FusableCondition)? = nil
    ) throws(WasmKitError) {
        // Captured before `popOperand`, which resets the last emission.
        let candidate = iseqBuilder.binaryEmission
        let accCandidate = iseqBuilder.accProducer
        // Popped as `ValueSource`s rather than through `popVRegOperand`: a
        // constant operand must not be given a constant-pool slot until we know
        // the immediate form below is not taken. The two folds are unaffected --
        // they match against the register a previous *instruction* wrote, which
        // is always a value-stack temporary, so a constant (or a local) can
        // never be that register and `stackRegister` is exactly the right test.
        let rhsSource = try popOperand(type)
        let lhsSource = try popOperand(type)
        let result = valueStack.push(type)
        guard let lhsSource = lhsSource, let rhsSource = rhsSource else { return }
        let lhsProduced = lhsSource.stackRegister
        let rhsProduced = rhsSource.stackRegister

        if let candidate, candidate.type == type, foldsBinaryPairs(of: type),
            iseqBuilder.canRewind(to: candidate)
        {
            // `z` must not be the intermediate itself: its slot is no longer
            // written once the producer is rewound away. (`t op t` cannot arise
            // from a well-formed operand stack, but the check is cheap and
            // keeps the argument local.)
            var fused: (make: (Instruction.BinBinOperand) -> Instruction, z: ValueSource)?
            if candidate.result == lhsProduced, candidate.result != rhsProduced,
                let make = Self.binBinInstruction(type, candidate.op, op, reversed: false)
            {
                fused = (make, rhsSource)
            } else if candidate.result == rhsProduced, candidate.result != lhsProduced {
                if op.isCommutative,
                    let make = Self.binBinInstruction(type, candidate.op, op, reversed: false)
                {
                    fused = (make, lhsSource)
                } else if let make = Self.binBinInstruction(type, candidate.op, op, reversed: true) {
                    fused = (make, lhsSource)
                }
            }
            // The producer may have encoded its right operand as an immediate;
            // the superinstruction has no immediate form, so the constant needs
            // a pool slot. Reserving and allocating it *here* rather than at the
            // producer is what keeps the pool out of the ~93% of immediate
            // instructions that no superinstruction folds -- and out of the
            // reservation budget, so it never pushes another constant out.
            // (`x - c` is recorded as `x + (-c)`, whose bit pattern
            // `visitConst` never saw, which is why this reserves rather than
            // just allocating. A full pool simply means no fold.)
            var foldedConstantReg: VReg?
            if fused != nil, let constant = candidate.rhsConstant {
                if constantSlots.reserve(constant) {
                    foldedConstantReg = stackLayout.constReg(constantSlots.allocate(constant))
                } else {
                    // Pool full: no slot to read the constant from, so no fold.
                    fused = nil
                }
            }
            if let (make, zSource) = fused {
                let z = ensureOnVReg(zSource)
                let x = candidate.lhs
                let y = foldedConstantReg ?? candidate.rhs
                iseqBuilder.rewind(to: candidate.position)
                self.rewindInstructionMapping(to: candidate.position)
                // The candidate was reading `x` out of the accumulator, so the
                // rewind removed its producer too; put the producer back in its
                // plain form, which writes `x` to the slot the superinstruction
                // reads. See `BinaryEmission.prefix`.
                if let prefix = candidate.prefix {
                    emit(prefix())
                }
                let superForm = make(Instruction.BinBinOperand(result: result, x: x, y: y, z: z))
                emit(
                    superForm,
                    resultRelink: { newResult in
                        make(Instruction.BinBinOperand(result: newResult, x: x, y: y, z: z))
                    },
                    result: result,
                    // A superinstruction records no `binary` candidate (chains
                    // of three fold pairwise), but it does record an
                    // accumulator one: its result is the commonest consumed
                    // float temporary in the corpus, and handing it on in
                    // `freg` costs nothing.
                    accProducer: usesFloatAccumulator
                        ? Self.floatBinBinAccInstruction(type, candidate.op, op).map { makeAcc in
                            (
                                type, nil,
                                { makeAcc(Instruction.AccBinBinOperand(x: x, y: y, z: z)) },
                                { superForm }
                            )
                        }
                        : nil
                )
                return
            }
        }

        // No superinstruction covers the pair: try the accumulator instead. A
        // superinstruction is preferred when both apply because it removes the
        // same frame-slot round trip *and* a whole dispatch, so it strictly
        // dominates -- the ordering the design in issue 012 §2.3 prescribes.
        if usesAccumulator, let accCandidate, accCandidate.type == type,
            let accToIreg = accCandidate.toIreg,
            let forms = Self.accBinaryForms(type, op), iseqBuilder.canRewind(to: accCandidate)
        {
            // The accumulated value must be exactly one of the two operands and
            // not both: `t op t` would read the accumulator twice, and the
            // second read comes from a slot that is no longer written once the
            // producer is rewound away. A commutative consumer reaches the
            // "accumulator on the right" shape by swapping its operands; a
            // non-commutative one simply does not fold there (issue 022 measured
            // that shape at 72 of 3216 `i32` pairs).
            //
            // Matched against the slot each operand *already* occupies rather
            // than against `stackRegister`: with issue 031's `*ToAccAndSlot`
            // the producer keeps writing its slot, so the value may perfectly
            // well be a local (`local.set` relinked the producer into it) and
            // still travel in `ireg`. A constant is never one of these -- it has
            // no slot until the immediate form is ruled out.
            let lhsSlot = existingSlot(of: lhsSource)
            let rhsSlot = existingSlot(of: rhsSource)
            var operandSource: ValueSource?
            if accCandidate.result == lhsSlot, accCandidate.result != rhsSlot {
                operandSource = rhsSource
            } else if accCandidate.result == rhsSlot, accCandidate.result != lhsSlot,
                op.isCommutative
            {
                operandSource = lhsSource
            }
            // Issue 031's hand-off removes only the consumer's *load*: the
            // producer still writes its slot, so it does not pay for the
            // constant-pool slot that reading the other operand as a register
            // would cost. When that operand is a constant the immediate form
            // encodes, the immediate form is therefore strictly better -- one
            // slot load either way, and no pool slot. (The issue-012 fold keeps
            // its priority: it removes the store as well, which pays for the
            // pool slot; that is the ordering issue 003 measured.)
            if accCandidate.keepsSlot, let source = operandSource,
                existingSlot(of: source) == nil
            {
                operandSource = nil
            }
            if let operandSource {
                let operand = ensureOnVReg(operandSource)
                let producerPosition = accCandidate.position
                let reemitProducerPlain = accCandidate.reemitPlain
                let accResult = accCandidate.result
                // Computed *before* the rewind, which makes the candidate stale:
                // a fused branch that consumes this operation gets to undo the
                // pair and take the value out of `ireg` itself instead
                // (`brIf{Not}<T>AndAcc`, issue 031 x 023). Without this an
                // `i32.and` folded here would fall back to the slot-reading
                // fused branch, losing the hand-off the producer already offers.
                let accCompare = makeCondition.flatMap {
                    accComparisonCondition(accCandidate, $0(accResult, operand))
                }
                rewindProducerIntoAccumulator(accCandidate, accToIreg)
                let accForm = forms.fromAcc(
                    Instruction.AccUnaryOperand(result: LVReg(result), operand: operand))
                emit(
                    accForm,
                    resultRelink: { newResult in
                        forms.fromAcc(
                            Instruction.AccUnaryOperand(result: LVReg(newResult), operand: operand))
                    },
                    result: result,
                    // Still a fused-branch candidate, for the same reason it is
                    // still a superinstruction candidate: a fused branch removes
                    // the round trip *and* a dispatch, so it must keep winning.
                    // Taking it undoes this fold via the prefix.
                    fusable: makeCondition.map { (($0(accResult, operand)), result, producerPosition) },
                    fusablePrefix: (position: producerPosition, make: reemitProducerPlain),
                    // Still a superinstruction candidate. A superinstruction
                    // removes the same round trip *and* a dispatch, so it must
                    // keep winning over the accumulator; taking it means undoing
                    // this fold, which is what the `prefix` is for.
                    binary: (
                        type: type, op: op, lhs: accResult, rhs: operand, rhsConstant: nil,
                        prefix: (position: producerPosition, make: reemitProducerPlain)
                    ),
                    accCompare: accCompare,
                    // Also still an accumulator candidate: if the value this
                    // instruction writes is popped by the very next one, it
                    // becomes the chaining form and stops writing the slot.
                    accProducer: (
                        type,
                        { forms.inAcc(Instruction.AccOperand(operand: operand)) },
                        nil,
                        { accForm }
                    )
                )
                return
            }
        }

        // The same peephole for `f64`, whose values travel in `freg` (issue 012
        // stage 2). Kept separate from the integer block because a
        // non-commutative float operation *does* get a reversed opcode: unlike
        // the integer case (issue 022 measured the reversed shape at 72 of 3216
        // pairs) `slot / freg` and `slot - freg` are the shape of every
        // reciprocal in the suite's float chains.
        if usesFloatAccumulator, let accCandidate, accCandidate.type == type,
            let accToFreg = accCandidate.toFreg,
            let forms = Self.floatAccBinaryForms(type, op),
            iseqBuilder.canRewind(to: accCandidate)
        {
            var choice:
                (
                    make: (Instruction.AccUnaryOperand) -> Instruction,
                    chain: (Instruction.AccOperand) -> Instruction,
                    operand: ValueSource
                )?
            if accCandidate.result == lhsProduced, accCandidate.result != rhsProduced {
                choice = (forms.fromAcc, forms.inAcc, rhsSource)
            } else if accCandidate.result == rhsProduced, accCandidate.result != lhsProduced {
                if op.isCommutative {
                    // `freg <op> lhs`, which is `lhs <op> rhs` exactly for
                    // IEEE-754 `+` and `*`.
                    choice = (forms.fromAcc, forms.inAcc, lhsSource)
                } else if let fromAccRev = forms.fromAccRev, let inAccRev = forms.inAccRev {
                    choice = (fromAccRev, inAccRev, lhsSource)
                }
            }
            if let (make, chain, operandSource) = choice {
                let operand = ensureOnVReg(operandSource)
                let lhs = ensureOnVReg(lhsSource)
                let rhs = ensureOnVReg(rhsSource)
                let producerPosition = accCandidate.position
                let reemitProducerPlain = accCandidate.reemitPlain
                rewindProducerIntoAccumulator(accCandidate, accToFreg)
                let accForm = make(
                    Instruction.AccUnaryOperand(result: LVReg(result), operand: operand))
                emit(
                    accForm,
                    resultRelink: { newResult in
                        make(Instruction.AccUnaryOperand(result: LVReg(newResult), operand: operand))
                    },
                    result: result,
                    // Still a superinstruction candidate, for the same reason
                    // the integer form is: a two-operation fold removes the same
                    // round trip *and* a dispatch, so it must keep winning.
                    // Taking it undoes this fold through the prefix.
                    // Recorded with this operation's *source* operand order,
                    // not the order the accumulator form reads them in. All
                    // three shapes above compute `lhs <op> rhs`, so a
                    // superinstruction built on `(x, y) = (lhs, rhs)` is
                    // correct -- and it keeps the operand order byte-identical
                    // to what the unfolded translation produces. That matters:
                    // swapping them puts the slot the rewound producer wrote
                    // into the superinstruction's *first* load, one instruction
                    // closer to the store, and `spectralnorm`'s inner loop then
                    // takes 26x the store-to-load memory-order violations
                    // (`ST_MEM_ORDER_VIOL_LD_NONSPEC` 2.3M -> 60.8M) and runs
                    // 1.55x slower.
                    binary: (
                        type: type, op: op, lhs: lhs, rhs: rhs, rhsConstant: nil,
                        prefix: (position: producerPosition, make: reemitProducerPlain)
                    ),
                    accProducer: (
                        type, nil,
                        { chain(Instruction.AccOperand(operand: operand)) },
                        { accForm }
                    )
                )
                return
            }
        }

        // Issue 012 stage 1b: the very first instruction of a `loop` body may
        // read the loop's last block parameter straight out of `ireg`, where
        // the entry edge's `slotToAcc` and every back edge leave it. Its result
        // stays in `ireg` as well as going to its slot, so the loop-carried
        // dependency becomes register-to-register and the parameter's frame
        // slot stops being written at all.
        if usesAccumulator, let forms = Self.accBinaryForms(type, op),
            let loopParameter = accLoopParameterToTake(type)
        {
            // A loop parameter is a frame slot, never a constant, so matching on
            // the materialized registers here would be wrong only for the
            // *other* operand -- which is why the sources are compared and the
            // registers taken afterwards.
            var operandSource: ValueSource?
            if loopParameter == lhsSource.stackRegister, loopParameter != rhsSource.stackRegister {
                operandSource = rhsSource
            } else if loopParameter == rhsSource.stackRegister,
                loopParameter != lhsSource.stackRegister, op.isCommutative
            {
                operandSource = lhsSource
            }
            if let operandSource {
                let operand = ensureOnVReg(operandSource)
                let lhs = ensureOnVReg(lhsSource)
                let rhs = ensureOnVReg(rhsSource)
                let position = iseqBuilder.insertingPC
                controlStack.markAccParameterTaken(
                    revert: (
                        position: position, result: result,
                        makePlain: { plainResult in
                            instruction(
                                Instruction.BinaryOperand(
                                    result: LVReg(plainResult), lhs: lhs, rhs: rhs))
                        }
                    ))
                emit(
                    forms.fromAccToAcc(
                        Instruction.AccUnaryOperand(result: LVReg(result), operand: operand)),
                    resultRelink: { newResult in
                        forms.fromAccToAcc(
                            Instruction.AccUnaryOperand(result: LVReg(newResult), operand: operand))
                    },
                    result: result,
                    accHolds: result
                )
                return
            }
        }

        // Neither fold applied, so a constant operand can now be encoded into
        // the instruction. This is deliberately *last*: a superinstruction
        // removes a whole dispatch and the accumulator a frame-slot round trip,
        // both of which beat the one stack load an immediate saves, so the
        // immediate form must never preempt either (issue 003 vs 012/022).
        if let immOp = Self.immediateOperation(of: op),
            let form = immediateBinaryForm(
                type: type, immOp: immOp, lhs: lhsSource, rhs: rhsSource)
        {
            let make = Self.intBinImmInstruction(type, form.op)
            let lhs = form.lhs
            let imm = form.imm
            let immForm = make(Instruction.BinaryImmOperand(result: result, lhs: lhs, imm: imm))
            let immCondition = makeImmCondition.map { $0(lhs, imm) }
            emit(
                immForm,
                resultRelink: { newResult in
                    make(Instruction.BinaryImmOperand(result: newResult, lhs: lhs, imm: imm))
                },
                result: result,
                fusable: immCondition.map { ($0, result, nil) },
                // Still a superinstruction candidate, with the constant carried
                // instead of a register: otherwise encoding it into the
                // instruction would cost every fold whose producer takes a
                // constant, which is 12% of them.
                binary: (
                    type: type, op: form.op.binBinOp, lhs: lhs,
                    rhs: .zero, rhsConstant: form.constant, prefix: nil
                ),
                // Issue 031 x 023: a bit test against a literal mask whose
                // value came out of `ireg` reads no frame slot at all
                // (`brIf{Not}<T>AndAccImm`). `json-parse`'s hot loop is exactly
                // `i32.shl` feeding `br_if_not.i32.and`.
                accCompare: immCondition.flatMap { accComparisonCondition(accCandidate, $0) },
                // The immediate form is still an accumulator producer: issue 012
                // would otherwise lose every chain whose head takes a constant,
                // which is most of them (`i32.add x, 4` is the commonest
                // instruction in the corpus). `*ImmToAcc` is the only extra
                // opcode family this needs -- the consumer end is unchanged.
                accProducer: usesAccumulator
                    ? Self.accBinaryImmInstruction(type, form.op).map { toAcc in
                        (
                            type,
                            { toAcc(Instruction.AccBinaryImmOperand(lhs: lhs, imm: imm)) },
                            nil,
                            { immForm }
                        )
                    }
                    : nil,
                // Issue 031: and when the result is *not* a single-use temporary
                // -- `local.set` is about to relink this into a local's slot, or
                // it has a second reader -- the same operation can write the
                // slot and hand a copy on in `ireg`. This is `fibonacci-iter`'s
                // `i -= 1`, and the commonest shape in the census.
                accAndSlot: usesSlotAndAccumulator
                    ? Self.accBinaryImmAndSlotInstruction(type, form.op).map { make in
                        (
                            type: type,
                            make: { (r: VReg) in
                                make(Instruction.BinaryImmOperand(result: r, lhs: lhs, imm: imm))
                            },
                            reemitPlain: { (r: VReg) in
                                Self.intBinImmInstruction(type, form.op)(
                                    Instruction.BinaryImmOperand(result: r, lhs: lhs, imm: imm))
                            }
                        )
                    }
                    : nil
            )
            return
        }

        let lhs = ensureOnVReg(lhsSource)
        let rhs = ensureOnVReg(rhsSource)
        let plainForm = instruction(Instruction.BinaryOperand(result: LVReg(result), lhs: lhs, rhs: rhs))
        let plainCondition = makeCondition.map { $0(lhs, rhs) }
        emit(
            plainForm,
            resultRelink: { newResult in
                instruction(Instruction.BinaryOperand(result: LVReg(newResult), lhs: lhs, rhs: rhs))
            },
            result: result,
            fusable: plainCondition.map { ($0, result, nil) },
            binary: (type: type, op: op, lhs: lhs, rhs: rhs, rhsConstant: nil, prefix: nil),
            // Issue 031 x 023: the bit test's left operand can arrive in `ireg`.
            accCompare: plainCondition.flatMap { accComparisonCondition(accCandidate, $0) },
            // Recording the candidate costs two closure allocations per
            // instruction translated, so it is skipped entirely when the
            // accumulator is off (token threading): translation is startup cost.
            accProducer: usesAccumulator
                ? Self.accBinaryForms(type, op).map { forms in
                    (
                        type, { forms.toAcc(Instruction.AccBinaryOperand(lhs: lhs, rhs: rhs)) }, nil,
                        { plainForm }
                    )
                }
                    ?? (usesFloatAccumulator ? Self.floatAccBinaryForms(type, op) : nil).map { forms in
                        (
                            type, nil,
                            { forms.toAcc(Instruction.AccBinaryOperand(lhs: lhs, rhs: rhs)) },
                            { plainForm }
                        )
                    }
                : nil,
            // Issue 031: the same operation writing both. Integers only -- the
            // float accumulator has no `ToAccAndSlot` family, because a chained
            // `f64` value in the corpus is always a single-use temporary.
            accAndSlot: usesSlotAndAccumulator
                ? Self.accBinaryForms(type, op).map { forms in
                    (
                        type: type,
                        make: { (r: VReg) in
                            forms.toAccAndSlot(
                                Instruction.BinaryOperand(result: LVReg(r), lhs: lhs, rhs: rhs))
                        },
                        reemitPlain: { (r: VReg) in
                            instruction(
                                Instruction.BinaryOperand(result: LVReg(r), lhs: lhs, rhs: rhs))
                        }
                    )
                }
                : nil
        )
    }

    /// Emits a comparison, recording it as a candidate for compare+branch
    /// fusion.
    ///
    /// `makeCondition` builds the ``FusableCondition`` from the comparison's
    /// operand registers; it is `nil` only for a comparison the ISA has no
    /// fused form of (there is none left today -- every integer and float
    /// comparison is fusable).
    private mutating func visitCmp(
        _ operand: ValueType,
        _ makeCondition: ((_ lhs: VReg, _ rhs: VReg) -> FusableCondition)?,
        _ instruction: @escaping (Instruction.BinaryOperand) -> Instruction
    ) throws(WasmKitError) {
        guard let makeCondition else {
            try visitBinary(operand, .i32, instruction)
            return
        }
        // Captured before `popOperand`, which resets the last emission.
        let accCandidate = iseqBuilder.accProducer
        // See `visitFusableBinary` for why these are `ValueSource`s.
        let rhsSource = try popOperand(operand)
        let lhsSource = try popOperand(operand)
        let result = valueStack.push(.i32)
        guard let lhsSource = lhsSource, let rhsSource = rhsSource else { return }

        // Issue 031: the two optimisations no longer exclude each other. There
        // is a `brIf<cmp>AccImm` now, so "previous result <cmp> constant" takes
        // the immediate form *and* the accumulator, which reads neither operand
        // from a frame slot -- strictly better than either alone. The immediate
        // path below therefore runs unconditionally and hands its own
        // `accCompare` to the branch that may consume it.
        // With the knob off (the layout control) the pre-031 ordering is
        // restored: the accumulator wins the comparison outright and the
        // comparand goes to the constant pool.
        let accPreemptsTheImmediate =
            !usesSlotAndAccumulator && usesAccumulator && accCandidate != nil
            && (accCandidate!.result == lhsSource.stackRegister
                || accCandidate!.result == rhsSource.stackRegister)
        if !accPreemptsTheImmediate, emitsImmediateOperandForms,
            case .compare(let kind, _, _) = makeCondition(.zero, .zero)
        {
            var immediate: (kind: FusedCmpKind, lhs: VReg, imm: Int32)?
            if let raw = constantOperand(rhsSource),
                let imm = Self.immediateEncoding(of: raw, as: operand)
            {
                immediate = (kind, ensureOnVReg(lhsSource), imm)
            } else if let raw = constantOperand(lhsSource),
                let imm = Self.immediateEncoding(of: raw, as: operand)
            {
                // `c < x` is `x > c`. Exchanging the operands of an *integer*
                // comparison is exact.
                immediate = (kind.swappedOperands, ensureOnVReg(rhsSource), imm)
            }
            if let immediate {
                let make = immediate.kind.makeCmpImm
                let lhs = immediate.lhs
                let imm = immediate.imm
                let condition = FusableCondition.compareImm(
                    kind: immediate.kind, lhs: lhs, imm: imm)
                emit(
                    make(Instruction.BinaryImmOperand(result: result, lhs: lhs, imm: imm)),
                    resultRelink: { newResult in
                        make(Instruction.BinaryImmOperand(result: newResult, lhs: lhs, imm: imm))
                    },
                    result: result,
                    fusable: (condition, result, nil),
                    accCompare: accComparisonCondition(accCandidate, condition)
                )
                return
            }
        }

        let lhs = ensureOnVReg(lhsSource)
        let rhs = ensureOnVReg(rhsSource)
        let plain = makeCondition(lhs, rhs)
        emit(
            instruction(Instruction.BinaryOperand(result: LVReg(result), lhs: lhs, rhs: rhs)),
            resultRelink: { newResult in
                return instruction(Instruction.BinaryOperand(result: LVReg(newResult), lhs: lhs, rhs: rhs))
            },
            result: result,
            fusable: (plain, result, nil),
            accCompare: accComparisonCondition(accCandidate, plain)
        )
    }

    /// Upgrades a just-built comparison condition to its accumulator form when
    /// one of the comparison's operands is exactly what the instruction
    /// immediately before it produced.
    ///
    /// Returns `nil` when it does not apply, in which case the caller records
    /// the plain condition. The comparison itself is still emitted in its slot
    /// form either way: the rewrite only happens if a branch actually consumes
    /// the comparison, and it is that branch (through
    /// ``fuseCompareIntoBranch(_:condition:)``) that rewinds both instructions
    /// away and re-emits them.
    private func accComparisonCondition(
        _ candidate: ISeqBuilder.AccProducer?,
        _ condition: FusableCondition
    ) -> ISeqBuilder.AccCompare? {
        guard usesAccumulator, let candidate, iseqBuilder.canRewind(to: candidate)
        else { return nil }
        // The operand registers come out of the condition itself, which the
        // caller built from the very registers it emitted.
        let (lhs, rhs): (VReg, VReg) = {
            switch condition {
            case .compare(_, let l, let r): return (l, r)
            case .floatCompare(_, let l, let r): return (l, r)
            case .and(_, let l, let r): return (l, r)
            case .compareImm(_, let l, _): return (l, l)
            case .andImm(_, let l, _): return (l, l)
            case .i32Eqz(let i): return (i, i)
            case .i64Eqz(let i): return (i, i)
            case .negated: return (.zero, .zero)
            }
        }()
        // The accumulator forms read the value on the left, so a value produced
        // into the comparison's *right* operand swaps both the operands and the
        // predicate (`a < ireg` is `ireg > a`; for floats `a < freg` is
        // `freg > a`, which is exact under NaN because both are false on an
        // unordered pair). The operand must be exactly one of the two:
        // `t <cmp> t` would read a slot the rewind stops writing.
        func swapForRight<Kind>(_ kind: Kind, _ swapped: Kind) -> (kind: Kind, rhs: VReg)? {
            if candidate.result == lhs, candidate.result != rhs { return (kind, rhs) }
            if candidate.result == rhs, candidate.result != lhs { return (swapped, lhs) }
            return nil
        }
        switch condition {
        case .compare(let kind, _, _):
            guard let toIreg = candidate.toIreg, candidate.type == kind.operandType,
                let (predicate, slot) = swapForRight(kind, kind.swapped)
            else { return nil }
            let operand = { (offset: BrOffset) in
                Instruction.BrIfAccCmpOperand(rhs: slot, offset: offset)
            }
            return ISeqBuilder.AccCompare(
                makeBranch: { polarity, offset in
                    let fused = polarity == .ifTrue ? predicate : predicate.complement
                    return fused.makeBrIfAcc(operand(offset))
                },
                producerPosition: candidate.position, reemitProducer: toIreg)
        case .floatCompare(let kind, _, _):
            guard usesFloatAccumulator, let toFreg = candidate.toFreg,
                candidate.type == kind.operandType,
                let (predicate, slot) = swapForRight(kind, kind.swapped),
                // Both polarities must exist, since the branch that consumes
                // this comparison may want either. `f32` has neither.
                let makeTrue = predicate.makeBrIfAcc(polarity: .ifTrue),
                let makeFalse = predicate.makeBrIfAcc(polarity: .ifFalse)
            else { return nil }
            return ISeqBuilder.AccCompare(
                makeBranch: { polarity, offset in
                    let make = polarity == .ifTrue ? makeTrue : makeFalse
                    return make(Instruction.BrIfAccCmpOperand(rhs: slot, offset: offset))
                },
                producerPosition: candidate.position, reemitProducer: toFreg)
        case .and(let width, _, _):
            // A bit test is symmetric, so the accumulated value can be either
            // operand and the other one becomes the slot (issue 031 x 023).
            guard usesSlotAndAccumulator, let toIreg = candidate.toIreg,
                candidate.type == (width == .i32 ? .i32 : .i64),
                let (_, slot) = swapForRight(width, width)
            else { return nil }
            return ISeqBuilder.AccCompare(
                makeBranch: { polarity, offset in
                    width.makeBrIfAcc(polarity: polarity, rhs: slot, offset: offset)
                },
                producerPosition: candidate.position, reemitProducer: toIreg)
        case .compareImm(let kind, let cmpLhs, let imm):
            // Issue 031: the constant stays in the instruction *and* the left
            // operand arrives in `ireg`, so the branch reads no frame slot at
            // all. Only the left position exists here -- the immediate form
            // already put the constant on the right.
            guard usesSlotAndAccumulator, let toIreg = candidate.toIreg,
                candidate.type == kind.operandType, candidate.result == cmpLhs
            else { return nil }
            return ISeqBuilder.AccCompare(
                makeBranch: { polarity, offset in
                    let fused = polarity == .ifTrue ? kind : kind.complement
                    return fused.makeBrIfAccImm(
                        Instruction.BrIfAccCmpImmOperand(imm: imm, offset: offset))
                },
                producerPosition: candidate.position, reemitProducer: toIreg)
        case .andImm(let width, let andLhs, let imm):
            guard usesSlotAndAccumulator, let toIreg = candidate.toIreg,
                candidate.type == (width == .i32 ? .i32 : .i64),
                candidate.result == andLhs
            else { return nil }
            return ISeqBuilder.AccCompare(
                makeBranch: { polarity, offset in
                    width.makeBrIfAccImm(polarity: polarity, imm: imm, offset: offset)
                },
                producerPosition: candidate.position, reemitProducer: toIreg)
        case .i32Eqz, .i64Eqz, .negated:
            return nil
        }
    }
    private mutating func visitConversion(
        _ from: ValueType, _ to: ValueType,
        _ instruction: @escaping (Instruction.UnaryOperand) -> Instruction,
        accToFreg: ((Instruction.AccOperand) -> Instruction)? = nil
    ) throws(WasmKitError) {
        try visitUnaryOrConversion(from, to, instruction, accToFreg: accToFreg)
    }
    /// The accumulator form of a comparison, carried through an `i32.eqz` /
    /// `i64.eqz` that negates it.
    ///
    /// `<cmp>; eqz; br_if` folds to one fused branch of the opposite polarity
    /// (issue 019); when the comparison's own operand arrived in a register the
    /// accumulator form has to survive that chaining too, or the rewrite
    /// silently falls back to the slot form. mandelbrot's *second* unrolled
    /// escape check is exactly this shape -- LLVM emits `f64.gt; i32.eqz; if`
    /// for it -- so without this the accumulator reaches only one of the two.
    ///
    /// Negating a boolean is exact for float comparisons as well: the value
    /// being inverted is the 0/1 the comparison produced, not the predicate.
    private static func negatedAccCompare(
        _ inner: ISeqBuilder.AccCompare?
    ) -> ISeqBuilder.AccCompare? {
        guard let inner else { return nil }
        let makeBranch = inner.makeBranch
        return ISeqBuilder.AccCompare(
            makeBranch: { polarity, offset in makeBranch(polarity.flipped, offset) },
            producerPosition: inner.producerPosition,
            reemitProducer: inner.reemitProducer)
    }

    mutating func visitI32Eqz() throws(WasmKitError) -> Output {
        // Captured before `popVRegOperand`, which resets the last emission.
        let candidate = iseqBuilder.fusableEmission
        let value = try popVRegOperand(.i32)
        let result = valueStack.push(.i32)
        guard let value = value else { return }
        // When the operand is a condition another instruction just computed,
        // the pair is itself a fusable condition -- the negation of the first.
        // It is recorded with that instruction's start position, so a branch
        // consuming this `i32.eqz` rewinds both away and emits a single fused
        // branch of the opposite polarity. Nothing is lost when no branch
        // follows: the `i32.eqz` below is still emitted and still materializes
        // the boolean.
        let fusable: (condition: FusableCondition, result: VReg, start: MetaProgramCounter?)
        // The chained condition inherits the candidate's `prefix` as well: if
        // the candidate read its own left operand out of the accumulator, the
        // rewind that folds this pair into a branch removes that producer too,
        // and it has to come back in its slot-writing form. See
        // ``FusableEmission/prefix``.
        var fusablePrefix: (position: MetaProgramCounter, make: () -> Instruction)? = nil
        // ... and its accumulator form, negated the same way. See
        // ``negatedAccCompare(_:)``.
        var accCompare: ISeqBuilder.AccCompare? = nil
        if let candidate, candidate.result == value, iseqBuilder.canRewind(to: candidate) {
            fusable = (.negated(candidate.condition), result, candidate.position)
            fusablePrefix = candidate.prefix.map { (position: candidate.position, make: $0) }
            accCompare = Self.negatedAccCompare(candidate.accCompare)
        } else {
            fusable = (.i32Eqz(input: value), result, nil)
        }
        emit(
            .i32Eqz(Instruction.UnaryOperand(result: LVReg(result), input: LVReg(value))),
            resultRelink: { newResult in
                .i32Eqz(Instruction.UnaryOperand(result: LVReg(newResult), input: LVReg(value)))
            },
            result: result,
            fusable: fusable,
            fusablePrefix: fusablePrefix,
            accCompare: accCompare
        )
    }
    mutating func visitCmp(_ cmp: WasmParser.Instruction.Cmp) throws(WasmKitError) {
        let operand: ValueType
        let instruction: (Instruction.BinaryOperand) -> Instruction
        let fusedKind: FusedCmpKind?
        let fusedFloatKind: FusedFCmpKind?
        switch cmp {
        case .i32Eq: (operand, instruction, fusedKind, fusedFloatKind) = (.i32, Instruction.i32Eq, .i32Eq, nil)
        case .i32Ne: (operand, instruction, fusedKind, fusedFloatKind) = (.i32, Instruction.i32Ne, .i32Ne, nil)
        case .i32LtS: (operand, instruction, fusedKind, fusedFloatKind) = (.i32, Instruction.i32LtS, .i32LtS, nil)
        case .i32LtU: (operand, instruction, fusedKind, fusedFloatKind) = (.i32, Instruction.i32LtU, .i32LtU, nil)
        case .i32GtS: (operand, instruction, fusedKind, fusedFloatKind) = (.i32, Instruction.i32GtS, .i32GtS, nil)
        case .i32GtU: (operand, instruction, fusedKind, fusedFloatKind) = (.i32, Instruction.i32GtU, .i32GtU, nil)
        case .i32LeS: (operand, instruction, fusedKind, fusedFloatKind) = (.i32, Instruction.i32LeS, .i32LeS, nil)
        case .i32LeU: (operand, instruction, fusedKind, fusedFloatKind) = (.i32, Instruction.i32LeU, .i32LeU, nil)
        case .i32GeS: (operand, instruction, fusedKind, fusedFloatKind) = (.i32, Instruction.i32GeS, .i32GeS, nil)
        case .i32GeU: (operand, instruction, fusedKind, fusedFloatKind) = (.i32, Instruction.i32GeU, .i32GeU, nil)
        case .i64Eq: (operand, instruction, fusedKind, fusedFloatKind) = (.i64, Instruction.i64Eq, .i64Eq, nil)
        case .i64Ne: (operand, instruction, fusedKind, fusedFloatKind) = (.i64, Instruction.i64Ne, .i64Ne, nil)
        case .i64LtS: (operand, instruction, fusedKind, fusedFloatKind) = (.i64, Instruction.i64LtS, .i64LtS, nil)
        case .i64LtU: (operand, instruction, fusedKind, fusedFloatKind) = (.i64, Instruction.i64LtU, .i64LtU, nil)
        case .i64GtS: (operand, instruction, fusedKind, fusedFloatKind) = (.i64, Instruction.i64GtS, .i64GtS, nil)
        case .i64GtU: (operand, instruction, fusedKind, fusedFloatKind) = (.i64, Instruction.i64GtU, .i64GtU, nil)
        case .i64LeS: (operand, instruction, fusedKind, fusedFloatKind) = (.i64, Instruction.i64LeS, .i64LeS, nil)
        case .i64LeU: (operand, instruction, fusedKind, fusedFloatKind) = (.i64, Instruction.i64LeU, .i64LeU, nil)
        case .i64GeS: (operand, instruction, fusedKind, fusedFloatKind) = (.i64, Instruction.i64GeS, .i64GeS, nil)
        case .i64GeU: (operand, instruction, fusedKind, fusedFloatKind) = (.i64, Instruction.i64GeU, .i64GeU, nil)
        case .f32Eq: (operand, instruction, fusedKind, fusedFloatKind) = (.f32, Instruction.f32Eq, nil, .f32Eq)
        case .f32Ne: (operand, instruction, fusedKind, fusedFloatKind) = (.f32, Instruction.f32Ne, nil, .f32Ne)
        case .f32Lt: (operand, instruction, fusedKind, fusedFloatKind) = (.f32, Instruction.f32Lt, nil, .f32Lt)
        case .f32Gt: (operand, instruction, fusedKind, fusedFloatKind) = (.f32, Instruction.f32Gt, nil, .f32Gt)
        case .f32Le: (operand, instruction, fusedKind, fusedFloatKind) = (.f32, Instruction.f32Le, nil, .f32Le)
        case .f32Ge: (operand, instruction, fusedKind, fusedFloatKind) = (.f32, Instruction.f32Ge, nil, .f32Ge)
        case .f64Eq: (operand, instruction, fusedKind, fusedFloatKind) = (.f64, Instruction.f64Eq, nil, .f64Eq)
        case .f64Ne: (operand, instruction, fusedKind, fusedFloatKind) = (.f64, Instruction.f64Ne, nil, .f64Ne)
        case .f64Lt: (operand, instruction, fusedKind, fusedFloatKind) = (.f64, Instruction.f64Lt, nil, .f64Lt)
        case .f64Gt: (operand, instruction, fusedKind, fusedFloatKind) = (.f64, Instruction.f64Gt, nil, .f64Gt)
        case .f64Le: (operand, instruction, fusedKind, fusedFloatKind) = (.f64, Instruction.f64Le, nil, .f64Le)
        case .f64Ge: (operand, instruction, fusedKind, fusedFloatKind) = (.f64, Instruction.f64Ge, nil, .f64Ge)
        }
        let makeCondition: ((VReg, VReg) -> FusableCondition)?
        if let fusedKind {
            makeCondition = { .compare(kind: fusedKind, lhs: $0, rhs: $1) }
        } else if let fusedFloatKind {
            makeCondition = { .floatCompare(kind: fusedFloatKind, lhs: $0, rhs: $1) }
        } else {
            makeCondition = nil
        }
        try visitCmp(operand, makeCondition, instruction)
    }
    public mutating func visitBinary(_ binary: WasmParser.Instruction.Binary) throws(WasmKitError) {
        // Every non-trapping arithmetic form goes through `visitFusableBinary`,
        // which folds an adjacent producer/consumer pair into a two-operation
        // superinstruction whenever the ISA has one for that pair. `div`/`rem`
        // and the float `div`/`min`/`max`/`copysign` are deliberately left on
        // the plain path: they either trap or have no superinstruction.
        //
        // `and` additionally records a fusable condition: a bit test whose
        // result is popped by a conditional branch becomes one
        // `brIf{Not}{I32,I64}And`.
        switch binary {
        case .f32Add: return try visitFusableBinary(.f32, .add, Instruction.f32Add)
        case .f32Sub: return try visitFusableBinary(.f32, .sub, Instruction.f32Sub)
        case .f32Mul: return try visitFusableBinary(.f32, .mul, Instruction.f32Mul)
        case .f32Div: return try visitFusableBinary(.f32, .div, Instruction.f32Div)
        case .f64Add: return try visitFusableBinary(.f64, .add, Instruction.f64Add)
        case .f64Sub: return try visitFusableBinary(.f64, .sub, Instruction.f64Sub)
        case .f64Mul: return try visitFusableBinary(.f64, .mul, Instruction.f64Mul)
        case .f64Div: return try visitFusableBinary(.f64, .div, Instruction.f64Div)
        case .i32Add: return try visitFusableBinary(.i32, .add, Instruction.i32Add)
        case .i32Sub: return try visitFusableBinary(.i32, .sub, Instruction.i32Sub)
        case .i32Mul: return try visitFusableBinary(.i32, .mul, Instruction.i32Mul)
        case .i32Or: return try visitFusableBinary(.i32, .or, Instruction.i32Or)
        case .i32Xor: return try visitFusableBinary(.i32, .xor, Instruction.i32Xor)
        case .i32Shl: return try visitFusableBinary(.i32, .shl, Instruction.i32Shl)
        case .i32ShrS: return try visitFusableBinary(.i32, .shrS, Instruction.i32ShrS)
        case .i32ShrU: return try visitFusableBinary(.i32, .shrU, Instruction.i32ShrU)
        case .i32Rotl: return try visitFusableBinary(.i32, .rotl, Instruction.i32Rotl)
        case .i32Rotr: return try visitFusableBinary(.i32, .rotr, Instruction.i32Rotr)
        case .i64Add: return try visitFusableBinary(.i64, .add, Instruction.i64Add)
        case .i64Sub: return try visitFusableBinary(.i64, .sub, Instruction.i64Sub)
        case .i64Mul: return try visitFusableBinary(.i64, .mul, Instruction.i64Mul)
        case .i64Or: return try visitFusableBinary(.i64, .or, Instruction.i64Or)
        case .i64Xor: return try visitFusableBinary(.i64, .xor, Instruction.i64Xor)
        case .i64Shl: return try visitFusableBinary(.i64, .shl, Instruction.i64Shl)
        case .i64ShrS: return try visitFusableBinary(.i64, .shrS, Instruction.i64ShrS)
        case .i64ShrU: return try visitFusableBinary(.i64, .shrU, Instruction.i64ShrU)
        case .i64Rotl: return try visitFusableBinary(.i64, .rotl, Instruction.i64Rotl)
        case .i64Rotr: return try visitFusableBinary(.i64, .rotr, Instruction.i64Rotr)
        case .i32And:
            return try visitFusableBinary(
                .i32, .and, Instruction.i32And,
                fusableCondition: { .and(width: .i32, lhs: $0, rhs: $1) },
                fusableImmCondition: { .andImm(width: .i32, lhs: $0, imm: $1) })
        case .i64And:
            return try visitFusableBinary(
                .i64, .and, Instruction.i64And,
                fusableCondition: { .and(width: .i64, lhs: $0, rhs: $1) },
                fusableImmCondition: { .andImm(width: .i64, lhs: $0, imm: $1) })
        default: break
        }
        let operand: ValueType
        let result: ValueType
        let instruction: (Instruction.BinaryOperand) -> Instruction
        switch binary {
        case .i32Add: (operand, result, instruction) = (.i32, .i32, Instruction.i32Add)
        case .i32Sub: (operand, result, instruction) = (.i32, .i32, Instruction.i32Sub)
        case .i32Mul: (operand, result, instruction) = (.i32, .i32, Instruction.i32Mul)
        case .i32DivS: (operand, result, instruction) = (.i32, .i32, Instruction.i32DivS)
        case .i32DivU: (operand, result, instruction) = (.i32, .i32, Instruction.i32DivU)
        case .i32RemS: (operand, result, instruction) = (.i32, .i32, Instruction.i32RemS)
        case .i32RemU: (operand, result, instruction) = (.i32, .i32, Instruction.i32RemU)
        case .i32And: (operand, result, instruction) = (.i32, .i32, Instruction.i32And)
        case .i32Or: (operand, result, instruction) = (.i32, .i32, Instruction.i32Or)
        case .i32Xor: (operand, result, instruction) = (.i32, .i32, Instruction.i32Xor)
        case .i32Shl: (operand, result, instruction) = (.i32, .i32, Instruction.i32Shl)
        case .i32ShrS: (operand, result, instruction) = (.i32, .i32, Instruction.i32ShrS)
        case .i32ShrU: (operand, result, instruction) = (.i32, .i32, Instruction.i32ShrU)
        case .i32Rotl: (operand, result, instruction) = (.i32, .i32, Instruction.i32Rotl)
        case .i32Rotr: (operand, result, instruction) = (.i32, .i32, Instruction.i32Rotr)
        case .i64Add: (operand, result, instruction) = (.i64, .i64, Instruction.i64Add)
        case .i64Sub: (operand, result, instruction) = (.i64, .i64, Instruction.i64Sub)
        case .i64Mul: (operand, result, instruction) = (.i64, .i64, Instruction.i64Mul)
        case .i64DivS: (operand, result, instruction) = (.i64, .i64, Instruction.i64DivS)
        case .i64DivU: (operand, result, instruction) = (.i64, .i64, Instruction.i64DivU)
        case .i64RemS: (operand, result, instruction) = (.i64, .i64, Instruction.i64RemS)
        case .i64RemU: (operand, result, instruction) = (.i64, .i64, Instruction.i64RemU)
        case .i64And: (operand, result, instruction) = (.i64, .i64, Instruction.i64And)
        case .i64Or: (operand, result, instruction) = (.i64, .i64, Instruction.i64Or)
        case .i64Xor: (operand, result, instruction) = (.i64, .i64, Instruction.i64Xor)
        case .i64Shl: (operand, result, instruction) = (.i64, .i64, Instruction.i64Shl)
        case .i64ShrS: (operand, result, instruction) = (.i64, .i64, Instruction.i64ShrS)
        case .i64ShrU: (operand, result, instruction) = (.i64, .i64, Instruction.i64ShrU)
        case .i64Rotl: (operand, result, instruction) = (.i64, .i64, Instruction.i64Rotl)
        case .i64Rotr: (operand, result, instruction) = (.i64, .i64, Instruction.i64Rotr)
        case .f32Add: (operand, result, instruction) = (.f32, .f32, Instruction.f32Add)
        case .f32Sub: (operand, result, instruction) = (.f32, .f32, Instruction.f32Sub)
        case .f32Mul: (operand, result, instruction) = (.f32, .f32, Instruction.f32Mul)
        case .f32Div: (operand, result, instruction) = (.f32, .f32, Instruction.f32Div)
        case .f32Min: (operand, result, instruction) = (.f32, .f32, Instruction.f32Min)
        case .f32Max: (operand, result, instruction) = (.f32, .f32, Instruction.f32Max)
        case .f32Copysign: (operand, result, instruction) = (.f32, .f32, Instruction.f32CopySign)
        case .f64Add: (operand, result, instruction) = (.f64, .f64, Instruction.f64Add)
        case .f64Sub: (operand, result, instruction) = (.f64, .f64, Instruction.f64Sub)
        case .f64Mul: (operand, result, instruction) = (.f64, .f64, Instruction.f64Mul)
        case .f64Div: (operand, result, instruction) = (.f64, .f64, Instruction.f64Div)
        case .f64Min: (operand, result, instruction) = (.f64, .f64, Instruction.f64Min)
        case .f64Max: (operand, result, instruction) = (.f64, .f64, Instruction.f64Max)
        case .f64Copysign: (operand, result, instruction) = (.f64, .f64, Instruction.f64CopySign)
        }
        try visitBinary(operand, result, instruction)
    }
    mutating func visitI64Eqz() throws(WasmKitError) -> Output {
        // Captured before `popVRegOperand`, which resets the last emission.
        let candidate = iseqBuilder.fusableEmission
        let value = try popVRegOperand(.i64)
        let result = valueStack.push(.i32)
        guard let value = value else { return }
        // Same chain as `visitI32Eqz`: when the operand is what the previous
        // instruction just computed, the pair is the negation of that
        // instruction's condition, recorded at *its* start position so that a
        // following branch rewinds both away. The operand here is an `i64`, so
        // the only condition that can reach this is a 64-bit `and`
        // (`i64.and; i64.eqz; br_if` -> `brIfNotI64And`); everything else a
        // `FusableCondition` can describe produces an `i32`.
        let fusable: (condition: FusableCondition, result: VReg, start: MetaProgramCounter?)
        // The chained condition inherits the candidate's `prefix` as well: if
        // the candidate read its own left operand out of the accumulator, the
        // rewind that folds this pair into a branch removes that producer too,
        // and it has to come back in its slot-writing form. See
        // ``FusableEmission/prefix``.
        var fusablePrefix: (position: MetaProgramCounter, make: () -> Instruction)? = nil
        // ... and its accumulator form, negated the same way. See
        // ``negatedAccCompare(_:)``.
        var accCompare: ISeqBuilder.AccCompare? = nil
        if let candidate, candidate.result == value, iseqBuilder.canRewind(to: candidate) {
            fusable = (.negated(candidate.condition), result, candidate.position)
            fusablePrefix = candidate.prefix.map { (position: candidate.position, make: $0) }
            accCompare = Self.negatedAccCompare(candidate.accCompare)
        } else {
            fusable = (.i64Eqz(input: value), result, nil)
        }
        emit(
            .i64Eqz(Instruction.UnaryOperand(result: LVReg(result), input: LVReg(value))),
            resultRelink: { newResult in
                .i64Eqz(Instruction.UnaryOperand(result: LVReg(newResult), input: LVReg(value)))
            },
            result: result,
            fusable: fusable,
            fusablePrefix: fusablePrefix,
            accCompare: accCompare
        )
    }
    mutating func visitUnary(_ unary: WasmParser.Instruction.Unary) throws(WasmKitError) {
        let operand: ValueType
        let instruction: (Instruction.UnaryOperand) -> Instruction
        var accToFreg: ((Instruction.AccOperand) -> Instruction)? = nil
        switch unary {
        case .i32Clz: (operand, instruction) = (.i32, Instruction.i32Clz)
        case .i32Ctz: (operand, instruction) = (.i32, Instruction.i32Ctz)
        case .i32Popcnt: (operand, instruction) = (.i32, Instruction.i32Popcnt)
        case .i64Clz: (operand, instruction) = (.i64, Instruction.i64Clz)
        case .i64Ctz: (operand, instruction) = (.i64, Instruction.i64Ctz)
        case .i64Popcnt: (operand, instruction) = (.i64, Instruction.i64Popcnt)
        case .f32Abs: (operand, instruction) = (.f32, Instruction.f32Abs)
        case .f32Neg: (operand, instruction) = (.f32, Instruction.f32Neg)
        case .f32Ceil: (operand, instruction) = (.f32, Instruction.f32Ceil)
        case .f32Floor: (operand, instruction) = (.f32, Instruction.f32Floor)
        case .f32Trunc: (operand, instruction) = (.f32, Instruction.f32Trunc)
        case .f32Nearest: (operand, instruction) = (.f32, Instruction.f32Nearest)
        case .f32Sqrt: (operand, instruction) = (.f32, Instruction.f32Sqrt)
        case .f64Abs: (operand, instruction) = (.f64, Instruction.f64Abs)
        case .f64Neg: (operand, instruction) = (.f64, Instruction.f64Neg)
        case .f64Ceil: (operand, instruction) = (.f64, Instruction.f64Ceil)
        case .f64Floor: (operand, instruction) = (.f64, Instruction.f64Floor)
        case .f64Trunc: (operand, instruction) = (.f64, Instruction.f64Trunc)
        case .f64Nearest: (operand, instruction) = (.f64, Instruction.f64Nearest)
        case .f64Sqrt:
            // The only `f64` unary operation the corpus shows at the head of an
            // adjacent producer/consumer pair (`nbody`'s `d * sqrt(d)`).
            (operand, instruction) = (.f64, Instruction.f64Sqrt)
            accToFreg = Instruction.f64SqrtToAcc
        case .i32Extend8S: (operand, instruction) = (.i32, Instruction.i32Extend8S)
        case .i32Extend16S: (operand, instruction) = (.i32, Instruction.i32Extend16S)
        case .i64Extend8S: (operand, instruction) = (.i64, Instruction.i64Extend8S)
        case .i64Extend16S: (operand, instruction) = (.i64, Instruction.i64Extend16S)
        case .i64Extend32S: (operand, instruction) = (.i64, Instruction.i64Extend32S)
        }
        try visitUnary(operand, instruction, accToFreg: accToFreg)
    }
    mutating func visitConversion(_ conversion: WasmParser.Instruction.Conversion) throws(WasmKitError) {
        let from: ValueType
        let to: ValueType
        let instruction: (Instruction.UnaryOperand) -> Instruction
        switch conversion {
        case .i32WrapI64: (from, to, instruction) = (.i64, .i32, Instruction.i32WrapI64)
        case .i32TruncF32S: (from, to, instruction) = (.f32, .i32, Instruction.i32TruncF32S)
        case .i32TruncF32U: (from, to, instruction) = (.f32, .i32, Instruction.i32TruncF32U)
        case .i32TruncF64S: (from, to, instruction) = (.f64, .i32, Instruction.i32TruncF64S)
        case .i32TruncF64U: (from, to, instruction) = (.f64, .i32, Instruction.i32TruncF64U)
        case .i64ExtendI32S: (from, to, instruction) = (.i32, .i64, Instruction.i64ExtendI32S)
        case .i64ExtendI32U: (from, to, instruction) = (.i32, .i64, Instruction.i64ExtendI32U)
        case .i64TruncF32S: (from, to, instruction) = (.f32, .i64, Instruction.i64TruncF32S)
        case .i64TruncF32U: (from, to, instruction) = (.f32, .i64, Instruction.i64TruncF32U)
        case .i64TruncF64S: (from, to, instruction) = (.f64, .i64, Instruction.i64TruncF64S)
        case .i64TruncF64U: (from, to, instruction) = (.f64, .i64, Instruction.i64TruncF64U)
        case .f32ConvertI32S: (from, to, instruction) = (.i32, .f32, Instruction.f32ConvertI32S)
        case .f32ConvertI32U: (from, to, instruction) = (.i32, .f32, Instruction.f32ConvertI32U)
        case .f32ConvertI64S: (from, to, instruction) = (.i64, .f32, Instruction.f32ConvertI64S)
        case .f32ConvertI64U: (from, to, instruction) = (.i64, .f32, Instruction.f32ConvertI64U)
        case .f32DemoteF64: (from, to, instruction) = (.f64, .f32, Instruction.f32DemoteF64)
        case .f64ConvertI32S: (from, to, instruction) = (.i32, .f64, Instruction.f64ConvertI32S)
        case .f64ConvertI32U: (from, to, instruction) = (.i32, .f64, Instruction.f64ConvertI32U)
        case .f64ConvertI64S: (from, to, instruction) = (.i64, .f64, Instruction.f64ConvertI64S)
        case .f64ConvertI64U: (from, to, instruction) = (.i64, .f64, Instruction.f64ConvertI64U)
        case .f64PromoteF32: (from, to, instruction) = (.f32, .f64, Instruction.f64PromoteF32)
        case .i32ReinterpretF32: (from, to, instruction) = (.f32, .i32, Instruction.i32ReinterpretF32)
        case .i64ReinterpretF64: (from, to, instruction) = (.f64, .i64, Instruction.i64ReinterpretF64)
        case .f32ReinterpretI32: (from, to, instruction) = (.i32, .f32, Instruction.f32ReinterpretI32)
        case .f64ReinterpretI64: (from, to, instruction) = (.i64, .f64, Instruction.f64ReinterpretI64)
        case .i32TruncSatF32S: (from, to, instruction) = (.f32, .i32, Instruction.i32TruncSatF32S)
        case .i32TruncSatF32U: (from, to, instruction) = (.f32, .i32, Instruction.i32TruncSatF32U)
        case .i32TruncSatF64S: (from, to, instruction) = (.f64, .i32, Instruction.i32TruncSatF64S)
        case .i32TruncSatF64U: (from, to, instruction) = (.f64, .i32, Instruction.i32TruncSatF64U)
        case .i64TruncSatF32S: (from, to, instruction) = (.f32, .i64, Instruction.i64TruncSatF32S)
        case .i64TruncSatF32U: (from, to, instruction) = (.f32, .i64, Instruction.i64TruncSatF32U)
        case .i64TruncSatF64S: (from, to, instruction) = (.f64, .i64, Instruction.i64TruncSatF64S)
        case .i64TruncSatF64U: (from, to, instruction) = (.f64, .i64, Instruction.i64TruncSatF64U)
        }
        // No conversion has an accumulator form: see `floatAccUnaryOps` in the
        // VM spec for the measurement that removed them.
        try visitConversion(from, to, instruction)
    }

    mutating func visitMemoryInit(dataIndex: UInt32) throws(WasmKitError) -> Output {
        try self.validator.validateDataSegment(dataIndex)
        let addressType = try module.addressType(memoryIndex: 0)
        try pop3Emit((.i32, .i32, addressType)) { values, stack in
            let (size, sourceOffset, destOffset) = values
            return .memoryInit(
                Instruction.MemoryInitOperand(
                    segmentIndex: dataIndex,
                    destOffset: destOffset,
                    sourceOffset: sourceOffset,
                    size: size
                )
            )
        }
    }
    mutating func visitDataDrop(dataIndex: UInt32) throws(WasmKitError) -> Output {
        try self.validator.validateDataSegment(dataIndex)
        emit(.memoryDataDrop(Instruction.MemoryDataDropOperand(segmentIndex: dataIndex)))
    }
    mutating func visitMemoryCopy(dstMem: UInt32, srcMem: UInt32) throws(WasmKitError) -> Output {
        //     C.mems[0] = it limits
        // -----------------------------
        // C ⊦ memory.fill : [it i32 it] → []
        // https://github.com/WebAssembly/memory64/blob/main/proposals/memory64/Overview.md
        let addressType = try module.addressType(memoryIndex: 0)
        try pop3Emit((addressType, addressType, addressType)) { values, stack in
            let (size, sourceOffset, destOffset) = values
            return .memoryCopy(
                Instruction.MemoryCopyOperand(
                    destOffset: destOffset,
                    sourceOffset: sourceOffset,
                    size: LVReg(size)
                )
            )
        }
    }
    mutating func visitMemoryFill(memory: UInt32) throws(WasmKitError) -> Output {
        //     C.mems[0] = it limits
        // -----------------------------
        // C ⊦ memory.fill : [it i32 it] → []
        // https://github.com/WebAssembly/memory64/blob/main/proposals/memory64/Overview.md
        let addressType = try module.addressType(memoryIndex: 0)
        try pop3Emit((addressType, .i32, addressType)) { values, stack in
            let (size, value, destOffset) = values
            return .memoryFill(
                Instruction.MemoryFillOperand(
                    destOffset: destOffset,
                    value: value,
                    size: LVReg(size)
                )
            )
        }
    }
    mutating func visitTableInit(elemIndex: UInt32, table: UInt32) throws(WasmKitError) -> Output {
        try validator.validateTableInit(elemIndex: elemIndex, table: table)

        try pop3Emit((.i32, .i32, module.addressType(tableIndex: table))) { values, stack in
            let (size, sourceOffset, destOffset) = values
            return .tableInit(
                Instruction.TableInitOperand(
                    tableIndex: table,
                    segmentIndex: elemIndex,
                    destOffset: destOffset,
                    sourceOffset: sourceOffset,
                    size: size
                )
            )
        }
    }
    mutating func visitElemDrop(elemIndex: UInt32) throws(WasmKitError) -> Output {
        try self.module.validateElementSegment(elemIndex)
        emit(.tableElementDrop(Instruction.TableElementDropOperand(index: elemIndex)))
    }
    mutating func visitTableCopy(dstTable: UInt32, srcTable: UInt32) throws(WasmKitError) -> Output {
        //   C.tables[d] = iN limits t   C.tables[s] = iM limits t    K = min {N, M}
        // -----------------------------------------------------------------------------
        // C ⊦ table.copy d s : [iN iM iK] → []
        // https://github.com/WebAssembly/memory64/blob/main/proposals/memory64/Overview.md
        try validator.validateTableCopy(dest: dstTable, source: srcTable)
        let destIsMemory64 = try module.isMemory64(tableIndex: dstTable)
        let sourceIsMemory64 = try module.isMemory64(tableIndex: srcTable)
        let lengthIsMemory64 = destIsMemory64 && sourceIsMemory64
        try pop3Emit(
            (
                .address(isMemory64: lengthIsMemory64),
                .address(isMemory64: sourceIsMemory64),
                .address(isMemory64: destIsMemory64)
            )
        ) { values, stack in
            let (size, sourceOffset, destOffset) = values
            return .tableCopy(
                Instruction.TableCopyOperand(
                    sourceIndex: srcTable,
                    destIndex: dstTable,
                    destOffset: destOffset,
                    sourceOffset: sourceOffset,
                    size: size
                )
            )
        }
    }
    mutating func visitTableFill(table: UInt32) throws(WasmKitError) -> Output {
        let address = try module.addressType(tableIndex: table)
        let type = try module.tableType(table)
        try pop3Emit((address, .ref(type.elementType), address)) { values, stack in
            let (size, value, destOffset) = values
            return .tableFill(
                Instruction.TableFillOperand(
                    tableIndex: table,
                    destOffset: destOffset,
                    value: value,
                    size: size
                )
            )
        }
    }
    mutating func visitTableGet(table: UInt32) throws(WasmKitError) -> Output {
        let type = try module.tableType(table)
        try popPushEmit(
            module.addressType(tableIndex: table),
            .ref(type.elementType)
        ) { index, result in
            return .tableGet(
                Instruction.TableGetOperand(
                    index: index,
                    result: result,
                    tableIndex: table
                )
            )
        }
    }
    mutating func visitTableSet(table: UInt32) throws(WasmKitError) -> Output {
        let type = try module.tableType(table)
        try pop2Emit((.ref(type.elementType), module.addressType(tableIndex: table))) { values, stack in
            let (value, index) = values
            return .tableSet(
                Instruction.TableSetOperand(
                    index: index,
                    value: value,
                    tableIndex: table
                )
            )
        }
    }
    mutating func visitTableGrow(table: UInt32) throws(WasmKitError) -> Output {
        let address = try module.addressType(tableIndex: table)
        let type = try module.tableType(table)
        try pop2PushEmit((address, .ref(type.elementType)), address) { values, result in
            let (delta, value) = values
            return .tableGrow(
                Instruction.TableGrowOperand(
                    tableIndex: table,
                    result: result,
                    delta: delta,
                    value: value
                )
            )
        }
    }
    mutating func visitTableSize(table: UInt32) throws(WasmKitError) -> Output {
        pushEmit(try module.addressType(tableIndex: table)) { result in
            return .tableSize(Instruction.TableSizeOperand(tableIndex: table, result: LVReg(result)))
        }
    }

    // MARK: - Atomic Operations Translation

    private mutating func visitRmw(
        _ memarg: MemArg,
        _ type: ValueType,
        _ naturalAlignment: Int,
        _ instruction: @escaping (Instruction.RmwOperand) -> Instruction
    ) throws(WasmKitError) {
        let isMemory64 = try module.isMemory64(memoryIndex: 0)
        try validator.validateMemArg(memarg, naturalAlignment: naturalAlignment)
        let value = try popVRegOperand(type)
        let pointer = try popVRegOperand(.address(isMemory64: isMemory64))
        guard let value = value, let pointer = pointer else {
            throw WasmKitError("missing rmw operands")
        }
        let result = valueStack.push(type)
        let rmwOperand = Instruction.RmwOperand(
            offset: memarg.offset,
            pointer: pointer,
            value: value,
            result: result
        )
        emit(instruction(rmwOperand))
    }

    private mutating func visitRmw8(
        _ memarg: MemArg,
        _ resultType: ValueType,
        _ naturalAlignment: Int,
        _ instruction: @escaping (Instruction.RmwOperand) -> Instruction
    ) throws(WasmKitError) {
        let isMemory64 = try module.isMemory64(memoryIndex: 0)
        try validator.validateMemArg(memarg, naturalAlignment: naturalAlignment)
        let value = try popVRegOperand(resultType)
        let pointer = try popVRegOperand(.address(isMemory64: isMemory64))
        guard let value = value, let pointer = pointer else {
            throw WasmKitError("missing rmw operands")
        }
        let result = valueStack.push(resultType)
        let rmwOperand = Instruction.RmwOperand(
            offset: memarg.offset,
            pointer: pointer,
            value: value,
            result: result
        )
        emit(instruction(rmwOperand))
    }

    private mutating func visitRmw16(
        _ memarg: MemArg,
        _ resultType: ValueType,
        _ naturalAlignment: Int,
        _ instruction: @escaping (Instruction.RmwOperand) -> Instruction
    ) throws(WasmKitError) {
        let isMemory64 = try module.isMemory64(memoryIndex: 0)
        try validator.validateMemArg(memarg, naturalAlignment: naturalAlignment)
        let value = try popVRegOperand(resultType)
        let pointer = try popVRegOperand(.address(isMemory64: isMemory64))
        guard let value = value, let pointer = pointer else {
            throw WasmKitError("missing rmw operands")
        }
        let result = valueStack.push(resultType)
        let rmwOperand = Instruction.RmwOperand(
            offset: memarg.offset,
            pointer: pointer,
            value: value,
            result: result
        )
        emit(instruction(rmwOperand))
    }

    private mutating func visitRmw32(
        _ memarg: MemArg,
        _ resultType: ValueType,
        _ naturalAlignment: Int,
        _ instruction: @escaping (Instruction.RmwOperand) -> Instruction
    ) throws(WasmKitError) {
        let isMemory64 = try module.isMemory64(memoryIndex: 0)
        try validator.validateMemArg(memarg, naturalAlignment: naturalAlignment)
        let value = try popVRegOperand(resultType)
        let pointer = try popVRegOperand(.address(isMemory64: isMemory64))
        guard let value = value, let pointer = pointer else {
            throw WasmKitError("missing rmw operands")
        }
        let result = valueStack.push(resultType)
        let rmwOperand = Instruction.RmwOperand(
            offset: memarg.offset,
            pointer: pointer,
            value: value,
            result: result
        )
        emit(instruction(rmwOperand))
    }

    mutating func visitI32AtomicRmwAdd(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw(memarg, .i32, 4) { .i32AtomicRmwAdd($0) }
    }
    mutating func visitI64AtomicRmwAdd(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw(memarg, .i64, 8) { .i64AtomicRmwAdd($0) }
    }
    mutating func visitI32AtomicRmw8AddU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw8(memarg, .i32, 1) { .i32AtomicRmw8AddU($0) }
    }
    mutating func visitI32AtomicRmw16AddU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw16(memarg, .i32, 2) { .i32AtomicRmw16AddU($0) }
    }
    mutating func visitI64AtomicRmw8AddU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw8(memarg, .i64, 1) { .i64AtomicRmw8AddU($0) }
    }
    mutating func visitI64AtomicRmw16AddU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw16(memarg, .i64, 2) { .i64AtomicRmw16AddU($0) }
    }
    mutating func visitI64AtomicRmw32AddU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw32(memarg, .i64, 4) { .i64AtomicRmw32AddU($0) }
    }

    mutating func visitI32AtomicRmwSub(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw(memarg, .i32, 4) { .i32AtomicRmwSub($0) }
    }
    mutating func visitI64AtomicRmwSub(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw(memarg, .i64, 8) { .i64AtomicRmwSub($0) }
    }
    mutating func visitI32AtomicRmw8SubU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw8(memarg, .i32, 1) { .i32AtomicRmw8SubU($0) }
    }
    mutating func visitI32AtomicRmw16SubU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw16(memarg, .i32, 2) { .i32AtomicRmw16SubU($0) }
    }
    mutating func visitI64AtomicRmw8SubU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw8(memarg, .i64, 1) { .i64AtomicRmw8SubU($0) }
    }
    mutating func visitI64AtomicRmw16SubU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw16(memarg, .i64, 2) { .i64AtomicRmw16SubU($0) }
    }
    mutating func visitI64AtomicRmw32SubU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw32(memarg, .i64, 4) { .i64AtomicRmw32SubU($0) }
    }

    mutating func visitI32AtomicRmwAnd(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw(memarg, .i32, 4) { .i32AtomicRmwAnd($0) }
    }
    mutating func visitI64AtomicRmwAnd(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw(memarg, .i64, 8) { .i64AtomicRmwAnd($0) }
    }
    mutating func visitI32AtomicRmw8AndU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw8(memarg, .i32, 1) { .i32AtomicRmw8AndU($0) }
    }
    mutating func visitI32AtomicRmw16AndU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw16(memarg, .i32, 2) { .i32AtomicRmw16AndU($0) }
    }
    mutating func visitI64AtomicRmw8AndU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw8(memarg, .i64, 1) { .i64AtomicRmw8AndU($0) }
    }
    mutating func visitI64AtomicRmw16AndU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw16(memarg, .i64, 2) { .i64AtomicRmw16AndU($0) }
    }
    mutating func visitI64AtomicRmw32AndU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw32(memarg, .i64, 4) { .i64AtomicRmw32AndU($0) }
    }

    mutating func visitI32AtomicRmwOr(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw(memarg, .i32, 4) { .i32AtomicRmwOr($0) }
    }
    mutating func visitI64AtomicRmwOr(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw(memarg, .i64, 8) { .i64AtomicRmwOr($0) }
    }
    mutating func visitI32AtomicRmw8OrU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw8(memarg, .i32, 1) { .i32AtomicRmw8OrU($0) }
    }
    mutating func visitI32AtomicRmw16OrU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw16(memarg, .i32, 2) { .i32AtomicRmw16OrU($0) }
    }
    mutating func visitI64AtomicRmw8OrU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw8(memarg, .i64, 1) { .i64AtomicRmw8OrU($0) }
    }
    mutating func visitI64AtomicRmw16OrU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw16(memarg, .i64, 2) { .i64AtomicRmw16OrU($0) }
    }
    mutating func visitI64AtomicRmw32OrU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw32(memarg, .i64, 4) { .i64AtomicRmw32OrU($0) }
    }

    mutating func visitI32AtomicRmwXor(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw(memarg, .i32, 4) { .i32AtomicRmwXor($0) }
    }
    mutating func visitI64AtomicRmwXor(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw(memarg, .i64, 8) { .i64AtomicRmwXor($0) }
    }
    mutating func visitI32AtomicRmw8XorU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw8(memarg, .i32, 1) { .i32AtomicRmw8XorU($0) }
    }
    mutating func visitI32AtomicRmw16XorU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw16(memarg, .i32, 2) { .i32AtomicRmw16XorU($0) }
    }
    mutating func visitI64AtomicRmw8XorU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw8(memarg, .i64, 1) { .i64AtomicRmw8XorU($0) }
    }
    mutating func visitI64AtomicRmw16XorU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw16(memarg, .i64, 2) { .i64AtomicRmw16XorU($0) }
    }
    mutating func visitI64AtomicRmw32XorU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw32(memarg, .i64, 4) { .i64AtomicRmw32XorU($0) }
    }

    mutating func visitI32AtomicRmwXchg(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw(memarg, .i32, 4) { .i32AtomicRmwXchg($0) }
    }
    mutating func visitI64AtomicRmwXchg(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw(memarg, .i64, 8) { .i64AtomicRmwXchg($0) }
    }
    mutating func visitI32AtomicRmw8XchgU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw8(memarg, .i32, 1) { .i32AtomicRmw8XchgU($0) }
    }
    mutating func visitI32AtomicRmw16XchgU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw16(memarg, .i32, 2) { .i32AtomicRmw16XchgU($0) }
    }
    mutating func visitI64AtomicRmw8XchgU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw8(memarg, .i64, 1) { .i64AtomicRmw8XchgU($0) }
    }
    mutating func visitI64AtomicRmw16XchgU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw16(memarg, .i64, 2) { .i64AtomicRmw16XchgU($0) }
    }
    mutating func visitI64AtomicRmw32XchgU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitRmw32(memarg, .i64, 4) { .i64AtomicRmw32XchgU($0) }
    }

    private mutating func visitCmpxchg(
        _ memarg: MemArg,
        _ type: ValueType,
        _ naturalAlignment: Int,
        _ instruction: @escaping (Instruction.CmpxchgOperand) -> Instruction
    ) throws(WasmKitError) {
        let isMemory64 = try module.isMemory64(memoryIndex: 0)
        try validator.validateMemArg(memarg, naturalAlignment: naturalAlignment)
        let replacement = try popVRegOperand(type)
        let expected = try popVRegOperand(type)
        let pointer = try popVRegOperand(.address(isMemory64: isMemory64))
        guard let replacement = replacement, let expected = expected, let pointer = pointer else {
            throw WasmKitError("missing cmpxchg operands")
        }
        let result = valueStack.push(type)
        let cmpxchgOperand = Instruction.CmpxchgOperand(
            offset: memarg.offset,
            pointer: pointer,
            expected: expected,
            replacement: replacement,
            result: result
        )
        emit(instruction(cmpxchgOperand))
    }

    private mutating func visitCmpxchg8(
        _ memarg: MemArg,
        _ resultType: ValueType,
        _ naturalAlignment: Int,
        _ instruction: @escaping (Instruction.CmpxchgOperand) -> Instruction
    ) throws(WasmKitError) {
        let isMemory64 = try module.isMemory64(memoryIndex: 0)
        try validator.validateMemArg(memarg, naturalAlignment: naturalAlignment)
        let replacement = try popVRegOperand(resultType)
        let expected = try popVRegOperand(resultType)
        let pointer = try popVRegOperand(.address(isMemory64: isMemory64))
        guard let replacement = replacement, let expected = expected, let pointer = pointer else {
            throw WasmKitError("missing cmpxchg operands")
        }
        let result = valueStack.push(resultType)
        let cmpxchgOperand = Instruction.CmpxchgOperand(
            offset: memarg.offset,
            pointer: pointer,
            expected: expected,
            replacement: replacement,
            result: result
        )
        emit(instruction(cmpxchgOperand))
    }

    private mutating func visitCmpxchg16(
        _ memarg: MemArg,
        _ resultType: ValueType,
        _ naturalAlignment: Int,
        _ instruction: @escaping (Instruction.CmpxchgOperand) -> Instruction
    ) throws(WasmKitError) {
        let isMemory64 = try module.isMemory64(memoryIndex: 0)
        try validator.validateMemArg(memarg, naturalAlignment: naturalAlignment)
        let replacement = try popVRegOperand(resultType)
        let expected = try popVRegOperand(resultType)
        let pointer = try popVRegOperand(.address(isMemory64: isMemory64))
        guard let replacement = replacement, let expected = expected, let pointer = pointer else {
            throw WasmKitError("missing cmpxchg operands")
        }
        let result = valueStack.push(resultType)
        let cmpxchgOperand = Instruction.CmpxchgOperand(
            offset: memarg.offset,
            pointer: pointer,
            expected: expected,
            replacement: replacement,
            result: result
        )
        emit(instruction(cmpxchgOperand))
    }

    private mutating func visitCmpxchg32(
        _ memarg: MemArg,
        _ resultType: ValueType,
        _ naturalAlignment: Int,
        _ instruction: @escaping (Instruction.CmpxchgOperand) -> Instruction
    ) throws(WasmKitError) {
        let isMemory64 = try module.isMemory64(memoryIndex: 0)
        try validator.validateMemArg(memarg, naturalAlignment: naturalAlignment)
        let replacement = try popVRegOperand(resultType)
        let expected = try popVRegOperand(resultType)
        let pointer = try popVRegOperand(.address(isMemory64: isMemory64))
        guard let replacement = replacement, let expected = expected, let pointer = pointer else {
            throw WasmKitError("missing cmpxchg operands")
        }
        let result = valueStack.push(resultType)
        let cmpxchgOperand = Instruction.CmpxchgOperand(
            offset: memarg.offset,
            pointer: pointer,
            expected: expected,
            replacement: replacement,
            result: result
        )
        emit(instruction(cmpxchgOperand))
    }

    mutating func visitI32AtomicRmwCmpxchg(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitCmpxchg(memarg, .i32, 4) { .i32AtomicRmwCmpxchg($0) }
    }
    mutating func visitI64AtomicRmwCmpxchg(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitCmpxchg(memarg, .i64, 8) { .i64AtomicRmwCmpxchg($0) }
    }
    mutating func visitI32AtomicRmw8CmpxchgU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitCmpxchg8(memarg, .i32, 1) { .i32AtomicRmw8CmpxchgU($0) }
    }
    mutating func visitI32AtomicRmw16CmpxchgU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitCmpxchg16(memarg, .i32, 2) { .i32AtomicRmw16CmpxchgU($0) }
    }
    mutating func visitI64AtomicRmw8CmpxchgU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitCmpxchg8(memarg, .i64, 1) { .i64AtomicRmw8CmpxchgU($0) }
    }
    mutating func visitI64AtomicRmw16CmpxchgU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitCmpxchg16(memarg, .i64, 2) { .i64AtomicRmw16CmpxchgU($0) }
    }
    mutating func visitI64AtomicRmw32CmpxchgU(memarg: MemArg) throws(WasmKitError) -> Output {
        try visitCmpxchg32(memarg, .i64, 4) { .i64AtomicRmw32CmpxchgU($0) }
    }

    mutating func visitMemoryAtomicWait32(memarg: MemArg) throws(WasmKitError) -> Output {
        let isMemory64 = try module.isMemory64(memoryIndex: 0)
        try validator.validateMemArg(memarg, naturalAlignment: 4)
        let timeout = try popVRegOperand(.i64)
        let expected = try popVRegOperand(.i32)
        let pointer = try popVRegOperand(.address(isMemory64: isMemory64))
        guard let timeout = timeout, let expected = expected, let pointer = pointer else {
            throw WasmKitError("missing wait operands")
        }
        let result = valueStack.push(.i32)
        let waitOperand = Instruction.AtomicWaitOperand(
            offset: memarg.offset,
            pointer: pointer,
            expected: expected,
            timeout: timeout,
            result: result
        )
        emit(.memoryAtomicWait32(waitOperand))
    }

    mutating func visitMemoryAtomicWait64(memarg: MemArg) throws(WasmKitError) -> Output {
        let isMemory64 = try module.isMemory64(memoryIndex: 0)
        try validator.validateMemArg(memarg, naturalAlignment: 8)
        let timeout = try popVRegOperand(.i64)
        let expected = try popVRegOperand(.i64)
        let pointer = try popVRegOperand(.address(isMemory64: isMemory64))
        guard let timeout = timeout, let expected = expected, let pointer = pointer else {
            throw WasmKitError("missing wait operands")
        }
        let result = valueStack.push(.i32)
        let waitOperand = Instruction.AtomicWaitOperand(
            offset: memarg.offset,
            pointer: pointer,
            expected: expected,
            timeout: timeout,
            result: result
        )
        emit(.memoryAtomicWait64(waitOperand))
    }

    mutating func visitMemoryAtomicNotify(memarg: MemArg) throws(WasmKitError) -> Output {
        let isMemory64 = try module.isMemory64(memoryIndex: 0)
        try validator.validateMemArg(memarg, naturalAlignment: 4)
        let count = try popVRegOperand(.i32)
        let pointer = try popVRegOperand(.address(isMemory64: isMemory64))
        guard let count = count, let pointer = pointer else {
            throw WasmKitError("missing notify operands")
        }
        let result = valueStack.push(.i32)
        let notifyOperand = Instruction.AtomicNotifyOperand(
            offset: memarg.offset,
            pointer: pointer,
            count: count,
            result: result
        )
        emit(.memoryAtomicNotify(notifyOperand))
    }

    mutating func visitAtomicFence() throws(WasmKitError) -> Output {
        emit(.atomicFence)
    }
}

extension InstructionTranslator.MetaValue {
    fileprivate var concreteType: WasmTypes.ValueType? {
        switch self {
        case .some(let type): return type
        case .unknown: return nil
        }
    }
}

extension FunctionType {
    fileprivate init(blockType: WasmParser.BlockType, typeSection: [FunctionType]) throws(WasmKitError) {
        switch blockType {
        case .type(let valueType):
            self.init(parameters: [], results: [valueType])
        case .empty:
            self.init(parameters: [], results: [])
        case .funcType(let typeIndex):
            let typeIndex = Int(typeIndex)
            guard typeIndex < typeSection.count else {
                throw WasmKitError(message: .indexOutOfBounds("type", typeIndex, max: typeSection.count))
            }
            let funcType = typeSection[typeIndex]
            self.init(
                parameters: funcType.parameters,
                results: funcType.results
            )
        }
    }
}

extension ValueType {
    fileprivate static func address(isMemory64: Bool) -> ValueType {
        return isMemory64 ? .i64 : .i32
    }
}
