import WasmParser
import _CWasmKit

/// A register value that is pre-shifted to avoid runtime shift operation.
protocol ShiftedVReg {
    associatedtype Storage: FixedWidthInteger

    /// The value of the shifted register.
    /// Must be a multiple of `MemoryLayout<StackSlot>.size`.
    var value: Storage { get }
}

/// A register that is used to store a value in the stack.
///
/// The stored representation is the **byte** offset of the slot from `sp`
/// (`slotIndex * MemoryLayout<StackSlot>.size`), not the raw slot index, so a
/// handler can address a 32-bit operand with a plain `ldr w, [sp, reg]` instead
/// of `lsl #3` + `ldr`. ``LVReg`` and ``LLVReg`` use the same convention with a
/// wider storage.
///
/// Pre-shifting costs three bits of range: an `Int16` byte offset addresses
/// slots ``minSlotIndex``...``maxSlotIndex`` (-4096...4095). The translator
/// rejects a function whose frame does not fit (see
/// `InstructionTranslator.checkFrameFitsVRegRange`).
struct VReg: Equatable, Hashable, ShiftedVReg, CustomStringConvertible {
    /// The pre-shifted byte offset from `sp`. Always a multiple of
    /// `MemoryLayout<StackSlot>.size`.
    let value: Int16

    /// The size, in bytes, of a single stack slot.
    @inline(__always)
    static var slotSize: Int16 { Int16(MemoryLayout<StackSlot>.size) }

    /// The lowest slot index representable as a pre-shifted `Int16` byte offset.
    static var minSlotIndex: Int { Int(Int16.min) / Int(MemoryLayout<StackSlot>.size) }
    /// The highest slot index representable as a pre-shifted `Int16` byte offset.
    static var maxSlotIndex: Int { Int(Int16.max) / Int(MemoryLayout<StackSlot>.size) }

    /// Whether `slotIndex` can be represented without truncation.
    @inline(__always)
    static func canRepresent(slotIndex: Int) -> Bool {
        minSlotIndex <= slotIndex && slotIndex <= maxSlotIndex
    }

    /// Creates a register from a slot index relative to `sp`.
    ///
    /// - Note: Out-of-range indices wrap rather than trap. The translator
    ///   validates the whole frame extent once, before the instruction sequence
    ///   it built can be executed (`InstructionTranslator.checkFrameFitsVRegRange`), so a
    ///   function with an unrepresentable frame is rejected as a whole instead of
    ///   crashing part-way through translation.
    @inline(__always)
    init(slotIndex: Int) {
        self.value = Int16(truncatingIfNeeded: slotIndex) &* Self.slotSize
    }

    /// Creates a register from an already pre-shifted byte offset.
    @inline(__always)
    init(byteOffset: Int16) {
        self.value = byteOffset
    }

    /// The slot index this register addresses.
    @inline(__always)
    var slotIndex: Int16 { value / Self.slotSize }

    /// The byte offset from `sp` this register addresses.
    @inline(__always)
    var byteOffset: Int16 { value }

    /// The register of the slot right after this one, used by `v128` operands,
    /// which occupy two consecutive slots.
    @inline(__always)
    var nextSlot: VReg { VReg(byteOffset: value &+ Self.slotSize) }

    /// The register at slot index zero, i.e. `sp` itself.
    static let zero = VReg(byteOffset: 0)

    /// Slot-index arithmetic. Byte offsets scale linearly with slot indices, so
    /// these are the same operations on either representation.
    @inline(__always)
    static func + (lhs: VReg, rhs: VReg) -> VReg { VReg(byteOffset: lhs.value &+ rhs.value) }
    @inline(__always)
    static func - (lhs: VReg, rhs: VReg) -> VReg { VReg(byteOffset: lhs.value &- rhs.value) }
    @inline(__always)
    static func += (lhs: inout VReg, rhs: VReg) { lhs = lhs + rhs }
    @inline(__always)
    static prefix func - (operand: VReg) -> VReg { VReg(byteOffset: 0 &- operand.value) }

    var description: String { "\(slotIndex)" }
}

/// A larger (32-bit) version of `VReg`
/// Used to utilize halfword loads instructions.
struct LVReg: Equatable, ShiftedVReg, CustomStringConvertible {
    let value: Int32

    init(_ reg: VReg) {
        // `VReg` is already pre-shifted; just widen it.
        self.value = Int32(reg.byteOffset)
    }

    init(storage: Int32) {
        self.value = storage
    }

    /// The register at slot index zero, i.e. `sp` itself.
    static let zero = LVReg(storage: 0)

    var description: String {
        "\(value / Int32(MemoryLayout<StackSlot>.size))"
    }
}

/// A larger (64-bit) version of `VReg`
/// Used to utilize word loads instructions.
struct LLVReg: Equatable, ShiftedVReg, CustomStringConvertible {
    let value: Int64

    init(_ reg: VReg) {
        // `VReg` is already pre-shifted; just widen it.
        self.value = Int64(reg.byteOffset)
    }

    init(storage: Int64) {
        self.value = storage
    }

    /// The register at slot index zero, i.e. `sp` itself.
    static let zero = LLVReg(storage: 0)

    var description: String {
        "\(value / Int64(MemoryLayout<StackSlot>.size))"
    }
}

/// The target of a pc-relative branch, stored as a **byte** delta.
///
/// The anchor is the branching instruction's *first immediate slot*, i.e. the
/// value `pc` has on entry to the handler, before the immediate is consumed.
/// Two things follow from that choice, and together they are issue 026:
///
/// 1. The delta is already scaled by ``MemoryLayout/size`` of a ``CodeSlot``,
///    so the handler adds it straight to `pc` (`add x1, x1, x9`) instead of
///    `add x8, x8, x9, lsl #3`. Per the Apple guide's A.1 an `add` with a
///    shifted register operand occupies the ALU for two cycles (depipelined),
///    and it sat on the interpreter's most latency-critical chain -- the
///    `ldrsw` -> `add` -> `ldr` -> `br` that dispatches every taken branch.
/// 2. The anchor being the value `pc` already holds means the target is one
///    `add` away and the new `pc` folds into the dispatch load's write-back
///    (`ldr x4, [x1], #0x8`). Anchoring at the *end* of the immediate instead
///    costs one extra instruction, because the constant immediate size can
///    then no longer be folded into both the load and the `pc` update.
///
/// Range: an `Int32` *byte* delta reaches +-2 GiB of instruction sequence, i.e.
/// +-268 M code slots, where the slot-counting encoding it replaces reached
/// +-2 G slots. Nothing comes close -- the largest function in the benchmark
/// suite is a few thousand slots -- but the conversion wraps rather than traps,
/// so ``InstructionTranslator`` rejects a function whose sequence exceeds
/// ``maxIseqSlotCount``, the same way it rejects a frame that does not fit
/// ``VReg``.
struct BrOffset: Equatable, CustomStringConvertible {
    /// The pre-scaled byte delta from the branching instruction's first
    /// immediate slot. Always a multiple of `MemoryLayout<CodeSlot>.size`.
    let value: Int32

    /// The size, in bytes, of a single code slot.
    @inline(__always)
    static var slotSize: Int32 { Int32(MemoryLayout<CodeSlot>.size) }

    /// The largest number of code slots one instruction sequence may hold and
    /// still be addressable by every branch inside it.
    static var maxIseqSlotCount: Int { Int(Int32.max) / Int(slotSize) }

    /// Creates an offset from an already pre-scaled byte delta.
    @inline(__always)
    init(storage: Int32) {
        self.value = storage
    }

    /// Creates an offset from a slot delta, i.e. `target - immediateStart`
    /// counted in code slots.
    ///
    /// - Note: Out-of-range deltas wrap rather than trap, exactly like
    ///   ``VReg/init(slotIndex:)``: the translator validates the whole sequence
    ///   length once (``InstructionTranslator/checkIseqFitsBrOffsetRange``), so a
    ///   function that cannot be encoded is rejected as a whole rather than
    ///   crashing part-way through translation.
    @inline(__always)
    init(slotDelta: Int) {
        self.value = Int32(truncatingIfNeeded: slotDelta) &* Self.slotSize
    }

    /// The slot delta this offset encodes, for display and for the debugger's
    /// iseq mapping.
    @inline(__always)
    var slotDelta: Int32 { value / Self.slotSize }

    static let zero = BrOffset(storage: 0)

    var description: String { "\(slotDelta)" }
}

// MARK: - Immediate load/emit support

/// A protocol that represents an immediate associated with an instruction.
protocol InstructionImmediate {
    /// The number of code slots this immediate occupies.
    ///
    /// A compile-time constant, so that a handler can recover the address of
    /// its own first immediate slot from the `pc` the dispatch trampoline hands
    /// it (which is already past the immediate) without any runtime arithmetic
    /// surviving: `pc - slotCount` folds back into the entry `pc`. See
    /// ``BranchImmediate/branch(from:)``.
    static var slotCount: Int { get }

    /// Loads an immediate from the instruction sequence.
    ///
    /// - Parameter pc: The program counter to read from.
    /// - Returns: The loaded immediate.
    static func load(from pc: inout Pc) -> Self

    /// Emits the layout of the immediate to be emitted.
    ///
    /// - Parameter emitSlot: The closure to schedule a slot emission.
    ///             This closure receives a builder closure that builds the slot.
    ///
    /// - Note: This method is intended to work at meta-level to allow
    ///         knowing the size of slots without actual immediate values.
    static func emit(to emitSlot: ((Self) -> CodeSlot) -> Void)
}

extension InstructionImmediate {
    /// Loads an immediate by reading each of its code slots as a single 64-bit
    /// word, for handlers that read the next handler pointer right after the
    /// immediate: the last slot's load then pairs with it into one `ldp`.
    ///
    /// The generated immediate types override this with the shift-based decoding;
    /// this default covers the hand-written conformances, whose immediate already
    /// is a whole code slot.
    @inline(__always) static func loadWords(from pc: inout Pc) -> Self {
        load(from: &pc)
    }

    /// Emits the immediate value
    ///
    /// - Parameter emitSlot: The closure to emit a slot.
    func emit(to emitSlot: (CodeSlot) -> Void) {
        Self.emit { buildCodeSlot in
            emitSlot(buildCodeSlot(self))
        }
    }
}

/// An immediate that carries exactly one pc-relative branch target.
///
/// Everything the branch family shares lives here: the offset's anchor, and the
/// single `add` that resolves it.
protocol BranchImmediate: InstructionImmediate {
    var offset: BrOffset { get }
}

extension InstructionImmediate {
    /// Resolves a pre-scaled branch offset belonging to *this* immediate
    /// against `pc`, giving the head slot of the instruction to run next.
    ///
    /// `pc` is what the dispatch trampoline hands the handler, i.e. already
    /// advanced past this immediate; subtracting the constant ``slotCount``
    /// recovers the anchor ``BrOffset`` was measured from, which is the
    /// register the handler was entered with, so nothing is actually computed
    /// and the whole resolution is one `add`.
    ///
    /// A *head slot* is returned rather than a `(pc, handler)` pair on purpose;
    /// see `VMGen.Instruction.dispatchesToBranchTarget` for what that buys.
    @inline(__always)
    static func branchTarget(_ offset: BrOffset, from pc: Pc) -> Pc {
        let anchor = UnsafeMutableRawPointer(pc.advanced(by: -Self.slotCount))
        let target = anchor.advanced(by: Int(offset.value))
        // The barrier costs nothing and buys the conditional branch: without it
        // both arms of a `br_if*` are cheap pointer arithmetic and LLVM
        // if-converts them into a `select`, leaving a data-dependent indirect
        // dispatch. See `wasmkit_opaque_pointer`.
        return wasmkit_opaque_pointer(target).assumingMemoryBound(to: CodeSlot.self)
    }
}

extension BranchImmediate {
    /// The head slot this branch goes to. See ``InstructionImmediate/branchTarget(_:from:)``.
    @inline(__always)
    func branch(from pc: Pc) -> Pc {
        Self.branchTarget(self.offset, from: pc)
    }
}

/// `br`'s whole immediate is its offset.
extension BrOffset: InstructionImmediate, BranchImmediate {
    static var slotCount: Int { 1 }

    var offset: BrOffset { self }

    static func load(from pc: inout Pc) -> Self {
        // NOTE: See `Int32.load` for why the field is read at its own width
        // rather than as a 64-bit slot narrowed afterwards.
        Self(storage: Int32.load(from: &pc))
    }
    static func emit(to emitSlot: ((Self) -> CodeSlot) -> Void) {
        emitSlot { CodeSlot(UInt32(bitPattern: $0.value)) }
    }
}

extension UInt32: InstructionImmediate {
    static var slotCount: Int { 1 }

    static func load(from pc: inout Pc) -> Self {
        // NOTE: `truncatingIfNeeded`, not the trapping `UInt32(_:)`. `emit`
        // below writes the slot from a zero-extended `UInt32`, so the upper
        // half is always zero and the range check was dead -- but the compiler
        // cannot see that, so it emitted an `lsr`/`cbnz`/`brk` sequence in
        // every handler taking a bare `UInt32`/`Int32` immediate (`br`).
        UInt32(truncatingIfNeeded: pc.read(UInt64.self))
    }
    static func emit(to emitSlot: ((Self) -> CodeSlot) -> Void) {
        emitSlot { CodeSlot($0) }
    }
}

extension Int32: InstructionImmediate {
    static var slotCount: Int { 1 }

    static func load(from pc: inout Pc) -> Self {
        // NOTE: See `UInt32.load` for why this must not be the trapping
        // initialiser. On a little-endian host the value is read straight out
        // of the low half of the slot, which is one `ldrsw` -- LLVM does not
        // narrow the 64-bit load by itself, and `br` (the only user) then
        // spends an extra `lsl`/`asr` pair sign-extending it.
        #if _endian(little)
        let value = pc.withMemoryRebound(to: Int32.self, capacity: 1) { $0.pointee }
        pc += 1
        return value
        #else
        return Int32(bitPattern: UInt32(truncatingIfNeeded: pc.read(UInt64.self)))
        #endif
    }
    static func emit(to emitSlot: ((Self) -> CodeSlot) -> Void) {
        emitSlot { CodeSlot(UInt32(bitPattern: $0)) }
    }
}

// MARK: - Immediate type extensions

extension Instruction.RefNullOperand {
    init(result: VReg, type: AbstractHeapType) {
        self.init(result: result, rawType: type.rawValue)  // need to figure out rawType here
    }

    var type: AbstractHeapType {
        AbstractHeapType(rawValue: rawType).unsafelyUnwrapped
    }
}

extension Instruction.GlobalAndVRegOperand {
    init(reg: LLVReg, global: InternalGlobal) {
        self.init(reg: reg, rawGlobal: UInt64(UInt(bitPattern: global.bitPattern)))
    }
    var global: InternalGlobal {
        InternalGlobal(bitPattern: UInt(rawGlobal)).unsafelyUnwrapped
    }
    /// The second slot of a `v128` operand, which occupies two stack slots.
    var regHi: LLVReg {
        LLVReg(storage: reg.value &+ Int64(MemoryLayout<StackSlot>.size))
    }
}

extension Instruction.GlobalOperand {
    init(global: InternalGlobal) {
        self.init(rawGlobal: UInt64(UInt(bitPattern: global.bitPattern)))
    }
    var global: InternalGlobal {
        InternalGlobal(bitPattern: UInt(rawGlobal)).unsafelyUnwrapped
    }
}

// The generated branch immediates all carry exactly one `offset` field, so the
// conformance is empty; what it buys is `branch(from:)`, the single place the
// whole family resolves a target (issue 026).
extension Instruction.BrIfOperand: BranchImmediate {}
extension Instruction.BrIfCmpOperand: BranchImmediate {}
extension Instruction.BrIfCmpImmOperand: BranchImmediate {}
extension Instruction.BrIfAccOperand: BranchImmediate {}
extension Instruction.BrIfAccCmpOperand: BranchImmediate {}
extension Instruction.BrIfAccCmpImmOperand: BranchImmediate {}
extension Instruction.BrIfCopyOperand: BranchImmediate {}
extension Instruction.BrCopyOperand: BranchImmediate {}

extension Instruction.BrTableOperand {
    /// One `br_table` target: the same pre-scaled byte delta every other
    /// branch stores (issue 026), anchored at ``brTable``'s own first immediate
    /// slot so the handler resolves it with the same single `add`.
    struct Entry {
        var offset: BrOffset
    }

    init(baseAddress: UnsafePointer<Entry>, count: UInt16, index: VReg) {
        precondition(count > 0, "a br_table always has at least its default target")
        self.init(index: index, lastIndex: count &- 1, rawBaseAddress: UInt64(UInt(bitPattern: baseAddress)))
    }

    /// The number of entries in the table. Stored as ``lastIndex`` so that the
    /// handler's clamp is a bare `cmp`/`csel`; see ``Execution/brTable``.
    var count: UInt16 { lastIndex &+ 1 }

    var baseAddress: UnsafePointer<Entry> {
        UnsafePointer(bitPattern: UInt(rawBaseAddress)).unsafelyUnwrapped
    }
}

/// An entry in the catch table for a `try_table` block.
///
/// A Wasm `try_table` instruction declares inline catch clauses (`catch`, `catch_ref`,
/// `catch_all`, `catch_all_ref`). During translation, the translator compiles these clauses
/// into an array of `CatchTableEntry` values — the "catch table" — which is the runtime
/// representation used for exception dispatch.
///
/// The pipeline:
/// 1. **Parse**: `try_table` is decoded into a `TryCatch` with an array of `CatchClause` values.
/// 2. **Translate** (`visitTryTable`): Allocates a `CatchTableEntry` array, resolves tags to
///    `InternalTag` handles, computes `payloadRegBase`, and schedules `pcOffset` fixups for
///    when target labels are pinned. Catch clause label depths are resolved relative to the
///    *enclosing* scope (the `try_table`'s own label is not yet in scope), so clauses are
///    processed before pushing the `try_table` control frame.
/// 3. **Execute**: The `catchHandlers` instruction registers entries as `ExceptionHandler`
///    values on a handler stack. On `throw`, `handleException` walks the stack top-down to
///    find a matching handler (by tag identity, or `catch_all`), unwinds `sp`, writes the
///    exception payload into the target registers, and jumps to the handler `pc`.
///    `catchHandlersEnd` pops handlers when control exits the `try_table` normally or via branch.
struct CatchTableEntry {
    /// The tag to match, as a raw `InternalTag` bit pattern. `0` for `catch_all`/`catch_all_ref`.
    var rawTag: UInt64
    /// Non-zero if this is a `catch_all` or `catch_all_ref` clause.
    var isCatchAll: UInt8
    /// Non-zero if this is a `catch_ref` or `catch_all_ref` clause (pushes `exnref`).
    var isRef: UInt8
    /// `pc` offset from the `catchHandlers` instruction to the handler's target.
    var pcOffset: Int32
    /// Register offset where payload values should be written (relative to `sp`).
    var payloadRegBase: VReg

    init(tag: InternalTag?, isRef: Bool, pcOffset: Int32, payloadRegBase: VReg) {
        self.rawTag = tag.map { UInt64(UInt(bitPattern: $0.bitPattern)) } ?? 0
        self.isCatchAll = tag == nil ? 1 : 0
        self.isRef = isRef ? 1 : 0
        self.pcOffset = pcOffset
        self.payloadRegBase = payloadRegBase
    }

    var tag: InternalTag? {
        isCatchAll != 0 ? nil : InternalTag(bitPattern: UInt(rawTag))
    }
}

extension Instruction.CatchHandlersOperand {
    init(baseAddress: UnsafePointer<CatchTableEntry>, count: UInt16) {
        self.init(rawBaseAddress: UInt64(UInt(bitPattern: baseAddress)), count: count)
    }

    var baseAddress: UnsafePointer<CatchTableEntry> {
        UnsafePointer(bitPattern: UInt(rawBaseAddress)).unsafelyUnwrapped
    }
}

extension Instruction.CallOperand {
    init(callee: InternalFunction, spAddend: VReg) {
        self.init(rawCallee: UInt64(UInt(bitPattern: callee.bitPattern)), spAddend: spAddend)
    }

    var callee: InternalFunction {
        InternalFunction(bitPattern: Int(bitPattern: UInt(rawCallee)))
    }
}

extension Instruction.CallIndirectOperand {

    init(
        table: InternalTable, callerInstance: InternalInstance, type: InternedFuncType,
        index: VReg, spAddend: VReg, slowHandler: CodeSlot
    ) {
        self.init(
            rawTable: UInt64(UInt(bitPattern: table.bitPattern)),
            rawCallerInstance: UInt64(UInt(bitPattern: callerInstance.bitPattern)),
            rawType: type.id, index: index, spAddend: spAddend,
            rawSlowHandler: slowHandler
        )
    }

    var table: InternalTable {
        InternalTable(bitPattern: UInt(rawTable)).unsafelyUnwrapped
    }

    var callerInstance: InternalInstance {
        InternalInstance(bitPattern: UInt(rawCallerInstance)).unsafelyUnwrapped
    }

    var type: InternedFuncType {
        InternedFuncType(id: rawType)
    }
}

extension Instruction.ReturnCallOperand {
    init(callee: InternalFunction) {
        self.init(rawCallee: UInt64(UInt(bitPattern: callee.bitPattern)))
    }

    var callee: InternalFunction {
        InternalFunction(bitPattern: Int(bitPattern: UInt(rawCallee)))
    }
}

extension Instruction.ReturnCallIndirectOperand {

    init(table: InternalTable, callerInstance: InternalInstance, type: InternedFuncType, index: VReg) {
        self.init(
            rawTable: UInt64(UInt(bitPattern: table.bitPattern)),
            rawCallerInstance: UInt64(UInt(bitPattern: callerInstance.bitPattern)),
            rawType: type.id, index: index
        )
    }

    var table: InternalTable {
        InternalTable(bitPattern: UInt(rawTable)).unsafelyUnwrapped
    }

    var callerInstance: InternalInstance {
        InternalInstance(bitPattern: UInt(rawCallerInstance)).unsafelyUnwrapped
    }

    var type: InternedFuncType {
        InternedFuncType(id: rawType)
    }
}

extension Instruction {
    typealias BrOperand = BrOffset
    typealias OnEnterOperand = FunctionIndex
    typealias OnExitOperand = FunctionIndex
}

extension RawUnsignedInteger {
    init(_ slot: CodeSlot, shiftWidth: Int) {
        let mask = CodeSlot(Self.max)
        let bitPattern = (slot >> shiftWidth) & mask
        self = Self(bitPattern)
    }

    func bits(shiftWidth: Int) -> CodeSlot {
        CodeSlot(self) << shiftWidth
    }
}

extension RawSignedInteger {
    init(_ slot: CodeSlot, shiftWidth: Int) {
        self.init(bitPattern: Unsigned(slot, shiftWidth: shiftWidth))
    }

    func bits(shiftWidth: Int) -> CodeSlot {
        Unsigned(bitPattern: self).bits(shiftWidth: shiftWidth)
    }
}

extension UntypedValue {
    init(_ slot: CodeSlot, shiftWidth: Int) {
        self.init(storage: slot)
    }

    func bits(shiftWidth: Int) -> CodeSlot { storage }
}

/// The type of an opcode identifier.
typealias OpcodeID = UInt64

extension Instruction {
    func headSlot(threadingModel: EngineConfiguration.ThreadingModel) -> CodeSlot {
        switch threadingModel {
        case .direct:
            return CodeSlot(handler)
        case .token:
            return opcodeID
        }
    }
}

// MARK: - Instruction printing support

#if Disassembler
    extension InstructionSequence {
        func write<Target>(to target: inout Target, context: inout InstructionPrintingContext) where Target: TextOutputStream {
            var hexOffsetWidth = String(instructions.count - 1, radix: 16).count
            hexOffsetWidth = (hexOffsetWidth + 1) & ~1

            guard let cursorStart = instructions.baseAddress else { return }
            let cursorEnd = cursorStart.advanced(by: instructions.count)

            var cursor = cursorStart
            while cursor < cursorEnd {
                let index = cursor - cursorStart
                var hexOffset = String(index, radix: 16)
                while hexOffset.count < hexOffsetWidth {
                    hexOffset = "0" + hexOffset
                }
                target.write("0x\(hexOffset): ")
                let instruction = Instruction.load(from: &cursor)
                context.print(
                    instruction: instruction,
                    headOffset: index,
                    to: &target
                )
                target.write("\n")
            }
        }
    }

    struct InstructionPrintingContext {
        let shouldColor: Bool
        let function: Function
        var nameRegistry: NameRegistry

        func reg<R: FixedWidthInteger>(_ reg: R) -> String {
            let adjusted = R(FrameHeaderLayout.size(of: function.type)) + reg
            if shouldColor {
                let regColor = adjusted < 15 ? "\u{001B}[3\(adjusted + 1)m" : ""
                return "\(regColor)reg:\(reg)\u{001B}[0m"
            } else {
                return "reg:\(reg)"
            }
        }
        func reg<R: ShiftedVReg>(_ x: R) -> String { reg(Int(x.value) / MemoryLayout<StackSlot>.size) }

        func offset(_ offset: UInt64) -> String {
            "offset: \(offset)"
        }

        /// Renders a branch target in *slots*, the unit the reader of a dump
        /// thinks in, out of the pre-scaled byte delta the instruction stores
        /// (issue 026).
        ///
        /// `headOffset` is the sequence offset of the branching instruction's
        /// own head slot -- the one this line is labelled with -- so the printed
        /// delta is relative to the instruction, while ``BrOffset`` is stored
        /// relative to the slot after it.
        func branchTarget(_ headOffset: Int, _ offset: BrOffset) -> String {
            let iseqOffset = headOffset + 1 + Int(offset.slotDelta)
            let slots = iseqOffset - headOffset
            return "\(slots > 0 ? "+" : "")\(slots) ; 0x\(String(iseqOffset, radix: 16))"
        }

        mutating func callee(_ callee: InternalFunction) -> String {
            return "'" + nameRegistry.symbolicate(callee) + "'"
        }

        func hex<T: BinaryInteger>(_ value: T) -> String {
            let hex = String(value, radix: 16)
            return "0x\(String(repeating: "0", count: 16 - hex.count) + hex)"
        }

        func global(_ global: InternalGlobal) -> String {
            "global:\(hex(global.bitPattern))"
        }

        func value(_ value: UntypedValue) -> String {
            "untyped:\(hex(value.storage))"
        }

        /// - Parameter headOffset: The sequence offset, in code slots, of the
        ///   instruction's own head slot.
        mutating func print<Target>(
            instruction: Instruction,
            headOffset: Int,
            to target: inout Target
        ) where Target: TextOutputStream {
            func binop(_ name: String, _ op: Instruction.BinaryOperand) {
                target.write("\(reg(op.result)) = \(name) \(reg(op.lhs)), \(reg(op.rhs))")
            }
            func unop(_ name: String, _ op: Instruction.UnaryOperand) {
                target.write("\(reg(op.result)) = \(name) \(reg(op.input))")
            }
            func load(_ name: String, _ op: Instruction.LoadOperand) {
                target.write("\(reg(op.result)) = \(name) \(reg(op.pointer)), \(offset(op.offset))")
            }
            func store(_ name: String, _ op: Instruction.StoreOperand) {
                target.write("\(name) \(reg(op.pointer)) + \(offset(op.offset)), \(reg(op.value))")
            }
            func loadNarrow(_ name: String, _ op: Instruction.LoadOperandNarrow) {
                target.write("\(reg(op.result)) = \(name) \(reg(op.pointer)), \(offset(UInt64(op.offset)))")
            }
            func storeNarrow(_ name: String, _ op: Instruction.StoreOperandNarrow) {
                target.write("\(name) \(reg(op.pointer)) + \(offset(UInt64(op.offset))), \(reg(op.value))")
            }
            func binBin(_ name: String, _ op: Instruction.BinBinOperand) {
                target.write("\(reg(op.result)) = \(name) \(reg(op.x)), \(reg(op.y)), \(reg(op.z))")
            }
            /// `result = z <op2> (x <op1> y)`: the intermediate is the *right*
            /// operand of the second operation, so the operands are printed in
            /// the order the arithmetic reads.
            func binBinRev(_ name: String, _ op: Instruction.BinBinOperand) {
                target.write("\(reg(op.result)) = \(name) \(reg(op.z)), (\(reg(op.x)), \(reg(op.y)))")
            }
            func brIfCmp(_ name: String, _ op: Instruction.BrIfCmpOperand) {
                target.write("br_if.\(name) \(reg(op.lhs)), \(reg(op.rhs)), \(branchTarget(headOffset, op.offset))")
            }
            /// `acc = <name> x, y`: the accumulator-producing form.
            func accToAccImm(_ name: String, _ op: Instruction.AccBinaryImmOperand) {
                target.write("acc = \(name) \(reg(op.lhs)), imm:\(op.imm)")
            }
            func accToAcc(_ name: String, _ op: Instruction.AccBinaryOperand) {
                target.write("acc = \(name) \(reg(op.lhs)), \(reg(op.rhs))")
            }
            /// `result = <name> acc, y`: the accumulator-consuming form.
            func accFromAcc(_ name: String, _ op: Instruction.AccUnaryOperand) {
                target.write("\(reg(op.result)) = \(name) acc, \(reg(op.operand))")
            }
            /// `acc = <name> acc, y`: the chaining form.
            func accInAcc(_ name: String, _ op: Instruction.AccOperand) {
                target.write("acc = \(name) acc, \(reg(op.operand))")
            }
            /// `result = acc = <name> acc, y`: the chaining form that also
            /// writes a frame slot (the loop-carried accumulator).
            func accFromAccToAcc(_ name: String, _ op: Instruction.AccUnaryOperand) {
                target.write("\(reg(op.result)) = acc = \(name) acc, \(reg(op.operand))")
            }
            func brIfAccCmp(_ name: String, _ op: Instruction.BrIfAccCmpOperand) {
                target.write("br_if.\(name) acc, \(reg(op.rhs)), \(branchTarget(headOffset, op.offset))")
            }
            /// `acc = <name> reg, offset`: a load whose result stays in the accumulator.
            func loadToAcc(_ name: String, _ op: Instruction.AccMemoryPointerOperand) {
                target.write("acc = \(name) \(reg(op.pointer)), \(offset(UInt64(op.offset)))")
            }
            /// `result = <name> acc, offset`: a load whose guest address is the accumulator.
            func loadFromAcc(_ name: String, _ op: Instruction.AccMemoryResultOperand) {
                target.write("\(reg(op.result)) = \(name) acc, \(offset(UInt64(op.offset)))")
            }
            /// `acc = <name> acc, offset`: a pointer-chase link.
            func loadInAcc(_ name: String, _ op: Instruction.AccMemoryOffsetOperand) {
                target.write("acc = \(name) acc, \(offset(UInt64(op.offset)))")
            }
            /// `<name> reg + offset, acc`: a store whose value is the accumulator.
            func storeFromAcc(_ name: String, _ op: Instruction.AccMemoryPointerOperand) {
                target.write("\(name) \(reg(op.pointer)) + \(offset(UInt64(op.offset))), acc")
            }
            /// `<name> acc + offset, reg`: a store whose guest address is the accumulator.
            func storeAddrFromAcc(_ name: String, _ op: Instruction.AccMemoryValueOperand) {
                target.write("\(name) acc + \(offset(UInt64(op.offset))), \(reg(op.value))")
            }
            /// `result = <name> y, facc`: an accumulator-consuming form whose
            /// accumulated operand is on the *right* (issue 012 stage 2).
            func accFromAccRev(_ name: String, _ op: Instruction.AccUnaryOperand) {
                target.write("\(reg(op.result)) = \(name) \(reg(op.operand)), facc")
            }
            /// `facc = <name> y, facc`: the reversed chaining form.
            func accInAccRev(_ name: String, _ op: Instruction.AccOperand) {
                target.write("facc = \(name) \(reg(op.operand)), facc")
            }
            /// `facc = <name> x, y, z`: a two-operation superinstruction whose
            /// result stays in the float accumulator.
            func accBinBin(_ name: String, _ op: Instruction.AccBinBinOperand) {
                target.write("facc = \(name) \(reg(op.x)), \(reg(op.y)), \(reg(op.z))")
            }
            /// `facc = <name> operand`: a unary operation producing into the
            /// float accumulator.
            func accUnaryToAcc(_ name: String, _ op: Instruction.AccOperand) {
                target.write("facc = \(name) \(reg(op.operand))")
            }
            func binopImm(_ name: String, _ op: Instruction.BinaryImmOperand) {
                target.write("\(reg(op.result)) = \(name) \(reg(op.lhs)), imm:\(op.imm)")
            }
            func brIfCmpImm(_ name: String, _ op: Instruction.BrIfCmpImmOperand) {
                target.write("br_if.\(name) \(reg(op.lhs)), imm:\(op.imm), \(branchTarget(headOffset, op.offset))")
            }
            // Issue 031: the "slot and accumulator" results, and the
            // consumers that read `ireg` against an immediate.
            func accAndSlot(_ name: String, _ op: Instruction.BinaryOperand) {
                target.write("\(reg(op.result)) = acc = \(name) \(reg(op.lhs)), \(reg(op.rhs))")
            }
            func accAndSlotImm(_ name: String, _ op: Instruction.BinaryImmOperand) {
                target.write("\(reg(op.result)) = acc = \(name) \(reg(op.lhs)), imm:\(op.imm)")
            }
            func loadToAccAndSlot(_ name: String, _ op: Instruction.LoadOperandNarrow) {
                target.write("\(reg(op.result)) = acc = \(name) \(reg(op.pointer)), \(offset(UInt64(op.offset)))")
            }
            func brIfAccCmpImm(_ name: String, _ op: Instruction.BrIfAccCmpImmOperand) {
                target.write("br_if.\(name) acc, imm:\(op.imm), \(branchTarget(headOffset, op.offset))")
            }
            func loadWithCopy(_ name: String, _ op: Instruction.LoadOperandNarrowWithCopy) {
                target.write(
                    "\(reg(op.copyDest)) = copy \(reg(op.pointer)) ; \(reg(op.result)) = \(name) \(reg(op.pointer)), \(offset(UInt64(op.offset)))"
                )
            }
            func selectCmp(_ name: String, _ op: Instruction.SelectCmpOperand) {
                target.write(
                    "\(reg(op.result)) = select.\(name) \(reg(op.lhs)), \(reg(op.rhs)) ? \(reg(op.onTrue)) : \(reg(op.onFalse))"
                )
            }
            func selectCmpImm(_ name: String, _ op: Instruction.SelectCmpImmOperand) {
                target.write(
                    "\(reg(op.result)) = select.\(name) \(reg(op.lhs)), imm:\(op.imm) ? \(reg(op.onTrue)) : \(reg(op.onFalse))"
                )
            }
            switch instruction {
            case .unreachable:
                target.write("unreachable")
            case .nop:
                target.write("nop")
            case .copyStack(let op):
                target.write("\(reg(op.dest)) = copy \(reg(op.source))")
            case .globalGet(let op):
                target.write("\(reg(op.reg)) = global.get \(global(op.global))")
            case .globalSet(let op):
                target.write("global.set \(global(op.global)), \(reg(op.reg))")
            case .globalGetV128(let op):
                target.write("\(reg(op.reg)) = global.get.v128 \(global(op.global))")
            case .globalSetV128(let op):
                target.write("global.set.v128 \(global(op.global)), \(reg(op.reg))")
            case .const32(let op):
                target.write("\(reg(op.result)) = \(hex(op.value))")
            case .v128Const(let op):
                target.write("\(reg(op.result)) = v128.const lo:\(hex(op.lo)) hi:\(hex(op.hi))")
            case .call(let op):
                target.write("call \(callee(op.callee)), sp: +\(op.spAddend)")
            case .callIndirect(let op):
                target.write("call_indirect \(reg(op.index)), table:\(hex(UInt32(truncatingIfNeeded: op.rawTable))), (func_ty id:\(op.type.id)), sp: +\(op.spAddend)")
            case .compilingCall(let op):
                target.write("compiling_call \(callee(op.callee)), sp: +\(op.spAddend)")
            case .returnCall(let op):
                target.write("return_call \(callee(op.callee))")
            case .i32Load(let op): load("i32.load", op)
            case .i64Load(let op): load("i64.load", op)
            case .f32Load(let op): load("f32.load", op)
            case .f64Load(let op): load("f64.load", op)
            case .i32LoadNarrow(let op): loadNarrow("i32.load", op)
            case .i64LoadNarrow(let op): loadNarrow("i64.load", op)
            case .f32LoadNarrow(let op): loadNarrow("f32.load", op)
            case .f64LoadNarrow(let op): loadNarrow("f64.load", op)
            case .i8x16Shuffle(let op):
                let lanes = [
                    op.lane0, op.lane1, op.lane2, op.lane3,
                    op.lane4, op.lane5, op.lane6, op.lane7,
                    op.lane8, op.lane9, op.lane10, op.lane11,
                    op.lane12, op.lane13, op.lane14, op.lane15,
                ]
                target.write("\(reg(op.result)) = i8x16.shuffle \(reg(op.lhs)), \(reg(op.rhs)), \(lanes)")
            case .simd(let op):
                let name = SIMDOpcode(rawValue: op.opcode).map { "\($0)" } ?? "unknown(\(op.opcode))"
                target.write("\(reg(op.result)) = simd.\(name) lane:\(op.lane) \(reg(op.input0)), \(reg(op.input1)), \(reg(op.input2)) offset:\(offset(op.offset))")
            case .i32Add(let op): binop("i32.add", op)
            case .i32Sub(let op): binop("i32.sub", op)
            case .i32Mul(let op): binop("i32.mul", op)
            case .i32DivS(let op): binop("i32.div_s", op)
            case .i32RemS(let op): binop("i32.rem_s", op)
            case .i32And(let op): binop("i32.and", op)
            case .i32Or(let op): binop("i32.or", op)
            case .i32Xor(let op): binop("i32.xor", op)
            case .i32Shl(let op): binop("i32.shl", op)
            case .i32ShrS(let op): binop("i32.shr_s", op)
            case .i32ShrU(let op): binop("i32.shr_u", op)
            case .i32Rotl(let op): binop("i32.rotl", op)
            case .i32Rotr(let op): binop("i32.rotr", op)
            case .i32LtU(let op): binop("i32.lt_u", op)
            case .i32GeU(let op): binop("i32.ge_u", op)
            case .i32Eq(let op): binop("i32.eq", op)
            case .i32Eqz(let op): unop("i32.eqz", op)
            case .i64Add(let op): binop("i64.add", op)
            case .i64Sub(let op): binop("i64.sub", op)
            case .i64Mul(let op): binop("i64.mul", op)
            case .i64DivS(let op): binop("i64.div_s", op)
            case .i64RemS(let op): binop("i64.rem_s", op)
            case .i64And(let op): binop("i64.and", op)
            case .i64Or(let op): binop("i64.or", op)
            case .i64Xor(let op): binop("i64.xor", op)
            case .i64Shl(let op): binop("i64.shl", op)
            case .i64ShrS(let op): binop("i64.shr_s", op)
            case .i64ShrU(let op): binop("i64.shr_u", op)
            case .i64Eq(let op): binop("i64.eq", op)
            case .i64Eqz(let op): unop("i64.eqz", op)
            case .i32Store(let op): store("i32.store", op)
            case .i32StoreNarrow(let op): storeNarrow("i32.store", op)
            case .i64StoreNarrow(let op): storeNarrow("i64.store", op)
            case .brIfNot(let op):
                target.write("br_if_not \(reg(op.condition)), \(branchTarget(headOffset, op.offset))")
            case .brIf(let op):
                target.write("br_if \(reg(op.condition)), \(branchTarget(headOffset, op.offset))")
            case .brIfI32Eq(let op): brIfCmp("i32.eq", op)
            case .brIfI32Ne(let op): brIfCmp("i32.ne", op)
            case .brIfI32LtS(let op): brIfCmp("i32.lt_s", op)
            case .brIfI32LtU(let op): brIfCmp("i32.lt_u", op)
            case .brIfI32GtS(let op): brIfCmp("i32.gt_s", op)
            case .brIfI32GtU(let op): brIfCmp("i32.gt_u", op)
            case .brIfI32LeS(let op): brIfCmp("i32.le_s", op)
            case .brIfI32LeU(let op): brIfCmp("i32.le_u", op)
            case .brIfI32GeS(let op): brIfCmp("i32.ge_s", op)
            case .brIfI32GeU(let op): brIfCmp("i32.ge_u", op)
            case .brIfI64Eq(let op): brIfCmp("i64.eq", op)
            case .brIfI64Ne(let op): brIfCmp("i64.ne", op)
            case .brIfI64LtS(let op): brIfCmp("i64.lt_s", op)
            case .brIfI64LtU(let op): brIfCmp("i64.lt_u", op)
            case .brIfI64GtS(let op): brIfCmp("i64.gt_s", op)
            case .brIfI64GtU(let op): brIfCmp("i64.gt_u", op)
            case .brIfI64LeS(let op): brIfCmp("i64.le_s", op)
            case .brIfI64LeU(let op): brIfCmp("i64.le_u", op)
            case .brIfI64GeS(let op): brIfCmp("i64.ge_s", op)
            case .brIfI64GeU(let op): brIfCmp("i64.ge_u", op)
            case .brIfF32Eq(let op): brIfCmp("f32.eq", op)
            case .brIfF32Ne(let op): brIfCmp("f32.ne", op)
            case .brIfF32Lt(let op): brIfCmp("f32.lt", op)
            case .brIfF32Le(let op): brIfCmp("f32.le", op)
            case .brIfNotF32Lt(let op): brIfCmp("not.f32.lt", op)
            case .brIfNotF32Le(let op): brIfCmp("not.f32.le", op)
            case .brIfF64Eq(let op): brIfCmp("f64.eq", op)
            case .brIfF64Ne(let op): brIfCmp("f64.ne", op)
            case .brIfF64Lt(let op): brIfCmp("f64.lt", op)
            case .brIfF64Le(let op): brIfCmp("f64.le", op)
            case .brIfNotF64Lt(let op): brIfCmp("not.f64.lt", op)
            case .brIfNotF64Le(let op): brIfCmp("not.f64.le", op)
            case .brIfI32And(let op): brIfCmp("i32.and", op)
            case .brIfNotI32And(let op): brIfCmp("not.i32.and", op)
            case .brIfI64And(let op): brIfCmp("i64.and", op)
            case .brIfNotI64And(let op): brIfCmp("not.i64.and", op)
            case .f32AddAdd(let op): binBin("f32.add.add", op)
            case .f32AddSub(let op): binBin("f32.add.sub", op)
            case .f32AddMul(let op): binBin("f32.add.mul", op)
            case .f32SubAdd(let op): binBin("f32.sub.add", op)
            case .f32SubSub(let op): binBin("f32.sub.sub", op)
            case .f32SubMul(let op): binBin("f32.sub.mul", op)
            case .f32MulAdd(let op): binBin("f32.mul.add", op)
            case .f32MulSub(let op): binBin("f32.mul.sub", op)
            case .f32MulMul(let op): binBin("f32.mul.mul", op)
            case .f64AddAdd(let op): binBin("f64.add.add", op)
            case .f64AddSub(let op): binBin("f64.add.sub", op)
            case .f64AddMul(let op): binBin("f64.add.mul", op)
            case .f64SubAdd(let op): binBin("f64.sub.add", op)
            case .f64SubSub(let op): binBin("f64.sub.sub", op)
            case .f64SubMul(let op): binBin("f64.sub.mul", op)
            case .f64MulAdd(let op): binBin("f64.mul.add", op)
            case .f64MulSub(let op): binBin("f64.mul.sub", op)
            case .f64MulMul(let op): binBin("f64.mul.mul", op)
            case .i32ShlAdd(let op): binBin("i32.shl.add", op)
            case .i32MulAdd(let op): binBin("i32.mul.add", op)
            case .i32AddAdd(let op): binBin("i32.add.add", op)
            case .i32AndAdd(let op): binBin("i32.and.add", op)
            case .i32ShrUAnd(let op): binBin("i32.shr_u.and", op)
            case .i32OrAnd(let op): binBin("i32.or.and", op)
            case .i32ShrUAdd(let op): binBin("i32.shr_u.add", op)
            case .i32SubAnd(let op): binBin("i32.sub.and", op)
            case .i32ShlOr(let op): binBin("i32.shl.or", op)
            case .i32AddAnd(let op): binBin("i32.add.and", op)
            case .i32ShrUOr(let op): binBin("i32.shr_u.or", op)
            case .i32XorShrU(let op): binBin("i32.xor.shr_u", op)
            case .i32AddSub(let op): binBin("i32.add.sub", op)
            case .i32XorShl(let op): binBin("i32.xor.shl", op)
            case .i32SubAdd(let op): binBin("i32.sub.add", op)
            case .i32AndShl(let op): binBin("i32.and.shl", op)
            case .i64XorRotl(let op): binBin("i64.xor.rotl", op)
            case .i64MulAdd(let op): binBin("i64.mul.add", op)
            case .i64ShlAnd(let op): binBin("i64.shl.and", op)
            case .i64AndMul(let op): binBin("i64.and.mul", op)
            case .i64ShlOr(let op): binBin("i64.shl.or", op)
            case .i64XorAnd(let op): binBin("i64.xor.and", op)
            case .i64MulXor(let op): binBin("i64.mul.xor", op)
            case .i64AndXor(let op): binBin("i64.and.xor", op)
            case .i64RotlXor(let op): binBin("i64.rotl.xor", op)
            case .i64SubAnd(let op): binBin("i64.sub.and", op)
            case .i64XorXor(let op): binBin("i64.xor.xor", op)
            case .i64OrOr(let op): binBin("i64.or.or", op)
            case .i64ShrUAnd(let op): binBin("i64.shr_u.and", op)
            case .i64AndAnd(let op): binBin("i64.and.and", op)
            case .i64XorMul(let op): binBin("i64.xor.mul", op)
            case .i64XorShrU(let op): binBin("i64.xor.shr_u", op)
            case .i32MulSubRev(let op): binBinRev("i32.sub.mul", op)
            case .brIfI64Eqz(let op):
                target.write("br_if.i64.eqz \(reg(op.condition)), \(branchTarget(headOffset, op.offset))")
            case .brIfI64Nez(let op):
                target.write("br_if.i64.nez \(reg(op.condition)), \(branchTarget(headOffset, op.offset))")
            case .brIfCopy(let op):
                target.write(
                    "\(reg(op.dest)) = copy \(reg(op.source)) ; br_if \(reg(op.condition)), \(branchTarget(headOffset, op.offset))")
            case .brIfNotCopy(let op):
                target.write(
                    "\(reg(op.dest)) = copy \(reg(op.source)) ; br_if_not \(reg(op.condition)), \(branchTarget(headOffset, op.offset))")
            case .brCopy(let op):
                target.write("\(reg(op.dest)) = copy \(reg(op.source)) ; br \(branchTarget(headOffset, op.offset))")
            case .i32AddImm(let op): binopImm("i32.add", op)
            case .i32MulImm(let op): binopImm("i32.mul", op)
            case .i32AndImm(let op): binopImm("i32.and", op)
            case .i32OrImm(let op): binopImm("i32.or", op)
            case .i32XorImm(let op): binopImm("i32.xor", op)
            case .i32ShlImm(let op): binopImm("i32.shl", op)
            case .i32ShrSImm(let op): binopImm("i32.shr_s", op)
            case .i32ShrUImm(let op): binopImm("i32.shr_u", op)
            case .i32RotlImm(let op): binopImm("i32.rotl", op)
            case .i32RotrImm(let op): binopImm("i32.rotr", op)
            case .i32EqImm(let op): binopImm("i32.eq", op)
            case .i32NeImm(let op): binopImm("i32.ne", op)
            case .i32LtSImm(let op): binopImm("i32.lt_s", op)
            case .i32LtUImm(let op): binopImm("i32.lt_u", op)
            case .i32GtSImm(let op): binopImm("i32.gt_s", op)
            case .i32GtUImm(let op): binopImm("i32.gt_u", op)
            case .i32LeSImm(let op): binopImm("i32.le_s", op)
            case .i32LeUImm(let op): binopImm("i32.le_u", op)
            case .i32GeSImm(let op): binopImm("i32.ge_s", op)
            case .i32GeUImm(let op): binopImm("i32.ge_u", op)
            case .i64AddImm(let op): binopImm("i64.add", op)
            case .i64MulImm(let op): binopImm("i64.mul", op)
            case .i64AndImm(let op): binopImm("i64.and", op)
            case .i64OrImm(let op): binopImm("i64.or", op)
            case .i64XorImm(let op): binopImm("i64.xor", op)
            case .i64ShlImm(let op): binopImm("i64.shl", op)
            case .i64ShrSImm(let op): binopImm("i64.shr_s", op)
            case .i64ShrUImm(let op): binopImm("i64.shr_u", op)
            case .i64RotlImm(let op): binopImm("i64.rotl", op)
            case .i64RotrImm(let op): binopImm("i64.rotr", op)
            case .i64EqImm(let op): binopImm("i64.eq", op)
            case .i64NeImm(let op): binopImm("i64.ne", op)
            case .i64LtSImm(let op): binopImm("i64.lt_s", op)
            case .i64LtUImm(let op): binopImm("i64.lt_u", op)
            case .i64GtSImm(let op): binopImm("i64.gt_s", op)
            case .i64GtUImm(let op): binopImm("i64.gt_u", op)
            case .i64LeSImm(let op): binopImm("i64.le_s", op)
            case .i64LeUImm(let op): binopImm("i64.le_u", op)
            case .i64GeSImm(let op): binopImm("i64.ge_s", op)
            case .i64GeUImm(let op): binopImm("i64.ge_u", op)
            case .brIfI32EqImm(let op): brIfCmpImm("i32.eq", op)
            case .brIfI32NeImm(let op): brIfCmpImm("i32.ne", op)
            case .brIfI32LtSImm(let op): brIfCmpImm("i32.lt_s", op)
            case .brIfI32LtUImm(let op): brIfCmpImm("i32.lt_u", op)
            case .brIfI32GtSImm(let op): brIfCmpImm("i32.gt_s", op)
            case .brIfI32GtUImm(let op): brIfCmpImm("i32.gt_u", op)
            case .brIfI32LeSImm(let op): brIfCmpImm("i32.le_s", op)
            case .brIfI32LeUImm(let op): brIfCmpImm("i32.le_u", op)
            case .brIfI32GeSImm(let op): brIfCmpImm("i32.ge_s", op)
            case .brIfI32GeUImm(let op): brIfCmpImm("i32.ge_u", op)
            case .brIfI64EqImm(let op): brIfCmpImm("i64.eq", op)
            case .brIfI64NeImm(let op): brIfCmpImm("i64.ne", op)
            case .brIfI64LtSImm(let op): brIfCmpImm("i64.lt_s", op)
            case .brIfI64LtUImm(let op): brIfCmpImm("i64.lt_u", op)
            case .brIfI64GtSImm(let op): brIfCmpImm("i64.gt_s", op)
            case .brIfI64GtUImm(let op): brIfCmpImm("i64.gt_u", op)
            case .brIfI64LeSImm(let op): brIfCmpImm("i64.le_s", op)
            case .brIfI64LeUImm(let op): brIfCmpImm("i64.le_u", op)
            case .brIfI64GeSImm(let op): brIfCmpImm("i64.ge_s", op)
            case .brIfI64GeUImm(let op): brIfCmpImm("i64.ge_u", op)
            case .brIfI32AndImm(let op): brIfCmpImm("i32.and", op)
            case .brIfNotI32AndImm(let op): brIfCmpImm("not.i32.and", op)
            case .brIfI64AndImm(let op): brIfCmpImm("i64.and", op)
            case .brIfNotI64AndImm(let op): brIfCmpImm("not.i64.and", op)
            case .i32AddImmToAcc(let op): accToAccImm("i32.add", op)
            case .i32MulImmToAcc(let op): accToAccImm("i32.mul", op)
            case .i32AndImmToAcc(let op): accToAccImm("i32.and", op)
            case .i32OrImmToAcc(let op): accToAccImm("i32.or", op)
            case .i32XorImmToAcc(let op): accToAccImm("i32.xor", op)
            case .i32ShlImmToAcc(let op): accToAccImm("i32.shl", op)
            case .i32ShrSImmToAcc(let op): accToAccImm("i32.shr_s", op)
            case .i32ShrUImmToAcc(let op): accToAccImm("i32.shr_u", op)
            case .i32RotlImmToAcc(let op): accToAccImm("i32.rotl", op)
            case .i32RotrImmToAcc(let op): accToAccImm("i32.rotr", op)
            case .i64AddImmToAcc(let op): accToAccImm("i64.add", op)
            case .i64MulImmToAcc(let op): accToAccImm("i64.mul", op)
            case .i64AndImmToAcc(let op): accToAccImm("i64.and", op)
            case .i64OrImmToAcc(let op): accToAccImm("i64.or", op)
            case .i64XorImmToAcc(let op): accToAccImm("i64.xor", op)
            case .i64ShlImmToAcc(let op): accToAccImm("i64.shl", op)
            case .i64ShrSImmToAcc(let op): accToAccImm("i64.shr_s", op)
            case .i64ShrUImmToAcc(let op): accToAccImm("i64.shr_u", op)
            case .i64RotlImmToAcc(let op): accToAccImm("i64.rotl", op)
            case .i64RotrImmToAcc(let op): accToAccImm("i64.rotr", op)
            case .br(let offset):
                target.write("br \(branchTarget(headOffset, offset))")
            case .brTable(let table):
                target.write("br_table \(reg(table.index)), \(table.count) cases")
                for i in 0..<table.count {
                    target.write("\n  \(i): \(branchTarget(headOffset, table.baseAddress[Int(i)].offset) )")
                }
            case .i32AddToAcc(let op): accToAcc("i32.add", op)
            case .i32SubToAcc(let op): accToAcc("i32.sub", op)
            case .i32MulToAcc(let op): accToAcc("i32.mul", op)
            case .i32AndToAcc(let op): accToAcc("i32.and", op)
            case .i32OrToAcc(let op): accToAcc("i32.or", op)
            case .i32XorToAcc(let op): accToAcc("i32.xor", op)
            case .i32ShlToAcc(let op): accToAcc("i32.shl", op)
            case .i32ShrSToAcc(let op): accToAcc("i32.shr_s", op)
            case .i32ShrUToAcc(let op): accToAcc("i32.shr_u", op)
            case .i32RotlToAcc(let op): accToAcc("i32.rotl", op)
            case .i32RotrToAcc(let op): accToAcc("i32.rotr", op)
            case .i64AddToAcc(let op): accToAcc("i64.add", op)
            case .i64SubToAcc(let op): accToAcc("i64.sub", op)
            case .i64MulToAcc(let op): accToAcc("i64.mul", op)
            case .i64AndToAcc(let op): accToAcc("i64.and", op)
            case .i64OrToAcc(let op): accToAcc("i64.or", op)
            case .i64XorToAcc(let op): accToAcc("i64.xor", op)
            case .i64ShlToAcc(let op): accToAcc("i64.shl", op)
            case .i64ShrSToAcc(let op): accToAcc("i64.shr_s", op)
            case .i64ShrUToAcc(let op): accToAcc("i64.shr_u", op)
            case .i64RotlToAcc(let op): accToAcc("i64.rotl", op)
            case .i64RotrToAcc(let op): accToAcc("i64.rotr", op)
            case .i32AddFromAcc(let op): accFromAcc("i32.add", op)
            case .i32SubFromAcc(let op): accFromAcc("i32.sub", op)
            case .i32MulFromAcc(let op): accFromAcc("i32.mul", op)
            case .i32AndFromAcc(let op): accFromAcc("i32.and", op)
            case .i32OrFromAcc(let op): accFromAcc("i32.or", op)
            case .i32XorFromAcc(let op): accFromAcc("i32.xor", op)
            case .i32ShlFromAcc(let op): accFromAcc("i32.shl", op)
            case .i32ShrSFromAcc(let op): accFromAcc("i32.shr_s", op)
            case .i32ShrUFromAcc(let op): accFromAcc("i32.shr_u", op)
            case .i32RotlFromAcc(let op): accFromAcc("i32.rotl", op)
            case .i32RotrFromAcc(let op): accFromAcc("i32.rotr", op)
            case .i64AddFromAcc(let op): accFromAcc("i64.add", op)
            case .i64SubFromAcc(let op): accFromAcc("i64.sub", op)
            case .i64MulFromAcc(let op): accFromAcc("i64.mul", op)
            case .i64AndFromAcc(let op): accFromAcc("i64.and", op)
            case .i64OrFromAcc(let op): accFromAcc("i64.or", op)
            case .i64XorFromAcc(let op): accFromAcc("i64.xor", op)
            case .i64ShlFromAcc(let op): accFromAcc("i64.shl", op)
            case .i64ShrSFromAcc(let op): accFromAcc("i64.shr_s", op)
            case .i64ShrUFromAcc(let op): accFromAcc("i64.shr_u", op)
            case .i64RotlFromAcc(let op): accFromAcc("i64.rotl", op)
            case .i64RotrFromAcc(let op): accFromAcc("i64.rotr", op)
            case .i32AddInAcc(let op): accInAcc("i32.add", op)
            case .i32SubInAcc(let op): accInAcc("i32.sub", op)
            case .i32MulInAcc(let op): accInAcc("i32.mul", op)
            case .i32AndInAcc(let op): accInAcc("i32.and", op)
            case .i32OrInAcc(let op): accInAcc("i32.or", op)
            case .i32XorInAcc(let op): accInAcc("i32.xor", op)
            case .i32ShlInAcc(let op): accInAcc("i32.shl", op)
            case .i32ShrSInAcc(let op): accInAcc("i32.shr_s", op)
            case .i32ShrUInAcc(let op): accInAcc("i32.shr_u", op)
            case .i32RotlInAcc(let op): accInAcc("i32.rotl", op)
            case .i32RotrInAcc(let op): accInAcc("i32.rotr", op)
            case .i64AddInAcc(let op): accInAcc("i64.add", op)
            case .i64SubInAcc(let op): accInAcc("i64.sub", op)
            case .i64MulInAcc(let op): accInAcc("i64.mul", op)
            case .i64AndInAcc(let op): accInAcc("i64.and", op)
            case .i64OrInAcc(let op): accInAcc("i64.or", op)
            case .i64XorInAcc(let op): accInAcc("i64.xor", op)
            case .i64ShlInAcc(let op): accInAcc("i64.shl", op)
            case .i64ShrSInAcc(let op): accInAcc("i64.shr_s", op)
            case .i64ShrUInAcc(let op): accInAcc("i64.shr_u", op)
            case .i64RotlInAcc(let op): accInAcc("i64.rotl", op)
            case .i64RotrInAcc(let op): accInAcc("i64.rotr", op)
            case .brIfI32EqAcc(let op): brIfAccCmp("i32.eq", op)
            case .brIfI32NeAcc(let op): brIfAccCmp("i32.ne", op)
            case .brIfI32LtSAcc(let op): brIfAccCmp("i32.lt_s", op)
            case .brIfI32LtUAcc(let op): brIfAccCmp("i32.lt_u", op)
            case .brIfI32GtSAcc(let op): brIfAccCmp("i32.gt_s", op)
            case .brIfI32GtUAcc(let op): brIfAccCmp("i32.gt_u", op)
            case .brIfI32LeSAcc(let op): brIfAccCmp("i32.le_s", op)
            case .brIfI32LeUAcc(let op): brIfAccCmp("i32.le_u", op)
            case .brIfI32GeSAcc(let op): brIfAccCmp("i32.ge_s", op)
            case .brIfI32GeUAcc(let op): brIfAccCmp("i32.ge_u", op)
            case .brIfI64EqAcc(let op): brIfAccCmp("i64.eq", op)
            case .brIfI64NeAcc(let op): brIfAccCmp("i64.ne", op)
            case .brIfI64LtSAcc(let op): brIfAccCmp("i64.lt_s", op)
            case .brIfI64LtUAcc(let op): brIfAccCmp("i64.lt_u", op)
            case .brIfI64GtSAcc(let op): brIfAccCmp("i64.gt_s", op)
            case .brIfI64GtUAcc(let op): brIfAccCmp("i64.gt_u", op)
            case .brIfI64LeSAcc(let op): brIfAccCmp("i64.le_s", op)
            case .brIfI64LeUAcc(let op): brIfAccCmp("i64.le_u", op)
            case .brIfI64GeSAcc(let op): brIfAccCmp("i64.ge_s", op)
            case .brIfI64GeUAcc(let op): brIfAccCmp("i64.ge_u", op)
            case .brIfAcc(let op):
                target.write("br_if acc, \(branchTarget(headOffset, op.offset))")
            case .brIfNotAcc(let op):
                target.write("br_if_not acc, \(branchTarget(headOffset, op.offset))")
            case .globalGetToAcc(let op):
                target.write("acc = global.get \(global(op.global))")
            case .i32AddFromAccToAcc(let op): accFromAccToAcc("i32.add", op)
            case .i32SubFromAccToAcc(let op): accFromAccToAcc("i32.sub", op)
            case .i32MulFromAccToAcc(let op): accFromAccToAcc("i32.mul", op)
            case .i32AndFromAccToAcc(let op): accFromAccToAcc("i32.and", op)
            case .i32OrFromAccToAcc(let op): accFromAccToAcc("i32.or", op)
            case .i32XorFromAccToAcc(let op): accFromAccToAcc("i32.xor", op)
            case .i32ShlFromAccToAcc(let op): accFromAccToAcc("i32.shl", op)
            case .i32ShrSFromAccToAcc(let op): accFromAccToAcc("i32.shr_s", op)
            case .i32ShrUFromAccToAcc(let op): accFromAccToAcc("i32.shr_u", op)
            case .i32RotlFromAccToAcc(let op): accFromAccToAcc("i32.rotl", op)
            case .i32RotrFromAccToAcc(let op): accFromAccToAcc("i32.rotr", op)
            case .i64AddFromAccToAcc(let op): accFromAccToAcc("i64.add", op)
            case .i64SubFromAccToAcc(let op): accFromAccToAcc("i64.sub", op)
            case .i64MulFromAccToAcc(let op): accFromAccToAcc("i64.mul", op)
            case .i64AndFromAccToAcc(let op): accFromAccToAcc("i64.and", op)
            case .i64OrFromAccToAcc(let op): accFromAccToAcc("i64.or", op)
            case .i64XorFromAccToAcc(let op): accFromAccToAcc("i64.xor", op)
            case .i64ShlFromAccToAcc(let op): accFromAccToAcc("i64.shl", op)
            case .i64ShrSFromAccToAcc(let op): accFromAccToAcc("i64.shr_s", op)
            case .i64ShrUFromAccToAcc(let op): accFromAccToAcc("i64.shr_u", op)
            case .i64RotlFromAccToAcc(let op): accFromAccToAcc("i64.rotl", op)
            case .i64RotrFromAccToAcc(let op): accFromAccToAcc("i64.rotr", op)
            case .slotToAcc(let op):
                target.write("acc = copy \(reg(op.operand))")
            case .i32LoadToAcc(let op): loadToAcc("i32.load", op)
            case .i64LoadToAcc(let op): loadToAcc("i64.load", op)
            case .f32LoadToAcc(let op): loadToAcc("f32.load", op)
            case .f64LoadToAcc(let op): loadToAcc("f64.load", op)
            case .i32Load8SToAcc(let op): loadToAcc("i32.load8_s", op)
            case .i32Load8UToAcc(let op): loadToAcc("i32.load8_u", op)
            case .i32Load16SToAcc(let op): loadToAcc("i32.load16_s", op)
            case .i32Load16UToAcc(let op): loadToAcc("i32.load16_u", op)
            case .i64Load8SToAcc(let op): loadToAcc("i64.load8_s", op)
            case .i64Load8UToAcc(let op): loadToAcc("i64.load8_u", op)
            case .i64Load16SToAcc(let op): loadToAcc("i64.load16_s", op)
            case .i64Load16UToAcc(let op): loadToAcc("i64.load16_u", op)
            case .i64Load32SToAcc(let op): loadToAcc("i64.load32_s", op)
            case .i64Load32UToAcc(let op): loadToAcc("i64.load32_u", op)
            case .i32LoadFromAcc(let op): loadFromAcc("i32.load", op)
            case .i64LoadFromAcc(let op): loadFromAcc("i64.load", op)
            case .f32LoadFromAcc(let op): loadFromAcc("f32.load", op)
            case .f64LoadFromAcc(let op): loadFromAcc("f64.load", op)
            case .i32Load8SFromAcc(let op): loadFromAcc("i32.load8_s", op)
            case .i32Load8UFromAcc(let op): loadFromAcc("i32.load8_u", op)
            case .i32Load16SFromAcc(let op): loadFromAcc("i32.load16_s", op)
            case .i32Load16UFromAcc(let op): loadFromAcc("i32.load16_u", op)
            case .i64Load8SFromAcc(let op): loadFromAcc("i64.load8_s", op)
            case .i64Load8UFromAcc(let op): loadFromAcc("i64.load8_u", op)
            case .i64Load16SFromAcc(let op): loadFromAcc("i64.load16_s", op)
            case .i64Load16UFromAcc(let op): loadFromAcc("i64.load16_u", op)
            case .i64Load32SFromAcc(let op): loadFromAcc("i64.load32_s", op)
            case .i64Load32UFromAcc(let op): loadFromAcc("i64.load32_u", op)
            case .i32LoadInAcc(let op): loadInAcc("i32.load", op)
            case .i64LoadInAcc(let op): loadInAcc("i64.load", op)
            case .f32LoadInAcc(let op): loadInAcc("f32.load", op)
            case .f64LoadInAcc(let op): loadInAcc("f64.load", op)
            case .i32Load8SInAcc(let op): loadInAcc("i32.load8_s", op)
            case .i32Load8UInAcc(let op): loadInAcc("i32.load8_u", op)
            case .i32Load16SInAcc(let op): loadInAcc("i32.load16_s", op)
            case .i32Load16UInAcc(let op): loadInAcc("i32.load16_u", op)
            case .i64Load8SInAcc(let op): loadInAcc("i64.load8_s", op)
            case .i64Load8UInAcc(let op): loadInAcc("i64.load8_u", op)
            case .i64Load16SInAcc(let op): loadInAcc("i64.load16_s", op)
            case .i64Load16UInAcc(let op): loadInAcc("i64.load16_u", op)
            case .i64Load32SInAcc(let op): loadInAcc("i64.load32_s", op)
            case .i64Load32UInAcc(let op): loadInAcc("i64.load32_u", op)
            case .i32StoreFromAcc(let op): storeFromAcc("i32.store", op)
            case .i64StoreFromAcc(let op): storeFromAcc("i64.store", op)
            case .f32StoreFromAcc(let op): storeFromAcc("f32.store", op)
            case .f64StoreFromAcc(let op): storeFromAcc("f64.store", op)
            case .i32Store8FromAcc(let op): storeFromAcc("i32.store8", op)
            case .i32Store16FromAcc(let op): storeFromAcc("i32.store16", op)
            case .i64Store8FromAcc(let op): storeFromAcc("i64.store8", op)
            case .i64Store16FromAcc(let op): storeFromAcc("i64.store16", op)
            case .i64Store32FromAcc(let op): storeFromAcc("i64.store32", op)
            case .i32StoreAddrFromAcc(let op): storeAddrFromAcc("i32.store", op)
            case .i64StoreAddrFromAcc(let op): storeAddrFromAcc("i64.store", op)
            case .f32StoreAddrFromAcc(let op): storeAddrFromAcc("f32.store", op)
            case .f64StoreAddrFromAcc(let op): storeAddrFromAcc("f64.store", op)
            case .i32Store8AddrFromAcc(let op): storeAddrFromAcc("i32.store8", op)
            case .i32Store16AddrFromAcc(let op): storeAddrFromAcc("i32.store16", op)
            case .i64Store8AddrFromAcc(let op): storeAddrFromAcc("i64.store8", op)
            case .i64Store16AddrFromAcc(let op): storeAddrFromAcc("i64.store16", op)
            case .i64Store32AddrFromAcc(let op): storeAddrFromAcc("i64.store32", op)
            // Issue 012 stage 2: the float accumulator, printed as `facc` so a
            // dump never confuses the two registers.
            case .f64AddToAcc(let op): target.write("facc = f64.add \(reg(op.lhs)), \(reg(op.rhs))")
            case .f64SubToAcc(let op): target.write("facc = f64.sub \(reg(op.lhs)), \(reg(op.rhs))")
            case .f64MulToAcc(let op): target.write("facc = f64.mul \(reg(op.lhs)), \(reg(op.rhs))")
            case .f64DivToAcc(let op): target.write("facc = f64.div \(reg(op.lhs)), \(reg(op.rhs))")
            case .f64AddFromAcc(let op): target.write("\(reg(op.result)) = f64.add facc, \(reg(op.operand))")
            case .f64SubFromAcc(let op): target.write("\(reg(op.result)) = f64.sub facc, \(reg(op.operand))")
            case .f64MulFromAcc(let op): target.write("\(reg(op.result)) = f64.mul facc, \(reg(op.operand))")
            case .f64DivFromAcc(let op): target.write("\(reg(op.result)) = f64.div facc, \(reg(op.operand))")
            case .f64AddInAcc(let op): target.write("facc = f64.add facc, \(reg(op.operand))")
            case .f64SubInAcc(let op): target.write("facc = f64.sub facc, \(reg(op.operand))")
            case .f64MulInAcc(let op): target.write("facc = f64.mul facc, \(reg(op.operand))")
            case .f64DivInAcc(let op): target.write("facc = f64.div facc, \(reg(op.operand))")
            case .f64SubFromAccRev(let op): accFromAccRev("f64.sub", op)
            case .f64DivFromAccRev(let op): accFromAccRev("f64.div", op)
            case .f64SubInAccRev(let op): accInAccRev("f64.sub", op)
            case .f64DivInAccRev(let op): accInAccRev("f64.div", op)
            case .f64AddAddToAcc(let op): accBinBin("f64.add.add", op)
            case .f64AddSubToAcc(let op): accBinBin("f64.add.sub", op)
            case .f64AddMulToAcc(let op): accBinBin("f64.add.mul", op)
            case .f64SubAddToAcc(let op): accBinBin("f64.sub.add", op)
            case .f64SubSubToAcc(let op): accBinBin("f64.sub.sub", op)
            case .f64SubMulToAcc(let op): accBinBin("f64.sub.mul", op)
            case .f64MulAddToAcc(let op): accBinBin("f64.mul.add", op)
            case .f64MulSubToAcc(let op): accBinBin("f64.mul.sub", op)
            case .f64MulMulToAcc(let op): accBinBin("f64.mul.mul", op)
            case .brIfF64EqAcc(let op): target.write("br_if.f64.eq facc, \(reg(op.rhs)), \(branchTarget(headOffset, op.offset))")
            case .brIfF64NeAcc(let op): target.write("br_if.f64.ne facc, \(reg(op.rhs)), \(branchTarget(headOffset, op.offset))")
            case .brIfF64LtAcc(let op): target.write("br_if.f64.lt facc, \(reg(op.rhs)), \(branchTarget(headOffset, op.offset))")
            case .brIfF64LeAcc(let op): target.write("br_if.f64.le facc, \(reg(op.rhs)), \(branchTarget(headOffset, op.offset))")
            case .brIfF64GtAcc(let op): target.write("br_if.f64.gt facc, \(reg(op.rhs)), \(branchTarget(headOffset, op.offset))")
            case .brIfF64GeAcc(let op): target.write("br_if.f64.ge facc, \(reg(op.rhs)), \(branchTarget(headOffset, op.offset))")
            case .brIfNotF64LtAcc(let op): target.write("br_if.not.f64.lt facc, \(reg(op.rhs)), \(branchTarget(headOffset, op.offset))")
            case .brIfNotF64LeAcc(let op): target.write("br_if.not.f64.le facc, \(reg(op.rhs)), \(branchTarget(headOffset, op.offset))")
            case .brIfNotF64GtAcc(let op): target.write("br_if.not.f64.gt facc, \(reg(op.rhs)), \(branchTarget(headOffset, op.offset))")
            case .brIfNotF64GeAcc(let op): target.write("br_if.not.f64.ge facc, \(reg(op.rhs)), \(branchTarget(headOffset, op.offset))")
            case .f64SqrtToAcc(let op): accUnaryToAcc("f64.sqrt", op)
            case .f64LoadToFAcc(let op): target.write("facc = f64.load \(reg(op.pointer)), \(offset(UInt64(op.offset)))")
            case .f64LoadFromAccToFAcc(let op): target.write("facc = f64.load acc, \(offset(UInt64(op.offset)))")
            case .f64StoreFromFAcc(let op): target.write("f64.store \(reg(op.pointer)) + \(offset(UInt64(op.offset))), facc")
            case .i32AddToAccAndSlot(let op): accAndSlot("i32.add", op)
            case .i32SubToAccAndSlot(let op): accAndSlot("i32.sub", op)
            case .i32MulToAccAndSlot(let op): accAndSlot("i32.mul", op)
            case .i32AndToAccAndSlot(let op): accAndSlot("i32.and", op)
            case .i32OrToAccAndSlot(let op): accAndSlot("i32.or", op)
            case .i32XorToAccAndSlot(let op): accAndSlot("i32.xor", op)
            case .i32ShlToAccAndSlot(let op): accAndSlot("i32.shl", op)
            case .i32ShrSToAccAndSlot(let op): accAndSlot("i32.shr_s", op)
            case .i32ShrUToAccAndSlot(let op): accAndSlot("i32.shr_u", op)
            case .i32RotlToAccAndSlot(let op): accAndSlot("i32.rotl", op)
            case .i32RotrToAccAndSlot(let op): accAndSlot("i32.rotr", op)
            case .i64AddToAccAndSlot(let op): accAndSlot("i64.add", op)
            case .i64SubToAccAndSlot(let op): accAndSlot("i64.sub", op)
            case .i64MulToAccAndSlot(let op): accAndSlot("i64.mul", op)
            case .i64AndToAccAndSlot(let op): accAndSlot("i64.and", op)
            case .i64OrToAccAndSlot(let op): accAndSlot("i64.or", op)
            case .i64XorToAccAndSlot(let op): accAndSlot("i64.xor", op)
            case .i64ShlToAccAndSlot(let op): accAndSlot("i64.shl", op)
            case .i64ShrSToAccAndSlot(let op): accAndSlot("i64.shr_s", op)
            case .i64ShrUToAccAndSlot(let op): accAndSlot("i64.shr_u", op)
            case .i64RotlToAccAndSlot(let op): accAndSlot("i64.rotl", op)
            case .i64RotrToAccAndSlot(let op): accAndSlot("i64.rotr", op)
            case .i32AddImmToAccAndSlot(let op): accAndSlotImm("i32.add", op)
            case .i32MulImmToAccAndSlot(let op): accAndSlotImm("i32.mul", op)
            case .i32AndImmToAccAndSlot(let op): accAndSlotImm("i32.and", op)
            case .i32OrImmToAccAndSlot(let op): accAndSlotImm("i32.or", op)
            case .i32XorImmToAccAndSlot(let op): accAndSlotImm("i32.xor", op)
            case .i32ShlImmToAccAndSlot(let op): accAndSlotImm("i32.shl", op)
            case .i32ShrSImmToAccAndSlot(let op): accAndSlotImm("i32.shr_s", op)
            case .i32ShrUImmToAccAndSlot(let op): accAndSlotImm("i32.shr_u", op)
            case .i32RotlImmToAccAndSlot(let op): accAndSlotImm("i32.rotl", op)
            case .i32RotrImmToAccAndSlot(let op): accAndSlotImm("i32.rotr", op)
            case .i64AddImmToAccAndSlot(let op): accAndSlotImm("i64.add", op)
            case .i64MulImmToAccAndSlot(let op): accAndSlotImm("i64.mul", op)
            case .i64AndImmToAccAndSlot(let op): accAndSlotImm("i64.and", op)
            case .i64OrImmToAccAndSlot(let op): accAndSlotImm("i64.or", op)
            case .i64XorImmToAccAndSlot(let op): accAndSlotImm("i64.xor", op)
            case .i64ShlImmToAccAndSlot(let op): accAndSlotImm("i64.shl", op)
            case .i64ShrSImmToAccAndSlot(let op): accAndSlotImm("i64.shr_s", op)
            case .i64ShrUImmToAccAndSlot(let op): accAndSlotImm("i64.shr_u", op)
            case .i64RotlImmToAccAndSlot(let op): accAndSlotImm("i64.rotl", op)
            case .i64RotrImmToAccAndSlot(let op): accAndSlotImm("i64.rotr", op)
            case .i32LoadToAccAndSlot(let op): loadToAccAndSlot("i32.load", op)
            case .i64LoadToAccAndSlot(let op): loadToAccAndSlot("i64.load", op)
            case .f32LoadToAccAndSlot(let op): loadToAccAndSlot("f32.load", op)
            case .f64LoadToAccAndSlot(let op): loadToAccAndSlot("f64.load", op)
            case .i32Load8SToAccAndSlot(let op): loadToAccAndSlot("i32.load8_s", op)
            case .i32Load8UToAccAndSlot(let op): loadToAccAndSlot("i32.load8_u", op)
            case .i32Load16SToAccAndSlot(let op): loadToAccAndSlot("i32.load16_s", op)
            case .i32Load16UToAccAndSlot(let op): loadToAccAndSlot("i32.load16_u", op)
            case .i64Load8SToAccAndSlot(let op): loadToAccAndSlot("i64.load8_s", op)
            case .i64Load8UToAccAndSlot(let op): loadToAccAndSlot("i64.load8_u", op)
            case .i64Load16SToAccAndSlot(let op): loadToAccAndSlot("i64.load16_s", op)
            case .i64Load16UToAccAndSlot(let op): loadToAccAndSlot("i64.load16_u", op)
            case .i64Load32SToAccAndSlot(let op): loadToAccAndSlot("i64.load32_s", op)
            case .i64Load32UToAccAndSlot(let op): loadToAccAndSlot("i64.load32_u", op)
            case .brIfI32EqAccImm(let op): brIfAccCmpImm("i32.eq", op)
            case .brIfI32NeAccImm(let op): brIfAccCmpImm("i32.ne", op)
            case .brIfI32LtSAccImm(let op): brIfAccCmpImm("i32.lt_s", op)
            case .brIfI32LtUAccImm(let op): brIfAccCmpImm("i32.lt_u", op)
            case .brIfI32GtSAccImm(let op): brIfAccCmpImm("i32.gt_s", op)
            case .brIfI32GtUAccImm(let op): brIfAccCmpImm("i32.gt_u", op)
            case .brIfI32LeSAccImm(let op): brIfAccCmpImm("i32.le_s", op)
            case .brIfI32LeUAccImm(let op): brIfAccCmpImm("i32.le_u", op)
            case .brIfI32GeSAccImm(let op): brIfAccCmpImm("i32.ge_s", op)
            case .brIfI32GeUAccImm(let op): brIfAccCmpImm("i32.ge_u", op)
            case .brIfI64EqAccImm(let op): brIfAccCmpImm("i64.eq", op)
            case .brIfI64NeAccImm(let op): brIfAccCmpImm("i64.ne", op)
            case .brIfI64LtSAccImm(let op): brIfAccCmpImm("i64.lt_s", op)
            case .brIfI64LtUAccImm(let op): brIfAccCmpImm("i64.lt_u", op)
            case .brIfI64GtSAccImm(let op): brIfAccCmpImm("i64.gt_s", op)
            case .brIfI64GtUAccImm(let op): brIfAccCmpImm("i64.gt_u", op)
            case .brIfI64LeSAccImm(let op): brIfAccCmpImm("i64.le_s", op)
            case .brIfI64LeUAccImm(let op): brIfAccCmpImm("i64.le_u", op)
            case .brIfI64GeSAccImm(let op): brIfAccCmpImm("i64.ge_s", op)
            case .brIfI64GeUAccImm(let op): brIfAccCmpImm("i64.ge_u", op)
            case .brIfI32AndAcc(let op): brIfAccCmp("i32.and", op)
            case .brIfNotI32AndAcc(let op): brIfAccCmp("not.i32.and", op)
            case .brIfI32AndAccImm(let op): brIfAccCmpImm("i32.and", op)
            case .brIfNotI32AndAccImm(let op): brIfAccCmpImm("not.i32.and", op)
            case .brIfI64AndAcc(let op): brIfAccCmp("i64.and", op)
            case .brIfNotI64AndAcc(let op): brIfAccCmp("not.i64.and", op)
            case .brIfI64AndAccImm(let op): brIfAccCmpImm("i64.and", op)
            case .brIfNotI64AndAccImm(let op): brIfAccCmpImm("not.i64.and", op)
            case .accToSlot(let op): target.write("\(reg(op.result)) = copy acc")
            case .copyStack2(let op):
                target.write(
                    "\(reg(op.dest0)) = copy2 \(reg(op.source0)) ; \(reg(op.dest1)) = copy \(reg(op.source1))")
            case .select(let op):
                target.write(
                    "\(reg(op.result)) = select \(reg(op.condition)) ? \(reg(op.onTrue)) : \(reg(op.onFalse))")
            case .selectAcc(let op):
                target.write(
                    "\(reg(op.result)) = select acc ? \(reg(op.onTrue)) : \(reg(op.onFalse))")
            // Issue 049.
            case .i32LoadNarrowWithCopy(let op): loadWithCopy("i32.load", op)
            case .i64LoadNarrowWithCopy(let op): loadWithCopy("i64.load", op)
            case .f32LoadNarrowWithCopy(let op): loadWithCopy("f32.load", op)
            case .f64LoadNarrowWithCopy(let op): loadWithCopy("f64.load", op)
            case .i32Load8SNarrowWithCopy(let op): loadWithCopy("i32.load8_s", op)
            case .i32Load8UNarrowWithCopy(let op): loadWithCopy("i32.load8_u", op)
            case .i32Load16SNarrowWithCopy(let op): loadWithCopy("i32.load16_s", op)
            case .i32Load16UNarrowWithCopy(let op): loadWithCopy("i32.load16_u", op)
            case .i64Load8SNarrowWithCopy(let op): loadWithCopy("i64.load8_s", op)
            case .i64Load8UNarrowWithCopy(let op): loadWithCopy("i64.load8_u", op)
            case .i64Load16SNarrowWithCopy(let op): loadWithCopy("i64.load16_s", op)
            case .i64Load16UNarrowWithCopy(let op): loadWithCopy("i64.load16_u", op)
            case .i64Load32SNarrowWithCopy(let op): loadWithCopy("i64.load32_s", op)
            case .i64Load32UNarrowWithCopy(let op): loadWithCopy("i64.load32_u", op)
            case .selectI32Eq(let op): selectCmp("i32.eq", op)
            case .selectI32LtS(let op): selectCmp("i32.lt_s", op)
            case .selectI32LtU(let op): selectCmp("i32.lt_u", op)
            case .selectI64Eq(let op): selectCmp("i64.eq", op)
            case .selectI64LtS(let op): selectCmp("i64.lt_s", op)
            case .selectI64LtU(let op): selectCmp("i64.lt_u", op)
            case .selectI32EqImm(let op): selectCmpImm("i32.eq", op)
            case .selectI32LtSImm(let op): selectCmpImm("i32.lt_s", op)
            case .selectI32LtUImm(let op): selectCmpImm("i32.lt_u", op)
            case .selectI32GtSImm(let op): selectCmpImm("i32.gt_s", op)
            case .selectI32GtUImm(let op): selectCmpImm("i32.gt_u", op)
            case .selectI64EqImm(let op): selectCmpImm("i64.eq", op)
            case .selectI64LtSImm(let op): selectCmpImm("i64.lt_s", op)
            case .selectI64LtUImm(let op): selectCmpImm("i64.lt_u", op)
            case .selectI64GtSImm(let op): selectCmpImm("i64.gt_s", op)
            case .selectI64GtUImm(let op): selectCmpImm("i64.gt_u", op)
            case ._return:
                target.write("return")
            default:
                target.write(String(describing: instruction))
            }
        }
    }
#endif  // Disassembler
