/// This file defines the instruction set of the internal VM.
///
/// Most of the instructions are directly mapped from the WebAssembly instruction set.
/// Some instructions are added for internal use or for performance reasons.

extension VMGen {

    /// A parameter passed to an instruction execution function.
    /// Expected to be bound to a physical register.
    struct ExecutionParameter: CaseIterable {
        /// The label of the parameter.
        let label: String
        /// The type of the parameter, as spelled on the Swift side.
        let type: String
        /// The type of the parameter, as spelled in the generated C trampoline.
        ///
        /// `Sp`/`Pc`/`Md`/`Ms` are C typedefs the ClangImporter re-exports, so the two
        /// spellings coincide; the accumulators are plain scalars and need the C names.
        var cType: String { cTypeOverride ?? type }
        private let cTypeOverride: String?

        init(label: String, type: String, cType: String? = nil) {
            self.label = label
            self.type = type
            self.cTypeOverride = cType
        }

        static let sp = Self(label: "sp", type: "Sp")
        static let pc = Self(label: "pc", type: "Pc")
        static let md = Self(label: "md", type: "Md")
        static let ms = Self(label: "ms", type: "Ms")
        /// The integer accumulator: one 64-bit value handed from a producing
        /// handler straight to the consuming one, instead of through a frame slot.
        ///
        /// It is *dead* at every call, trap, host call, exception edge and label
        /// (the translator materialises it with `accToSlot` before all of those),
        /// so a handler that does not use it simply forwards the incoming value
        /// and a handler that starts or resumes a chain passes zero. See issue 012.
        static let ireg = Self(label: "ireg", type: "UInt64", cType: "uint64_t")
        /// The float accumulator, the `freg` half of the same idea (stage 2).
        static let freg = Self(label: "freg", type: "Double", cType: "double")

        /// All cases of `ExecParam`.
        static var allCases = [sp, pc, md, ms, ireg, freg]
    }

    /// An immediate operand of an instruction.
    struct Immediate: ExpressibleByStringLiteral {
        let name: String?
        let type: String

        init(name: String? = nil, type: String) {
            self.name = name
            self.type = type
        }

        init(stringLiteral value: String) {
            self.name = nil
            self.type = value
        }

        var label: String {
            name ?? "immediate"
        }
    }

    /// The use of a register in an instruction.
    enum RegisterUse {
        case none
        case read
        case write
    }

    /// An instruction definition for the internal VM.
    struct Instruction {
        var name: String
        var documentation: String?
        var isControl: Bool
        var mayThrow: Bool
        var mayUpdateFrame: Bool
        var mayUpdateSp: Bool = false
        var useCurrentMemory: RegisterUse
        /// The immediate operand of the instruction.
        var immediate: Immediate?
        /// The layout of the immediate operand.
        var immediateLayout: ImmediateLayout?
        /// A key identifying the machine code of this instruction's direct-threaded handler.
        ///
        /// Several instructions differ only in the *static* WebAssembly type they
        /// operate on and compile to bit-identical handler bodies (`i32.load` and
        /// `f32.load` both zero-extend a 32-bit load into the 64-bit stack slot, for
        /// example). Instructions sharing a non-nil identity get a single
        /// `wasmkit_tc_*` handler; every opcode in the group points its handler-table
        /// entry at it. Without this the compiler's function merging pass folds the
        /// duplicates anyway and leaves a `b <canonical>` thunk behind, which costs an
        /// extra taken branch on every dispatch to the duplicated opcode.
        ///
        /// The identity must describe the *raw* slot-to-slot behaviour of the handler,
        /// so it has to be derived from the same fields that generate the body.
        /// Control instructions must never share an identity: the debugger maps a
        /// direct-threaded head slot back to an opcode ID, which requires handlers of
        /// control instructions to be distinct.
        var handlerIdentity: String? = nil

        /// Whether the handler body can return the head slot of a trap pseudo-instruction
        /// instead of falling through to the next instruction (see `memoryTrapInsts`).
        ///
        /// Such a handler has two exits, so the generated wrapper loads the next
        /// instruction's head slot and bumps `pc` *before* running the body: otherwise the
        /// two exits get tail-merged and the fast path pays an extra address computation
        /// and a branch to reach the shared load. Only valid for a body that neither reads
        /// `pc` nor throws.
        var mayDispatchToTrap: Bool = false

        /// Whether this is a trap pseudo-instruction (see `memoryTrapInsts`): never
        /// emitted by the translator, only dispatched to by another handler. The
        /// generator gives each one a constant-foldable head-slot accessor so that a
        /// handler's cold path can reach it without materialising an `Instruction`.
        var isTrapPseudoInstruction: Bool = false

        /// How this instruction's handler body uses the integer accumulator `ireg`.
        ///
        /// `.none` (the default) means the body never mentions it, so the trampoline
        /// forwards the incoming value untouched and the Swift body does not even take
        /// the parameter. `.read` takes it by value, `.write` takes it `inout`.
        var useIreg: RegisterUse = .none

        /// How this instruction's handler body uses the float accumulator `freg`.
        var useFreg: RegisterUse = .none

        var mayUpdatePc: Bool {
            self.isControl
        }

        /// Whether the handler body's only job is to pick a *code slot to
        /// dispatch to*, so that it can return a bare `Pc` -- the address of the
        /// chosen instruction's head slot -- and let the generated wrapper do
        /// the load and the `pc` advance.
        ///
        /// This is the whole `br`/`br_if`/`br_table` family and nothing else.
        /// It matters because the alternative -- returning `(Pc, CodeSlot)`, as
        /// every other control instruction does -- makes each arm of a
        /// conditional branch end in "load a handler pointer, hand back the slot
        /// after it". SimplifyCFG sinks those two operations into a shared tail
        /// behind a phi, and the result is the `.Lfall: add; b .Ljoin` shape the
        /// Apple guide's 5.4.4 warns about: the guest's *fall-through* path,
        /// which should be straight-line, executed three taken branches in eight
        /// instructions on 18.3% of CoreMark's dispatches (issue 026).
        ///
        /// Returning the target instead leaves exactly one dispatch site, and
        /// the fall-through arm becomes literally `return pc` -- no instructions
        /// at all, since `pc` already points at the next instruction's head slot
        /// once the immediate is consumed. What comes out is `cmp; b.cc .Lx;
        /// <resolve>; .Lx: ldr x5, [x1], #0x8; br x5`: zero taken branches on
        /// the guest-taken path, one on the fall-through, and no duplicated
        /// tail to pay for either.
        ///
        /// `breakpoint` is excluded by `mayThrow`, `_return` and the call family
        /// by `mayUpdateFrame`, and `catchHandlers` by the name prefix.
        var dispatchesToBranchTarget: Bool {
            isControl && !mayThrow && !mayUpdateFrame && name.hasPrefix("br")
        }

        /// Whether the direct-threaded trampoline hands the incoming accumulators to
        /// the next handler, or hands it indeterminate values instead.
        ///
        /// Forwarding is free for a leaf handler: the values arrive in `x4`/`d0`,
        /// nothing in the body touches them, and the tail call passes them straight on.
        /// It is *not* free for a handler with a real `bl` in it -- `swifttailcc` does
        /// not preserve `x4`/`d0` across a call -- and that is exactly what
        /// ``spillsAccumulatorOnForward`` lists.
        ///
        /// Such a handler is allowed to drop them, because the accumulator's live range
        /// is exactly one dispatch: the translator emits a producer's `*Acc` form only
        /// when the immediately following instruction consumes it, and materializes the
        /// value into its slot before every label, branch edge, call and trapping
        /// instruction. So no handler in this list is ever the consumer of a live
        /// accumulator. See `WASMKIT_DEAD_ACCUMULATORS` in `_CWasmKit.h`.
        var forwardsAccumulator: Bool {
            !Self.spillsAccumulatorOnForward.contains(name)
        }

        /// The handlers whose assembly grows when they forward the accumulators.
        ///
        /// Every one of them contains a real `bl`, so `x4`/`d0` would have to be spilled
        /// around it; measured at 5 to 14 instructions each. Like ``nonLeafBodies`` this
        /// is not derivable from the spec (`i32.div_u` throws and is still a leaf, while
        /// `simd` does not throw and is not), so it is maintained by hand.
        ///
        /// It is not a correctness property, only a cost one: getting it wrong shows up
        /// in the per-handler instruction-count diff described in `AGENTS.md`. To
        /// regenerate it, set it to `[]`, rebuild, and take the names that grew.
        private static let spillsAccumulatorOnForward: Set<String> = [
            "call", "callIndirectSlow", "catchHandlers", "catchHandlersEnd",
            "compilingCall", "endOfExecution",
            "i32DivS",
            "i8x16Shuffle", "internalCall", "memoryAtomicNotify", "memoryAtomicWait32",
            "memoryAtomicWait64", "memoryCopy", "memoryDataDrop", "memoryFill",
            "memoryGrow", "memoryInit", "memorySize", "onEnter", "onExit", "refFunc",
            "refNull", "resizeFrameHeader", "returnCall", "returnCallIndirect",
            "returnCrossInstance", "simd", "tableCopy", "tableElementDrop", "tableFill",
            "tableGet", "tableGrow", "tableInit", "tableSet", "tableSize", "throwRef",
            "throwTag",
        ]

        /// Handlers whose body is not a leaf: it ends up calling a Swift function
        /// that the optimizer does not inline into the trampoline (a `bl` shows up in
        /// the handler's assembly), so the handler has a real stack frame.
        ///
        /// Such a handler must *not* read the next handler pointer before its body
        /// (see ``readsNextHandlerUpFront``): the loaded value would be live across
        /// the call and get spilled to the native stack, costing a `str`/`ldr` pair
        /// and, for the smaller ones, a larger frame. Every one of these is cold
        /// (table/memory/reference metadata, profiling hooks, shuffle). The float
        /// `min`/`max` family used to be here, calling `Swift.min`/`Swift.max`; issue
        /// 043 made each of them a single `FMIN`/`FMAX`.
        ///
        /// This list is not derivable from the spec, so it is maintained by hand. It
        /// is not a correctness property: getting it wrong only costs a couple of
        /// instructions in the affected handler, which the per-handler
        /// instruction-count diff in `AGENTS.md` catches.
        private static let nonLeafBodies: Set<String> = [
            "memorySize", "memoryDataDrop",
            "tableSize", "tableElementDrop",
            "refFunc", "refNull",
            "onEnter", "onExit",
            "catchHandlersEnd",
            "i8x16Shuffle",
        ]

        /// Whether the generated wrapper reads the next instruction's head slot (and
        /// bumps `pc`) right after loading the immediate, instead of after the body.
        ///
        /// The point is to put the 64-bit load of the last immediate slot and the
        /// 64-bit load of the next handler pointer next to each other, so that LLVM
        /// folds them and the `pc` advance into a single `ldp x8, x4, [x1], #0x10`.
        /// After the body, the next-handler load cannot be hoisted over the handler's
        /// result store -- as far as the optimizer knows `sp` and `pc` may alias --
        /// and stays a separate `ldr` plus `add`.
        ///
        /// Only handlers with an immediate can benefit, and only if holding the
        /// next-handler value across the body is free: see ``nonLeafBodies``, and
        /// note that a throwing body has a frame for the same reason. `mayUpdatePc`
        /// handlers compute their own next slot, and `mayDispatchToTrap` handlers
        /// already read it up front for a different reason.
        var readsNextHandlerUpFront: Bool {
            immediate != nil && !mayUpdatePc && !mayDispatchToTrap && !mayThrow
                && !Self.nonLeafBodies.contains(name)
        }

        /// Whether the generated wrapper decodes the immediate with
        /// `loadWords(from:)` (one 64-bit read per code slot plus bit-field
        /// extractions) instead of `load(from:)` (one narrow typed read per field).
        ///
        /// Worth it exactly when the next handler pointer is read right after the
        /// immediate, so that the two 64-bit loads pair. Without the pairing the two
        /// forms cost the same at best -- and one more instruction where the typed
        /// reads themselves fuse, as `(LVReg, LVReg)` does into a single `ldpsw` --
        /// so every other handler keeps the typed form.
        ///
        /// This deliberately excludes the memory handlers (`mayDispatchToTrap`), even
        /// though they do read the next handler up front. Their immediate feeds a
        /// *guest address* computation, and extracting a field out of the slot word
        /// leaves the offset as a shifted register operand that LLVM folds into the
        /// address add (`add x9, x9, x8, lsr #32`) instead of a plain `add x8, x8, x9`.
        /// The address then resolves two cycles later, which on Apple silicon is
        /// enough to lose the store-to-load forwarding / memory-dependence prediction
        /// the byte-store-then-wide-load pattern depends on (guide 5.6.11-5.6.12):
        /// `execute/argon2` (blake2b: `i32.store8` into a block, then `i64.load` over
        /// the same bytes) went 170 ms -> 405 ms with these handlers on the word form,
        /// and back to 163 ms without. They gained nothing from it anyway -- the word
        /// read was instruction-count neutral for every one of them.
        var usesWordImmediateLoad: Bool {
            readsNextHandlerUpFront
        }

        private init(
            name: String,
            documentation: String?,
            isControl: Bool,
            mayThrow: Bool, mayUpdateFrame: Bool,
            mayUpdateSp: Bool,
            useCurrentMemory: RegisterUse,
            immediate: Immediate?,
            immediateLayout: ImmediateLayout?
        ) {
            self.name = name
            self.documentation = documentation
            self.isControl = isControl
            self.mayThrow = mayThrow
            self.mayUpdateFrame = mayUpdateFrame
            self.mayUpdateSp = mayUpdateSp
            self.useCurrentMemory = useCurrentMemory
            self.immediate = immediate
            self.immediateLayout = immediateLayout
        }

        init(
            name: String,
            documentation: String? = nil,
            isControl: Bool = false,
            mayThrow: Bool = false, mayUpdateFrame: Bool = false,
            useCurrentMemory: RegisterUse = .none,
            immediate: String? = nil
        ) {
            self.init(
                name: name, documentation: documentation, isControl: isControl,
                mayThrow: mayThrow, mayUpdateFrame: mayUpdateFrame,
                mayUpdateSp: false,
                useCurrentMemory: useCurrentMemory,
                immediate: immediate.map { Immediate(type: "Instruction." + $0) },
                immediateLayout: nil
            )
        }

        init(
            name: String,
            documentation: String? = nil,
            isControl: Bool = false,
            mayThrow: Bool = false, mayUpdateFrame: Bool = false,
            useCurrentMemory: RegisterUse = .none,
            layout: (inout ImmediateLayout) -> Void
        ) {
            let immediateName = pascalCase(camelCase: name) + "Operand"
            var building = ImmediateLayout(name: immediateName)
            layout(&building)
            self.init(
                name: name, documentation: documentation, isControl: isControl,
                mayThrow: mayThrow, mayUpdateFrame: mayUpdateFrame,
                mayUpdateSp: false,
                useCurrentMemory: useCurrentMemory,
                immediate: Immediate(type: "Instruction." + immediateName),
                immediateLayout: building
            )
        }

        init(
            name: String,
            documentation: String? = nil,
            isControl: Bool = false,
            mayThrow: Bool = false, mayUpdateFrame: Bool = false,
            useCurrentMemory: RegisterUse = .none,
            immediateLayout: ImmediateLayout
        ) {
            self.init(
                name: name, documentation: documentation, isControl: isControl,
                mayThrow: mayThrow, mayUpdateFrame: mayUpdateFrame,
                mayUpdateSp: false,
                useCurrentMemory: useCurrentMemory,
                immediate: Immediate(type: "Instruction." + immediateLayout.name),
                immediateLayout: immediateLayout
            )
        }

        /// Marks this instruction's handler body as using the integer accumulator.
        func usingIreg(_ use: RegisterUse) -> Instruction {
            var copy = self
            copy.useIreg = use
            return copy
        }

        /// Marks this instruction's handler body as using the float accumulator.
        func usingFreg(_ use: RegisterUse) -> Instruction {
            var copy = self
            copy.useFreg = use
            return copy
        }

        typealias Parameter = (label: String, type: String, isInout: Bool)

        /// The parameters of the execution function of this instruction.
        var parameters: [Parameter] {
            var vregs: [(reg: ExecutionParameter, isInout: Bool)] = []
            if self.mayUpdateFrame {
                vregs += [(.sp, true)]
            } else {
                vregs += [(.sp, false)]
            }
            if self.mayUpdatePc {
                vregs += [(.pc, false)]
            }
            switch useCurrentMemory {
            case .none: break
            case .read:
                vregs += [(.md, false), (.ms, false)]
            case .write:
                vregs += [(.md, true), (.ms, true)]
            }
            switch useIreg {
            case .none: break
            case .read: vregs += [(.ireg, false)]
            case .write: vregs += [(.ireg, true)]
            }
            switch useFreg {
            case .none: break
            case .read: vregs += [(.freg, false)]
            case .write: vregs += [(.freg, true)]
            }
            var parameters: [Parameter] = vregs.map { ($0.reg.label, $0.reg.type, $0.isInout) }
            if let immediate = self.immediate {
                parameters += [(immediate.label, immediate.type, false)]
            }
            return parameters
        }
    }

    /// A binary operation information.
    struct BinOpInfo {
        let op: String
        let name: String
        let lhsType: String
        let rhsType: String
        let resultType: String
        var mayThrow: Bool = false
        /// The `Sp` subscript label the generated body reads and writes the slots
        /// through, when it is not the value type's own; see `floatBinOps`.
        var accessor: String? = nil

        var lhsSlot: String { accessor ?? lhsType }
        var rhsSlot: String { accessor ?? rhsType }
        var resultSlot: String { accessor ?? resultType }

        /// The instruction definition of this binary operation.
        var instruction: Instruction {
            Instruction(name: name, documentation: "WebAssembly Core Instruction `\(lhsType).\(VMGen.snakeCase(pascalCase: op))`",
                        mayThrow: mayThrow, immediateLayout: .binary)
        }

        func using(accessor: String) -> Self {
            var copy = self
            copy.accessor = accessor
            return copy
        }
    }

    /// A unary operation information.
    struct UnOpInfo {
        var op: String
        var name: String
        var inputType: String
        var resultType: String
        var mayThrow: Bool = false
        /// Whether the body returns a ``ConversionTrap`` instead of throwing, and the
        /// handler reaches the trap by dispatching to a pseudo-instruction. Only the
        /// eight trapping `trunc` opcodes use it.
        var mayDispatchToTrap: Bool = false
        /// See `Instruction.handlerIdentity`.
        var handlerIdentity: String? = nil
        /// The `Sp` subscript labels the generated body reads the operand and writes the
        /// result through, when they are not the value types' own; see `floatBinOps`.
        var inputAccessor: String? = nil
        var resultAccessor: String? = nil

        var inputSlot: String { inputAccessor ?? inputType }
        var resultSlot: String { resultAccessor ?? resultType }

        /// The instruction definition of this unary operation.
        var instruction: Instruction {
            var inst = Instruction(name: name, documentation: "WebAssembly Core Instruction `\(inputType).\(VMGen.snakeCase(pascalCase: op))`",
                        mayThrow: mayThrow, immediateLayout: .unary)
            inst.handlerIdentity = handlerIdentity
            inst.mayDispatchToTrap = mayDispatchToTrap
            return inst
        }

        func using(input: String? = nil, result: String? = nil) -> Self {
            var copy = self
            copy.inputAccessor = input ?? copy.inputAccessor
            copy.resultAccessor = result ?? copy.resultAccessor
            return copy
        }
    }


    static let intValueTypes = ["i32", "i64"]
    static let floatValueTypes = ["f32", "f64"]

    // MARK: - Int instructions

    static func buildIntBinOps() -> [BinOpInfo] {
        var results: [BinOpInfo] = []
        // (T, T) -> T for all T in int types
        results += [
            "Add", "Sub", "Mul",
            "And", "Or", "Xor", "Shl", "ShrS", "ShrU", "Rotl", "Rotr",
        ].flatMap { op -> [BinOpInfo] in
            intValueTypes.map { BinOpInfo(op: op, name: "\($0)\(op)", lhsType: $0, rhsType: $0, resultType: $0) }
        }
        results += [
            "DivS", "DivU", "RemS", "RemU",
        ].flatMap { op -> [BinOpInfo] in
            intValueTypes.map { BinOpInfo(op: op, name: "\($0)\(op)", lhsType: $0, rhsType: $0, resultType: $0, mayThrow: true) }
        }
        // (T, T) -> i32 for all T in int types
        results += [
            "Eq", "Ne", "LtS", "LtU", "GtS", "GtU", "LeS", "LeU", "GeS", "GeU",
        ].flatMap { op -> [BinOpInfo] in
            intValueTypes.map { BinOpInfo(op: op, name: "\($0)\(op)", lhsType: $0, rhsType: $0, resultType: "i32") }
        }
        return results
    }
    static let intBinOps: [BinOpInfo] = buildIntBinOps()

    static func buildIntUnaryInsts() -> [UnOpInfo] {
        var results: [UnOpInfo] = []
        // (T) -> T for all T in int types
        results += ["Clz", "Ctz", "Popcnt"].flatMap { op -> [UnOpInfo] in
            intValueTypes.map { UnOpInfo(op: op, name: "\($0)\(op)", inputType: $0, resultType: $0) }
        }
        // (T) -> i32 for all T in int types
        results += ["Eqz"].flatMap { op -> [UnOpInfo] in
            intValueTypes.map { UnOpInfo(op: op, name: "\($0)\(op)", inputType: $0, resultType: "i32") }
        }
        // (i64) -> i32
        results += [UnOpInfo(op: "Wrap", name: "i32WrapI64", inputType: "i64", resultType: "i32")]
        // (i32) -> i64
        results += ["ExtendI32S", "ExtendI32U"].map { op -> UnOpInfo in
            // `i64.extend_i32_u` reads the low 32 bits of the slot and zero-extends
            // them back into it, which is exactly a 32-bit slot move.
            let identity = op == "ExtendI32U" ? "move(32)" : nil
            return UnOpInfo(op: op, name: "i64\(op)", inputType: "i32", resultType: "i64", handlerIdentity: identity)
        }
        // (T) -> T for all T in int types
        results += ["Extend8S", "Extend16S"].flatMap { op -> [UnOpInfo] in
            intValueTypes.map { UnOpInfo(op: op, name: "\($0)\(op)", inputType: $0, resultType: $0) }
        }
        // (i64) -> i64
        results += ["Extend32S"].map { op -> UnOpInfo in
            UnOpInfo(op: op, name: "i64\(op)", inputType: "i64", resultType: "i64")
        }
        // Truncation
        let truncInOut: [(source: String, result: String)] = [
            ("f32", "i32"), ("f64", "i32"), ("f32", "i64"), ("f64", "i64")
        ]
        results += truncInOut.flatMap { source, result in
            // The trapping forms reach their two traps by dispatching to a
            // pseudo-instruction rather than throwing, so the handler keeps no native
            // frame (the same shape issue 015 gave the memory handlers). The saturating
            // forms cannot trap at all -- they were only marked `mayThrow` because their
            // Swift accessor was spelled `get throws` -- and are plain leaves now.
            [
                UnOpInfo(op: "TruncTo\(result.uppercased())S", name: "\(result)Trunc\(source.uppercased())S", inputType: source, resultType: result, mayDispatchToTrap: true),
                UnOpInfo(op: "TruncTo\(result.uppercased())U", name: "\(result)Trunc\(source.uppercased())U", inputType: source, resultType: result, mayDispatchToTrap: true),
                UnOpInfo(op: "TruncSatTo\(result.uppercased())S", name: "\(result)TruncSat\(source.uppercased())S", inputType: source, resultType: result),
                UnOpInfo(op: "TruncSatTo\(result.uppercased())U", name: "\(result)TruncSat\(source.uppercased())U", inputType: source, resultType: result)
            ]
        }
        // Conversion
        let convInOut: [(source: String, result: String)] = [
            ("i32", "f32"), ("i64", "f32"), ("i32", "f64"), ("i64", "f64")
        ]
        results += convInOut.flatMap { source, result -> [UnOpInfo] in
            [
                UnOpInfo(op: "ConvertTo\(result.uppercased())S", name: "\(result)Convert\(source.uppercased())S", inputType: source, resultType: result),
                UnOpInfo(op: "ConvertTo\(result.uppercased())U", name: "\(result)Convert\(source.uppercased())U", inputType: source, resultType: result),
            ].map { info in
                guard result == "f32" else { return info }
                // `i32 -> f32` converts the whole slot: the source's high half is zero,
                // so lane 1 converts `0` to `+0.0` and the result slot is valid.
                // `i64 -> f32` has to read a full 64-bit integer, so only the result
                // write avoids the GPR crossing.
                return source == "i32" ? info.using(input: "i32x2", result: "f32x2") : info.using(result: "f32v")
            }
        }
        // Reinterpret
        let reinterpretInOut: [(source: String, result: String)] = [
            ("i32", "f32"), ("i64", "f64"), ("f32", "i32"), ("f64", "i64")
        ]
        results += reinterpretInOut.flatMap { source, result in
            // A reinterpret is a pure slot move of the value's bit width.
            let width = source.hasSuffix("32") ? 32 : 64
            return [
                UnOpInfo(op: "ReinterpretTo\(result.uppercased())", name: "\(result)Reinterpret\(source.uppercased())", inputType: source, resultType: result, handlerIdentity: "move(\(width))"),
            ]
        }
        return results
    }
    static let intUnaryInsts: [UnOpInfo] = buildIntUnaryInsts()


    // MARK: - Float instructions

    /// The `f32` operations whose whole 64-bit slot can be computed at once.
    ///
    /// An `f32` slot is the value in the low 32 bits and a zero high half, i.e. the pair
    /// `(value, +0.0)`. Each of these maps `+0.0` (or `(+0.0, +0.0)`) back to `+0.0`, so
    /// running it on the pair leaves lane 1 zero and the slot invariant holds -- and the
    /// whole handler stays in the FP register file instead of crossing to a GPR
    /// (`fmov wN, sN`) just to zero-extend the result into the slot. `div` is excluded
    /// because `+0.0 / +0.0` is a NaN, and it -- like `demote` and the `i64 -> f32`
    /// converts, whose source is a single 64-bit value -- uses the `f32v` accessor
    /// instead, which combines the scalar result with an explicit zero high half without
    /// leaving the FP register file. `abs`/`neg`/`copysign` are integer bit twiddles
    /// already, never touch an FP register, and are untouched (`neg` could not run
    /// two-lane anyway: `-(+0.0)` is `-0.0`). See `.track/issues/043`.
    static let f32LaneSafeBinOps: Set<String> = ["Add", "Sub", "Mul", "Min", "Max"]
    static let f32LaneSafeUnaryOps: Set<String> = ["Sqrt", "Ceil", "Floor", "Trunc", "Nearest"]

    /// The `f32` slot accessor for an operation of the given name, or `nil` to use the
    /// plain `f32` one.
    static func f32Accessor(op: String, laneSafe: Set<String>) -> String? {
        if laneSafe.contains(op) { return "f32x2" }
        if op == "Div" { return "f32v" }
        return nil
    }

    static func buildFloatBinOps() -> [BinOpInfo] {
        var results: [BinOpInfo] = []
        // (T, T) -> T for all T in float types
        results += [
            "Add", "Sub", "Mul", "Div",
            "Min", "Max", "CopySign",
        ].flatMap { op -> [BinOpInfo] in
            floatValueTypes.map { type -> BinOpInfo in
                let info = BinOpInfo(op: op, name: "\(type)\(op)", lhsType: type, rhsType: type, resultType: type)
                guard type == "f32", let accessor = f32Accessor(op: op, laneSafe: f32LaneSafeBinOps) else { return info }
                return info.using(accessor: accessor)
            }
        }
        // (T, T) -> i32 for all T in float types
        results += [
            "Eq", "Ne", "Lt", "Gt", "Le", "Ge"
        ].flatMap { op -> [BinOpInfo] in
            floatValueTypes.map { BinOpInfo(op: op, name: "\($0)\(op)", lhsType: $0, rhsType: $0, resultType: "i32") }
        }
        return results
    }
    static let floatBinOps: [BinOpInfo] = buildFloatBinOps()

    static func buildFloatUnaryOps() -> [UnOpInfo] {
        var results: [UnOpInfo] = []
        // (T) -> T for all T in float types
        results += ["Abs", "Neg", "Ceil", "Floor", "Trunc", "Nearest", "Sqrt"].flatMap { op -> [UnOpInfo] in
            floatValueTypes.map { type -> UnOpInfo in
                let info = UnOpInfo(op: op, name: "\(type)\(op)", inputType: type, resultType: type)
                guard type == "f32", let accessor = f32Accessor(op: op, laneSafe: f32LaneSafeUnaryOps) else { return info }
                return info.using(input: accessor, result: accessor)
            }
        }
        // (f32) -> f64
        results += ["PromoteF32"].map { op -> UnOpInfo in
            UnOpInfo(op: op, name: "f64\(op)", inputType: "f32", resultType: "f64")
        }
        // (f64) -> f32
        results += ["DemoteF64"].map { op -> UnOpInfo in
            // The source is a single 64-bit value, so this cannot run two-lane; the
            // result still has to reach the slot without crossing to a GPR.
            UnOpInfo(op: op, name: "f32\(op)", inputType: "f64", resultType: "f32").using(result: "f32v")
        }
        return results
    }
    static let floatUnaryOps: [UnOpInfo] = buildFloatUnaryOps()

    // MARK: - Minor numeric instructions

    static let numericOtherInsts: [Instruction] = [
        // Numeric
        Instruction(name: "const32", documentation: "Assign a 32-bit constant to a register") {
            $0.field(name: "value", type: .UInt32)
            $0.field(name: "result", type: .LVReg)
        },
        Instruction(name: "const64", documentation: "Assign a 64-bit constant to a register") {
            $0.field(name: "value", type: .UntypedValue)
            $0.field(name: "result", type: .LLVReg)
        },
    ]

    // MARK: - Memory instructions

    struct LoadOpInfo {
        let type: String
        let op: String
        let loadAs: String
        let castToValue: String
        let isSigned: Bool
        let isFloatingPoint: Bool
        /// The raw behaviour of the handler: load `loadAs` from memory and widen it
        /// into the 64-bit stack slot. Unsigned loads always zero-extend, so the
        /// result type does not matter (`.i32`, `.i64`, `.rawF32` and `.rawF64` all
        /// zero-extend); signed loads sign-extend to the width of the result type.
        private var identitySuffix: String {
            "\(loadAs),\(isSigned ? "sext\(type)" : "zext")"
        }
        var instruction: Instruction {
            var inst = Instruction(name: "\(type)\(op)", documentation: "WebAssembly Core Instruction `\(type).\(VMGen.snakeCase(pascalCase: op))`",
                        mayThrow: false, useCurrentMemory: .read, immediateLayout: .load)
            inst.mayDispatchToTrap = true
            inst.handlerIdentity = "load(\(identitySuffix))"
            return inst
        }
        var atomicInstruction: Instruction {
            var inst = Instruction(name: "\(type)Atomic\(op)", documentation: "WebAssembly Core Instruction `\(type).atomic.\(VMGen.snakeCase(pascalCase: op))`",
                        mayThrow: false, useCurrentMemory: .read, immediateLayout: .load)
            inst.mayDispatchToTrap = true
            inst.handlerIdentity = "atomicLoad(\(identitySuffix))"
            return inst
        }
        /// The two-code-slot form used when the memory is 32-bit and the static offset
        /// fits in `UInt32`. See `ImmediateLayout.loadNarrow`.
        var narrowInstruction: Instruction {
            var inst = Instruction(name: "\(type)\(op)Narrow", documentation: "WebAssembly Core Instruction `\(type).\(VMGen.snakeCase(pascalCase: op))` on a 32-bit memory with a 32-bit offset",
                        mayThrow: false, useCurrentMemory: .read, immediateLayout: .loadNarrow)
            inst.mayDispatchToTrap = true
            inst.handlerIdentity = "loadNarrow(\(identitySuffix))"
            return inst
        }
        private func accDocumentation(_ shape: String) -> String {
            """
            `\(shape)`, on a 32-bit memory with a 32-bit offset

            An accumulator form of `\(type).\(VMGen.snakeCase(pascalCase: op))`
            (issue 012 stage 3): `ireg` is the integer accumulator, a value
            handed straight from the handler that produces it to the handler
            that consumes it instead of through a frame slot. Bounds checking,
            widening and trap behaviour are exactly those of the plain
            instruction; only the operand that travels in `ireg` moves.

            Only the two-code-slot ("narrow") encoding of issue 015 has these
            forms. Both the accumulator and the narrow encoding are emitted
            under direct threading only, so a 32-bit memory always takes this
            path and a 64-bit memory keeps the slot forms.
            """
        }

        /// `ireg = load(sp[pointer] + offset)`: the load at the *head* of a
        /// chain, whose result never reaches a frame slot.
        var toAccInstruction: Instruction {
            var inst = Instruction(
                name: "\(type)\(op)ToAcc", documentation: accDocumentation("ireg = load(sp[pointer] + offset)"),
                mayThrow: false, useCurrentMemory: .read, immediateLayout: .accMemoryPointer
            ).usingIreg(.write)
            inst.mayDispatchToTrap = true
            inst.handlerIdentity = "loadToAcc(\(identitySuffix))"
            return inst
        }

        /// `sp[result] = load(ireg + offset)`: the load at the *tail* of an
        /// address chain, which loads no pointer slot.
        var fromAccInstruction: Instruction {
            var inst = Instruction(
                name: "\(type)\(op)FromAcc", documentation: accDocumentation("sp[result] = load(ireg + offset)"),
                mayThrow: false, useCurrentMemory: .read, immediateLayout: .accMemoryResult
            ).usingIreg(.read)
            inst.mayDispatchToTrap = true
            inst.handlerIdentity = "loadFromAcc(\(identitySuffix))"
            return inst
        }

        /// `sp[result] = ireg = load(sp[pointer] + offset)`: the load whose
        /// result is needed both by the next instruction and by a later one
        /// (issue 031).
        ///
        /// `i32.load` is the single largest producer in the corpus census
        /// (5,063 adjacent sites), and most of them land in a local or feed two
        /// readers, so ``toAccInstruction`` -- which writes no slot -- cannot
        /// take them. Same immediate layout as ``narrowInstruction``: the
        /// translator rewinds the load and re-emits it with the same operand.
        var toAccAndSlotInstruction: Instruction {
            var inst = Instruction(
                name: "\(type)\(op)ToAccAndSlot",
                documentation: accDocumentation("sp[result] = ireg = load(sp[pointer] + offset)"),
                mayThrow: false, useCurrentMemory: .read, immediateLayout: .loadNarrow
            ).usingIreg(.write)
            inst.mayDispatchToTrap = true
            inst.handlerIdentity = "loadToAccAndSlot(\(identitySuffix))"
            return inst
        }

        /// `sp[copyDest] = sp[pointer] ; sp[result] = load(sp[pointer] + offset)`
        /// (issue 049): the narrow load with the `copyStack` that preceded it
        /// folded in.
        ///
        /// `copy dest <- src ; result = load(dest + off)` is 74.1 M dispatches
        /// in CoreMark -- 2.22% of all of them, and 98% of the whole
        /// copy-into-consumer census -- because it is `core_list_reverse`'s
        /// loop. The fused handler is the plain narrow load plus one `ldrsh` and
        /// one `str`: the value the copy moves is the very slot the load already
        /// read to build its guest address.
        var withCopyInstruction: Instruction {
            var inst = Instruction(
                name: "\(type)\(op)NarrowWithCopy",
                documentation: """
                    `sp[copyDest] = sp[pointer]`, then `\(type).\(VMGen.snakeCase(pascalCase: op))`, on a 32-bit memory

                    A `copyStack` folded into the load that consumes its result
                    (issue 049). The translator emits this only when the copy is
                    still the last instruction in the buffer, no label lets
                    control reach the load without having run it, and the load's
                    pointer operand is the copy's destination -- so reading the
                    copy's *source* instead is the same value, and the copy is
                    performed here. Bounds checking, widening and trap behaviour
                    are the plain instruction's; the copy happens before the
                    check, exactly as it did when it was its own instruction.
                    """,
                mayThrow: false, useCurrentMemory: .read, immediateLayout: .loadNarrowWithCopy
            )
            inst.mayDispatchToTrap = true
            inst.handlerIdentity = "loadNarrowWithCopy(\(identitySuffix))"
            return inst
        }

        /// `ireg = load(ireg + offset)`: a pointer-chase link, which touches no
        /// frame slot at all.
        var inAccInstruction: Instruction {
            var inst = Instruction(
                name: "\(type)\(op)InAcc", documentation: accDocumentation("ireg = load(ireg + offset)"),
                mayThrow: false, useCurrentMemory: .read, immediateLayout: .accMemoryOffset
            ).usingIreg(.write)
            inst.mayDispatchToTrap = true
            inst.handlerIdentity = "loadInAcc(\(identitySuffix))"
            return inst
        }
    }

    static let memoryLoadOps: [LoadOpInfo] = [
        ("i32", "Load", "UInt32", ".i32($0)", false, false),
        ("i64", "Load", "UInt64", ".i64($0)", false, false),
        ("f32", "Load", "UInt32", ".rawF32($0)", false, true),
        ("f64", "Load", "UInt64", ".rawF64($0)", false, true),
        ("i32", "Load8S", "Int8", ".init(signed: Int32($0))", true, false),
        ("i32", "Load8U", "UInt8", ".i32(UInt32($0))", false, false),
        ("i32", "Load16S", "Int16", ".init(signed: Int32($0))", true, false),
        ("i32", "Load16U", "UInt16", ".i32(UInt32($0))", false, false),
        ("i64", "Load8S", "Int8", ".init(signed: Int64($0))", true, false),
        ("i64", "Load8U", "UInt8", ".i64(UInt64($0))", false, false),
        ("i64", "Load16S", "Int16", ".init(signed: Int64($0))", true, false),
        ("i64", "Load16U", "UInt16", ".i64(UInt64($0))", false, false),
        ("i64", "Load32S", "Int32", ".init(signed: Int64($0))", true, false),
        ("i64", "Load32U", "UInt32", ".i64(UInt64($0))", false, false),
    ].map { (type, op, loadAs, castToValue, isSigned, isFloatingPoint) in
        return LoadOpInfo(type: type, op: op, loadAs: loadAs, castToValue: castToValue, isSigned: isSigned, isFloatingPoint: isFloatingPoint)
    }

    static let memoryAtomicLoadOps = memoryLoadOps.filter { !$0.isFloatingPoint && !$0.isSigned }

    struct StoreOpInfo {
        let type: String
        let op: String
        let castFromValue: String
        let isFloatingPoint: Bool
        /// The number of bits actually written to memory. Every store truncates the
        /// 64-bit stack slot to this width, so the width alone determines the code
        /// (`i32.store`, `f32.store` and `i64.store32` all store the low 32 bits).
        var storeWidth: Int {
            op == "Store" ? (type.hasSuffix("32") ? 32 : 64) : Int(op.dropFirst("Store".count))!
        }
        var instruction: Instruction {
            var inst = Instruction(name: "\(type)\(op)", documentation: "WebAssembly Core Instruction `\(type).\(VMGen.snakeCase(pascalCase: op))`",
                        mayThrow: false, useCurrentMemory: .read, immediateLayout: .store)
            inst.mayDispatchToTrap = true
            inst.handlerIdentity = "store(\(storeWidth))"
            return inst
        }
        var atomicInstruction: Instruction {
            var inst = Instruction(name: "\(type)Atomic\(op)", documentation: "WebAssembly Core Instruction `\(type).atomic.\(VMGen.snakeCase(pascalCase: op))`",
                        mayThrow: false, useCurrentMemory: .read, immediateLayout: .store)
            inst.mayDispatchToTrap = true
            inst.handlerIdentity = "atomicStore(\(storeWidth))"
            return inst
        }
        /// The two-code-slot form used when the memory is 32-bit and the static offset
        /// fits in `UInt32`. See `ImmediateLayout.storeNarrow`.
        var narrowInstruction: Instruction {
            var inst = Instruction(name: "\(type)\(op)Narrow", documentation: "WebAssembly Core Instruction `\(type).\(VMGen.snakeCase(pascalCase: op))` on a 32-bit memory with a 32-bit offset",
                        mayThrow: false, useCurrentMemory: .read, immediateLayout: .storeNarrow)
            inst.mayDispatchToTrap = true
            inst.handlerIdentity = "storeNarrow(\(storeWidth))"
            return inst
        }
        private func accDocumentation(_ shape: String) -> String {
            """
            `\(shape)`, on a 32-bit memory with a 32-bit offset

            An accumulator form of `\(type).\(VMGen.snakeCase(pascalCase: op))`
            (issue 012 stage 3). See the load forms for the shared rationale.
            """
        }

        /// `store(sp[pointer] + offset) = ireg`: the *value* arrives in the
        /// accumulator, so the handler loads no value slot.
        var fromAccInstruction: Instruction {
            var inst = Instruction(
                name: "\(type)\(op)FromAcc", documentation: accDocumentation("store(sp[pointer] + offset) = ireg"),
                mayThrow: false, useCurrentMemory: .read, immediateLayout: .accMemoryPointer
            ).usingIreg(.read)
            inst.mayDispatchToTrap = true
            inst.handlerIdentity = "storeFromAcc(\(storeWidth))"
            return inst
        }

        /// `store(ireg + offset) = sp[value]`: the *address* arrives in the
        /// accumulator, so the handler loads no pointer slot.
        var addrFromAccInstruction: Instruction {
            var inst = Instruction(
                name: "\(type)\(op)AddrFromAcc", documentation: accDocumentation("store(ireg + offset) = sp[value]"),
                mayThrow: false, useCurrentMemory: .read, immediateLayout: .accMemoryValue
            ).usingIreg(.read)
            inst.mayDispatchToTrap = true
            inst.handlerIdentity = "storeAddrFromAcc(\(storeWidth))"
            return inst
        }
    }
    static let memoryStoreOps: [StoreOpInfo] = [
        ("i32", "Store", "$0.i32", false),
        ("i64", "Store", "$0.i64", false),
        ("f32", "Store", "$0.rawF32", true),
        ("f64", "Store", "$0.rawF64", true),
        ("i32", "Store8", "UInt8(truncatingIfNeeded: $0.i32)", false),
        ("i32", "Store16", "UInt16(truncatingIfNeeded: $0.i32)", false),
        ("i64", "Store8", "UInt8(truncatingIfNeeded: $0.i64)", false),
        ("i64", "Store16", "UInt16(truncatingIfNeeded: $0.i64)", false),
        ("i64", "Store32", "UInt32(truncatingIfNeeded: $0.i64)", false),
    ].map { (type, op, castFromValue, isFloatingPoint) in
        return StoreOpInfo(type: type, op: op, castFromValue: castFromValue, isFloatingPoint: isFloatingPoint)
    }
    static let memoryAtomicStoreOps = memoryStoreOps.filter { !$0.isFloatingPoint }
    static let memoryLoadStoreInsts: [Instruction] = memoryLoadOps.map(\.instruction) + memoryStoreOps.map(\.instruction)
    /// The two-code-slot forms of the loads and stores, for a 32-bit memory with a
    /// `UInt32` offset. The translator picks between these and the wide forms.
    static let memoryLoadStoreNarrowInsts: [Instruction] = memoryLoadOps.map(\.narrowInstruction) + memoryStoreOps.map(\.narrowInstruction)
    /// The accumulator forms of the narrow loads and stores (issue 012 stage 3),
    /// grouped so that each family is a contiguous run of opcode IDs.
    static let memoryAccInsts: [Instruction] =
        memoryLoadOps.map(\.toAccInstruction)
        + memoryLoadOps.map(\.fromAccInstruction)
        + memoryLoadOps.map(\.inAccInstruction)
        + memoryStoreOps.map(\.fromAccInstruction)
        + memoryStoreOps.map(\.addrFromAccInstruction)
    static let memoryAtomicInsts: [Instruction] = memoryAtomicLoadOps.map(\.atomicInstruction) + memoryAtomicStoreOps.map(\.atomicInstruction)

    // MARK: - Atomic RMW Operations

    struct RmwOpInfo {
        let type: String
        let op: String
        let size: String?
        let castFromValue: String
        let castToValue: String
        var instruction: Instruction {
            let name: String
            if let size = size {
                name = "\(type)AtomicRmw\(size)\(op)U"
            } else {
                name = "\(type)AtomicRmw\(op)"
            }
            let doc: String
            if let size = size {
                doc = "WebAssembly Core Instruction `\(type).atomic.rmw\(size).\(VMGen.snakeCase(pascalCase: op))_u`"
            } else {
                doc = "WebAssembly Core Instruction `\(type).atomic.rmw.\(VMGen.snakeCase(pascalCase: op))`"
            }
            var inst = Instruction(name: name, documentation: doc,
                        mayThrow: false, useCurrentMemory: .read, immediateLayout: .rmw)
            inst.mayDispatchToTrap = true
            // The handler truncates the operand to `accessWidth` bits, applies the
            // atomic operation and zero-extends the old value back into the slot, so
            // the operation and the access width fully determine the code
            // (`i32.atomic.rmw.add` and `i64.atomic.rmw32.add_u` are the same).
            inst.handlerIdentity = "rmw(\(op),\(size ?? (type == "i32" ? "32" : "64")))"
            return inst
        }
    }

    static let atomicRmwOps: [RmwOpInfo] = [
        ("i32", "Add", nil, "$0.i32", ".i32($0)", false),
        ("i64", "Add", nil, "$0.i64", ".i64($0)", false),
        ("i32", "Sub", nil, "$0.i32", ".i32($0)", false),
        ("i64", "Sub", nil, "$0.i64", ".i64($0)", false),
        ("i32", "And", nil, "$0.i32", ".i32($0)", false),
        ("i64", "And", nil, "$0.i64", ".i64($0)", false),
        ("i32", "Or", nil, "$0.i32", ".i32($0)", false),
        ("i64", "Or", nil, "$0.i64", ".i64($0)", false),
        ("i32", "Xor", nil, "$0.i32", ".i32($0)", false),
        ("i64", "Xor", nil, "$0.i64", ".i64($0)", false),
        ("i32", "Xchg", nil, "$0.i32", ".i32($0)", false),
        ("i64", "Xchg", nil, "$0.i64", ".i64($0)", false),
    ].map { (type, op, size, castFromValue, castToValue, _) in
        return RmwOpInfo(type: type, op: op, size: size, castFromValue: castFromValue, castToValue: castToValue)
    }

    static let atomicRmw8Ops: [RmwOpInfo] = [
        ("i32", "Add", "8", "UInt8(truncatingIfNeeded: $0.i32)", ".i32(UInt32($0))", false),
        ("i64", "Add", "8", "UInt8(truncatingIfNeeded: $0.i64)", ".i64(UInt64($0))", false),
        ("i32", "Sub", "8", "UInt8(truncatingIfNeeded: $0.i32)", ".i32(UInt32($0))", false),
        ("i64", "Sub", "8", "UInt8(truncatingIfNeeded: $0.i64)", ".i64(UInt64($0))", false),
        ("i32", "And", "8", "UInt8(truncatingIfNeeded: $0.i32)", ".i32(UInt32($0))", false),
        ("i64", "And", "8", "UInt8(truncatingIfNeeded: $0.i64)", ".i64(UInt64($0))", false),
        ("i32", "Or", "8", "UInt8(truncatingIfNeeded: $0.i32)", ".i32(UInt32($0))", false),
        ("i64", "Or", "8", "UInt8(truncatingIfNeeded: $0.i64)", ".i64(UInt64($0))", false),
        ("i32", "Xor", "8", "UInt8(truncatingIfNeeded: $0.i32)", ".i32(UInt32($0))", false),
        ("i64", "Xor", "8", "UInt8(truncatingIfNeeded: $0.i64)", ".i64(UInt64($0))", false),
        ("i32", "Xchg", "8", "UInt8(truncatingIfNeeded: $0.i32)", ".i32(UInt32($0))", false),
        ("i64", "Xchg", "8", "UInt8(truncatingIfNeeded: $0.i64)", ".i64(UInt64($0))", false),
    ].map { (type, op, size, castFromValue, castToValue, _) in
        return RmwOpInfo(type: type, op: op, size: size, castFromValue: castFromValue, castToValue: castToValue)
    }

    static let atomicRmw16Ops: [RmwOpInfo] = [
        ("i32", "Add", "16", "UInt16(truncatingIfNeeded: $0.i32)", ".i32(UInt32($0))", false),
        ("i64", "Add", "16", "UInt16(truncatingIfNeeded: $0.i64)", ".i64(UInt64($0))", false),
        ("i32", "Sub", "16", "UInt16(truncatingIfNeeded: $0.i32)", ".i32(UInt32($0))", false),
        ("i64", "Sub", "16", "UInt16(truncatingIfNeeded: $0.i64)", ".i64(UInt64($0))", false),
        ("i32", "And", "16", "UInt16(truncatingIfNeeded: $0.i32)", ".i32(UInt32($0))", false),
        ("i64", "And", "16", "UInt16(truncatingIfNeeded: $0.i64)", ".i64(UInt64($0))", false),
        ("i32", "Or", "16", "UInt16(truncatingIfNeeded: $0.i32)", ".i32(UInt32($0))", false),
        ("i64", "Or", "16", "UInt16(truncatingIfNeeded: $0.i64)", ".i64(UInt64($0))", false),
        ("i32", "Xor", "16", "UInt16(truncatingIfNeeded: $0.i32)", ".i32(UInt32($0))", false),
        ("i64", "Xor", "16", "UInt16(truncatingIfNeeded: $0.i64)", ".i64(UInt64($0))", false),
        ("i32", "Xchg", "16", "UInt16(truncatingIfNeeded: $0.i32)", ".i32(UInt32($0))", false),
        ("i64", "Xchg", "16", "UInt16(truncatingIfNeeded: $0.i64)", ".i64(UInt64($0))", false),
    ].map { (type, op, size, castFromValue, castToValue, _) in
        return RmwOpInfo(type: type, op: op, size: size, castFromValue: castFromValue, castToValue: castToValue)
    }

    static let atomicRmw32Ops: [RmwOpInfo] = [
        ("i64", "Add", "32", "UInt32(truncatingIfNeeded: $0.i64)", ".i64(UInt64($0))", false),
        ("i64", "Sub", "32", "UInt32(truncatingIfNeeded: $0.i64)", ".i64(UInt64($0))", false),
        ("i64", "And", "32", "UInt32(truncatingIfNeeded: $0.i64)", ".i64(UInt64($0))", false),
        ("i64", "Or", "32", "UInt32(truncatingIfNeeded: $0.i64)", ".i64(UInt64($0))", false),
        ("i64", "Xor", "32", "UInt32(truncatingIfNeeded: $0.i64)", ".i64(UInt64($0))", false),
        ("i64", "Xchg", "32", "UInt32(truncatingIfNeeded: $0.i64)", ".i64(UInt64($0))", false),
    ].map { (type, op, size, castFromValue, castToValue, _) in
        return RmwOpInfo(type: type, op: op, size: size, castFromValue: castFromValue, castToValue: castToValue)
    }

    /// The compare-exchange instructions, as (instruction name, WebAssembly name, accessed width).
    /// Like the other RMW handlers, the accessed width alone determines the machine code.
    static let atomicCmpxchgOps: [Instruction] = [
        ("i32AtomicRmwCmpxchg", "i32.atomic.rmw.cmpxchg", 32),
        ("i64AtomicRmwCmpxchg", "i64.atomic.rmw.cmpxchg", 64),
        ("i32AtomicRmw8CmpxchgU", "i32.atomic.rmw8.cmpxchg_u", 8),
        ("i32AtomicRmw16CmpxchgU", "i32.atomic.rmw16.cmpxchg_u", 16),
        ("i64AtomicRmw8CmpxchgU", "i64.atomic.rmw8.cmpxchg_u", 8),
        ("i64AtomicRmw16CmpxchgU", "i64.atomic.rmw16.cmpxchg_u", 16),
        ("i64AtomicRmw32CmpxchgU", "i64.atomic.rmw32.cmpxchg_u", 32),
    ].map { (name, wasmName, width) in
        var inst = Instruction(name: name, documentation: "WebAssembly Core Instruction `\(wasmName)`",
                    mayThrow: false, useCurrentMemory: .read, immediateLayout: .cmpxchg)
        inst.mayDispatchToTrap = true
        inst.handlerIdentity = "rmw(Cmpxchg,\(width))"
        return inst
    }

    /// Pseudo-instructions that raise a memory trap.
    ///
    /// They are never emitted into an instruction sequence. The memory load/store and
    /// atomic handlers dispatch to them -- by returning their head slot as the "next"
    /// instruction -- instead of throwing. That keeps the out-of-bounds path a tail call
    /// (`b`) with no live state, so the fast path needs no native frame at all; a `throw`
    /// out of the handler body would be a `bl` and force a prologue/epilogue onto every
    /// load and store. See `.track/issues/015`.
    static let memoryTrapInsts: [Instruction] = [
        Instruction(name: "memoryOutOfBoundsTrap", documentation: "Raise `Trap(.memoryOutOfBounds)`. Dispatched to by the memory handlers; never emitted.", mayThrow: true),
        Instruction(name: "unalignedAtomicTrap", documentation: "Raise `Trap(.unalignedAtomic)`. Dispatched to by the atomic handlers; never emitted.", mayThrow: true),
    ].map {
        var inst = $0
        inst.isTrapPseudoInstruction = true
        return inst
    }

    /// Pseudo-instructions that raise a float-to-integer conversion trap, for the same
    /// reason as ``memoryTrapInsts``: a `throw` out of a `trunc` handler is a `bl`, and
    /// the frame it forces cost those handlers 33 instructions each.
    static let conversionTrapInsts: [Instruction] = [
        Instruction(name: "invalidConversionTrap", documentation: "Raise `Trap(.invalidConversionToInteger)`. Dispatched to by the `trunc` handlers; never emitted.", mayThrow: true),
        Instruction(name: "integerOverflowTrap", documentation: "Raise `Trap(.integerOverflow)`. Dispatched to by the `trunc` handlers; never emitted.", mayThrow: true),
    ].map {
        var inst = $0
        inst.isTrapPseudoInstruction = true
        return inst
    }

    static let atomicWaitNotifyInsts: [Instruction] = [
        Instruction(name: "memoryAtomicWait32", documentation: "WebAssembly Core Instruction `memory.atomic.wait32`",
                    mayThrow: true, useCurrentMemory: .read, immediateLayout: .atomicWait),
        Instruction(name: "memoryAtomicWait64", documentation: "WebAssembly Core Instruction `memory.atomic.wait64`",
                    mayThrow: true, useCurrentMemory: .read, immediateLayout: .atomicWait),
        Instruction(name: "memoryAtomicNotify", documentation: "WebAssembly Core Instruction `memory.atomic.notify`",
                    mayThrow: true, useCurrentMemory: .read, immediateLayout: .atomicNotify),
        Instruction(name: "atomicFence", documentation: "WebAssembly Core Instruction `atomic.fence`"),
    ]
    static let memoryOpInsts: [Instruction] = [
        Instruction(name: "memorySize", documentation: "WebAssembly Core Instruction `memory.size`") {
            $0.field(name: "memoryIndex", type: .MemoryIndex)
            $0.field(name: "result", type: .LVReg)
        },
        Instruction(name: "memoryGrow", documentation: "WebAssembly Core Instruction `memory.grow`", mayThrow: true, useCurrentMemory: .write) {
            $0.field(name: "result", type: .VReg)
            $0.field(name: "delta", type: .VReg)
            $0.field(name: "memory", type: .MemoryIndex)
        },
        Instruction(name: "memoryInit", documentation: "WebAssembly Core Instruction `memory.init`", mayThrow: true) {
            $0.field(name: "segmentIndex", type: .UInt32)
            $0.field(name: "destOffset", type: .VReg)
            $0.field(name: "sourceOffset", type: .VReg)
            $0.field(name: "size", type: .VReg)
        },
        Instruction(name: "memoryDataDrop", documentation: "WebAssembly Core Instruction `memory.drop`") {
            $0.field(name: "segmentIndex", type: .UInt32)
        },
        Instruction(name: "memoryCopy", documentation: "WebAssembly Core Instruction `memory.copy`", mayThrow: true) {
            $0.field(name: "destOffset", type: .VReg)
            $0.field(name: "sourceOffset", type: .VReg)
            $0.field(name: "size", type: .LVReg)
        },
        Instruction(name: "memoryFill", documentation: "WebAssembly Core Instruction `memory.fill`", mayThrow: true) {
            $0.field(name: "destOffset", type: .VReg)
            $0.field(name: "value", type: .VReg)
            $0.field(name: "size", type: .LVReg)
        },
    ]

    // MARK: - Misc instructions

    static let miscInsts: [Instruction] = [
        // Parametric
        // `onTrue` sits at byte offset 0 on purpose (issue 040). The handler
        // picks a *register* with a `csel` and loads once; if both candidates
        // were extracted with a shift, InstCombine's `foldSelectOpOp` would
        // rewrite `select(c, w >> a, w >> b)` into `w >> select(c, a, b)` and
        // codegen a two-`mov` variable shift. The field at offset 0 needs no
        // shift at all, so the two select arms are not the same operation and
        // the fold does not fire: the handler gets `lsr`+`csel`+`sxth` and a
        // plain `[x0, xN]` load.
        Instruction(name: "select", documentation: "WebAssembly Core Instruction `select`") {
            $0.field(name: "result", type: .VReg)
            $0.field(name: "condition", type: .VReg)
            $0.field(name: "onTrue", type: .VReg)
            $0.field(name: "onFalse", type: .VReg)
            $0.pack("onTrue", "condition", "result", "onFalse")
        },
        // Reference
        Instruction(name: "refNull", documentation: "WebAssembly Core Instruction `ref.null`") {
            $0.field(name: "result", type: .VReg)
            $0.field(name: "rawType", type: .UInt8)
        },
        Instruction(name: "refIsNull", documentation: "WebAssembly Core Instruction `ref.is_null`") {
            $0.field(name: "value", type: .LVReg)
            $0.field(name: "result", type: .LVReg)
        },
        Instruction(name: "refFunc", documentation: "WebAssembly Core Instruction `ref.func`") {
            $0.field(name: "index", type: .FunctionIndex)
            $0.field(name: "result", type: .LVReg)
        },
        // Table
        Instruction(name: "tableGet", documentation: "WebAssembly Core Instruction `table.get`", mayThrow: true) {
            $0.field(name: "index", type: .VReg)
            $0.field(name: "result", type: .VReg)
            $0.field(name: "tableIndex", type: .UInt32)
        },
        Instruction(name: "tableSet", documentation: "WebAssembly Core Instruction `table.set`", mayThrow: true) {
            $0.field(name: "index", type: .VReg)
            $0.field(name: "value", type: .VReg)
            $0.field(name: "tableIndex", type: .UInt32)
        },
        Instruction(name: "tableSize", documentation: "WebAssembly Core Instruction `table.size`") {
            $0.field(name: "tableIndex", type: .UInt32)
            $0.field(name: "result", type: .LVReg)
        },
        Instruction(name: "tableGrow", documentation: "WebAssembly Core Instruction `table.grow`", mayThrow: true) {
            $0.field(name: "tableIndex", type: .UInt32)
            $0.field(name: "result", type: .VReg)
            $0.field(name: "delta", type: .VReg)
            $0.field(name: "value", type: .VReg)
        },
        Instruction(name: "tableFill", documentation: "WebAssembly Core Instruction `table.fill`", mayThrow: true) {
            $0.field(name: "tableIndex", type: .UInt32)
            $0.field(name: "destOffset", type: .VReg)
            $0.field(name: "value", type: .VReg)
            $0.field(name: "size", type: .VReg)
        },
        Instruction(name: "tableCopy", documentation: "WebAssembly Core Instruction `table.copy`", mayThrow: true) {
            $0.field(name: "sourceIndex", type: .UInt32)
            $0.field(name: "destIndex", type: .UInt32)
            $0.field(name: "destOffset", type: .VReg)
            $0.field(name: "sourceOffset", type: .VReg)
            $0.field(name: "size", type: .VReg)
        },
        Instruction(name: "tableInit", documentation: "WebAssembly Core Instruction `table.init`", mayThrow: true) {
            $0.field(name: "tableIndex", type: .UInt32)
            $0.field(name: "segmentIndex", type: .UInt32)
            $0.field(name: "destOffset", type: .VReg)
            $0.field(name: "sourceOffset", type: .VReg)
            $0.field(name: "size", type: .VReg)
        },
        Instruction(name: "tableElementDrop", documentation: "WebAssembly Core Instruction `table.drop`") {
            $0.field(name: "index", type: .ElementIndex)
        },
        // Profiling
        Instruction(name: "onEnter", documentation: "Intercept the entry of a function", immediate: "OnEnterOperand"),
        Instruction(name: "onExit", documentation: "Intercept the exit of a function", immediate: "OnExitOperand"),

        // Debugging
        Instruction(name: "breakpoint",
            documentation: """
            Stop the VM on this instruction as a breakpoint

            This instruction is used in debugging scenarios.
            """,
            isControl: true, mayThrow: true, mayUpdateFrame: true
        ),
    ]

    // MARK: - Exception handling instructions

    static let exceptionHandlingInsts: [Instruction] = [
        Instruction(name: "throwTag", documentation: "WebAssembly Exception Handling `throw`",
                    isControl: true, mayThrow: true) {
            $0.field(name: "tagIndex", type: .UInt32)
            $0.field(name: "payloadBase", type: .VReg)
        },
        Instruction(name: "throwRef", documentation: "WebAssembly Exception Handling `throw_ref`",
                    isControl: true, mayThrow: true) {
            $0.field(name: "exnRef", type: .VReg)
        },
        Instruction(name: "catchHandlers", documentation: "Register exception handlers for a `try_table` block",
                    isControl: true) {
            $0.field(name: "rawBaseAddress", type: .UInt64)
            $0.field(name: "count", type: .UInt16)
        },
        Instruction(name: "catchHandlersEnd", documentation: "Unregister exception handlers for a `try_table` block") {
            $0.field(name: "count", type: .UInt16)
        },
    ]

    // MARK: - Fused compare + branch instructions

    /// The integer comparison operators that have a fused compare+branch form.
    ///
    /// Only integer comparisons are fused: the complement of an integer
    /// comparison is another integer comparison, so a `br_if_not` on a compare
    /// can be expressed by flipping the operator. Float comparisons have no such
    /// complement because of NaN, so they are left unfused.
    static let brIfCmpOps = [
        "Eq", "Ne", "LtS", "LtU", "GtS", "GtU", "LeS", "LeU", "GeS", "GeU",
    ]

    static func buildBrIfCmpInsts() -> [Instruction] {
        var results: [Instruction] = []
        for type in intValueTypes {
            for op in brIfCmpOps {
                let typeName = type.uppercased()
                results.append(
                    Instruction(
                        name: "brIf\(typeName)\(op)",
                        documentation: """
                            Conditional pc-relative branch if `\(type).\(VMGen.snakeCase(pascalCase: op))` holds

                            Fused form of `\(type).\(VMGen.snakeCase(pascalCase: op))` followed by `br_if`.
                            """,
                        isControl: true, mayUpdateFrame: false,
                        immediateLayout: .brIfCmpOperand
                    )
                )
            }
        }
        return results
    }

    static let brIfCmpInsts: [Instruction] = buildBrIfCmpInsts()

    // MARK: - Fused float compare + branch instructions

    /// The fused float compare+branch opcodes, as `(suffix, predicate)` pairs.
    ///
    /// The branch polarity is part of the opcode rather than something the
    /// translator derives by flipping the predicate: NaN makes `!(a < b)`
    /// different from `a >= b`, so a `br_if_not` on `f64.lt` cannot be
    /// expressed as a `br_if` on any float comparison.
    ///
    /// Six per float type, not twelve, because two of the twelve are exact
    /// duplicates of another entry rather than genuinely new predicates:
    ///
    /// - `ne` **is** the exact complement of `eq`, NaN included, so the
    ///   `ifFalse` polarity of `eq` is `brIf*Ne` and the `ifFalse` polarity of
    ///   `ne` is `brIf*Eq`. Spelling those as separate `brIfNot*Eq` /
    ///   `brIfNot*Ne` opcodes would give two pairs of bit-identical handler
    ///   bodies, which LLVM's function merging pass folds into a `b <other>`
    ///   thunk -- one extra taken branch per dispatch (see
    ///   ``Instruction/handlerIdentity`` and issue 013). Control instructions
    ///   must not share a handler, so the duplicates are simply not created.
    /// - `gt`/`ge` are `lt`/`le` with the operands swapped (`a > b` is `b < a`
    ///   for IEEE-754, and both are false when either operand is NaN), which is
    ///   what wasmi does too.
    static let brIfFCmpOps: [(suffix: String, predicate: String)] = [
        ("Eq", "a == b"),
        ("Ne", "a != b"),
        ("Lt", "a < b"),
        ("Le", "a <= b"),
        ("NotLt", "!(a < b)"),
        ("NotLe", "!(a <= b)"),
    ]

    /// The opcode name of a fused float compare+branch.
    ///
    /// `NotLt`/`NotLe` are spelled `brIfNot<T>Lt` / `brIfNot<T>Le` so that the
    /// name says "branch if not less than" rather than "branch if not-less-than".
    static func brIfFCmpName(type: String, suffix: String) -> String {
        let typeName = type.uppercased()
        if suffix.hasPrefix("Not") {
            return "brIfNot\(typeName)\(suffix.dropFirst(3))"
        }
        return "brIf\(typeName)\(suffix)"
    }

    static func buildBrIfFCmpInsts() -> [Instruction] {
        var results: [Instruction] = []
        for type in floatValueTypes {
            for (suffix, predicate) in brIfFCmpOps {
                results.append(
                    Instruction(
                        name: brIfFCmpName(type: type, suffix: suffix),
                        documentation: """
                            Conditional pc-relative branch if `\(predicate)` holds for `\(type)` operands

                            Fused form of a `\(type)` comparison followed by a conditional
                            branch. NaN falls on the side the polarity in the opcode name
                            says: an unordered comparison is false, so `\(predicate)` is
                            \(predicate.hasPrefix("!") || suffix == "Ne" ? "true" : "false") when either operand is NaN.
                            """,
                        isControl: true, mayUpdateFrame: false,
                        immediateLayout: .brIfCmpOperand
                    )
                )
            }
        }
        return results
    }

    static let brIfFCmpInsts: [Instruction] = buildBrIfFCmpInsts()

    // MARK: - Fused bit-test + branch instructions

    /// The fused `and`+branch opcodes: branch on `(lhs & rhs) != 0` / `== 0`.
    ///
    /// LLVM lowers every "is this bit set" test -- bitset reads, flag checks,
    /// hashbrown control-byte matches -- to `i32.and` followed by `br_if`, and
    /// the `and`'s result is a value-stack temporary the branch immediately
    /// pops. Fusing the pair removes a store, a load and a dispatch, exactly as
    /// the compare+branch forms do (wasmi has the same family,
    /// `branch_i32_{and,not_and}`).
    ///
    /// Both polarities are real opcodes rather than one opcode plus a
    /// translator-side complement: unlike a comparison, the complement of
    /// `(x & y) != 0` is not another `and` test, it is the same test with the
    /// branch inverted. Each handler is `tst` plus one real conditional branch.
    ///
    /// The 64-bit forms exist because `brIf`/`brIfNot` read only the low 32
    /// bits of the condition slot (`sp[i32:]`), so they cannot stand in for a
    /// 64-bit bit test: `0x1_0000_0000 & 0x1_0000_0000` is non-zero yet has a
    /// zero low half.
    static func buildBrIfAndInsts() -> [Instruction] {
        var results: [Instruction] = []
        for type in intValueTypes {
            let typeName = type.uppercased()
            for negated in [false, true] {
                let predicate = negated ? "(lhs & rhs) == 0" : "(lhs & rhs) != 0"
                results.append(
                    Instruction(
                        name: negated ? "brIfNot\(typeName)And" : "brIf\(typeName)And",
                        documentation: """
                            Conditional pc-relative branch if `\(predicate)` for `\(type)` operands

                            Fused form of `\(type).and` followed by \
                            `\(negated ? "br_if_not" : "br_if")`.
                            """,
                        isControl: true, mayUpdateFrame: false,
                        immediateLayout: .brIfCmpOperand
                    )
                )
            }
        }
        return results
    }

    static let brIfAndInsts: [Instruction] = buildBrIfAndInsts()

    /// The immediate-operand counterpart of ``brIfAndInsts``: the mask is baked
    /// into the instruction rather than read from a constant-pool slot.
    ///
    /// A bit test is almost always against a *constant* mask, so without these
    /// the immediate-operand `and` (issue 003) and the fused bit-test branch
    /// (issue 023) would exclude each other.
    static func buildBrIfAndImmInsts() -> [Instruction] {
        var results: [Instruction] = []
        for type in intValueTypes {
            let typeName = type.uppercased()
            for negated in [false, true] {
                let predicate = negated ? "(lhs & imm) == 0" : "(lhs & imm) != 0"
                results.append(
                    Instruction(
                        name: negated ? "brIfNot\(typeName)AndImm" : "brIf\(typeName)AndImm",
                        documentation: """
                            Conditional pc-relative branch if `\(predicate)` for `\(type)` operands

                            Fused form of `\(type).and` with a constant mask followed by \
                            `\(negated ? "br_if_not" : "br_if")`.
                            """,
                        isControl: true, mayUpdateFrame: false,
                        immediateLayout: .brIfCmpImmOperand
                    )
                )
            }
        }
        return results
    }

    static let brIfAndImmInsts: [Instruction] = buildBrIfAndImmInsts()

    // MARK: - Immediate-operand integer instructions

    /// One of the integer arithmetic / bitwise / shift operations that has an
    /// immediate-operand form, where the right operand is a constant baked into
    /// the instruction instead of a constant-pool slot read back from the frame.
    ///
    /// Measured over the 20 wasmi-benchmarks modules, 60.7% of all two-operand
    /// integer instructions (1,119,181 of 1,844,708) take a constant-pool
    /// operand; the constant is on the *right* in 97.9% of them, which is why
    /// only a right-immediate form exists (the translator swaps a commutative
    /// operation's operands, and flips a comparison's predicate, to reach it).
    ///
    /// **`Sub` is deliberately absent.** `x - c` is canonicalised to
    /// `x + (-c)` in the translator, exactly as wasmi does, which halves the
    /// arithmetic opcode count. The negation is done on the wrapping unsigned
    /// bit pattern, so it is exact for every constant including `Int32.min`.
    struct IntImmOpInfo {
        /// `i32` or `i64`.
        let type: String
        /// The operation, in `Add`/`ShrU`/`LtS` spelling.
        let op: String
        /// `i32` for comparisons (which produce a boolean), `type` otherwise.
        let resultType: String

        var name: String { "\(type)\(op)Imm" }
        var toAccName: String { "\(type)\(op)ImmToAcc" }
        var toAccAndSlotName: String { "\(type)\(op)ImmToAccAndSlot" }

        var instruction: Instruction {
            Instruction(
                name: name,
                documentation: """
                    `\(type).\(VMGen.snakeCase(pascalCase: op))` with a constant right operand

                    Immediate-operand form of `\(type).\(VMGen.snakeCase(pascalCase: op))`: the right
                    operand is a 32-bit immediate\(type == "i64" ? ", sign-extended to 64 bits" : "")
                    carried in the instruction instead of a constant-pool slot,
                    which removes one stack load per execution and one slot from
                    the frame's constant pool.
                    """,
                immediateLayout: .binaryImm
            )
        }
    }

    /// The arithmetic, bitwise and shift operations with an immediate form.
    static let intBinImmOps = [
        "Add", "Mul", "And", "Or", "Xor", "Shl", "ShrS", "ShrU", "Rotl", "Rotr",
    ]

    /// The accumulator-producing form of an immediate-operand arithmetic
    /// instruction (`i32AddImmToAcc`): `ireg = sp[lhs] <op> imm`.
    ///
    /// See ``ImmediateLayout/accBinaryImm`` for why only this one form exists.
    /// Comparisons have none: their result is a boolean the accumulator chain
    /// does not carry.
    static func accImmInstruction(_ info: IntImmOpInfo) -> Instruction {
        Instruction(
            name: info.toAccName,
            documentation: """
                `ireg = x \(VMGen.snakeCase(pascalCase: info.op)) imm`, on `\(info.type)` operands

                The accumulator-producing form of `\(info.name)`: the constant
                stays in the instruction and the result is handed to the next
                handler in `ireg` instead of through a frame slot, so the
                handler has neither an operand load nor a result store.
                """,
            immediateLayout: .accBinaryImm
        ).usingIreg(.write)
    }

    /// `sp[result] = ireg = sp[lhs] <op> imm` (issue 031): the immediate-operand
    /// arithmetic whose result is needed both by the next instruction and by a
    /// later one.
    ///
    /// The commonest shape in the corpus by a distance: a loop counter or an
    /// index living in a local, bumped by a constant, and read by the branch
    /// that closes the loop. Same immediate layout as ``IntImmOpInfo/instruction``,
    /// so the rewind re-emits the same operand struct.
    static func accImmAndSlotInstruction(_ info: IntImmOpInfo) -> Instruction {
        Instruction(
            name: info.toAccAndSlotName,
            documentation: """
                `result = ireg = x \(VMGen.snakeCase(pascalCase: info.op)) imm`, on `\(info.type)` operands

                The "slot and accumulator" form of `\(info.name)` (issue 031):
                the result is written to its frame slot for whoever reads it
                later *and* handed to the next handler in `ireg`, which is one
                `str` more than `\(info.toAccName)` and one operand load less
                for the consumer.
                """,
            immediateLayout: .binaryImm
        ).usingIreg(.write)
    }

    static let intBinImmInsts: [IntImmOpInfo] = {
        var results: [IntImmOpInfo] = []
        for type in intValueTypes {
            for op in intBinImmOps {
                results.append(IntImmOpInfo(type: type, op: op, resultType: type))
            }
        }
        return results
    }()

    /// The comparisons with an immediate form. Same set as ``brIfCmpOps``, so
    /// that every fused compare+branch has a standalone counterpart for the
    /// cases where the boolean is not consumed by a branch.
    static let intCmpImmInsts: [IntImmOpInfo] = {
        var results: [IntImmOpInfo] = []
        for type in intValueTypes {
            for op in brIfCmpOps {
                results.append(IntImmOpInfo(type: type, op: op, resultType: "i32"))
            }
        }
        return results
    }()

    /// The fused "compare against a constant, then branch" instructions.
    ///
    /// The counterpart of ``brIfCmpInsts`` for the case where the comparison's
    /// right operand is a constant: `<cmp>Imm` + `br_if` becomes one
    /// instruction. Like the register-register fused branches these have no
    /// `brIfNot` variants -- the translator flips the predicate instead.
    static func buildBrIfCmpImmInsts() -> [Instruction] {
        var results: [Instruction] = []
        for type in intValueTypes {
            for op in brIfCmpOps {
                let typeName = type.uppercased()
                results.append(
                    Instruction(
                        name: "brIf\(typeName)\(op)Imm",
                        documentation: """
                            Conditional pc-relative branch if `\(type).\(VMGen.snakeCase(pascalCase: op))` against a constant holds

                            Fused form of `\(type).\(VMGen.snakeCase(pascalCase: op))` with a constant
                            right operand followed by `br_if`.
                            """,
                        isControl: true, mayUpdateFrame: false,
                        immediateLayout: .brIfCmpImmOperand
                    )
                )
            }
        }
        return results
    }

    static let brIfCmpImmInsts: [Instruction] = buildBrIfCmpImmInsts()

    // MARK: - `select` with a comparison condition (issue 049)

    /// The comparison predicates that get a fused `select` opcode with
    /// *register* operands.
    ///
    /// Deliberately three of the ten in ``brIfCmpOps``, not ten. A fused
    /// `select` has both candidates in its immediate, so the translator can
    /// exchange them (`FusedCmpKind.complement`) *and* exchange the comparison's
    /// operands (`FusedCmpKind.swapped`) to reach the other seven exactly:
    /// `Ne(a,b)` is `Eq(a,b)` with the candidates exchanged, `GtS(a,b)` is
    /// `LtS(b,a)`, `GeS(a,b)` is `LtS(a,b)` with the candidates exchanged, and
    /// `LeS(a,b)` is `LtS(b,a)` with the candidates exchanged. Both rewrites are
    /// exact for integers (unlike floats, where NaN breaks the complement),
    /// which is why the float comparisons are left out of this family
    /// altogether.
    static let selectCmpOps = ["Eq", "LtS", "LtU"]

    /// The comparison predicates that get a fused `select` opcode with a
    /// *constant* right operand.
    ///
    /// Five rather than three: the constant is baked in as the right operand, so
    /// the operand-exchange rewrite is unavailable and each direction of an
    /// ordering needs its own opcode. Only the candidate exchange applies:
    /// `Ne` -> `Eq`, `Ge*` -> `Lt*`, `Le*` -> `Gt*`.
    static let selectCmpImmOps = ["Eq", "LtS", "LtU", "GtS", "GtU"]

    static func buildSelectCmpInsts() -> [Instruction] {
        var results: [Instruction] = []
        for type in intValueTypes {
            for op in selectCmpOps {
                results.append(
                    Instruction(
                        name: "select\(type.uppercased())\(op)",
                        documentation: """
                            `select` whose condition is `\(type).\(VMGen.snakeCase(pascalCase: op))` of two frame slots

                            Fused form of `\(type).\(VMGen.snakeCase(pascalCase: op))` followed by a
                            `select` on its result (issue 049). The comparison's boolean never
                            reaches a frame slot: the handler compares, `csel`s the *register* of
                            the chosen candidate and loads it once, exactly as `select` does.
                            """,
                        immediateLayout: .selectCmp
                    )
                )
            }
        }
        for type in intValueTypes {
            for op in selectCmpImmOps {
                results.append(
                    Instruction(
                        name: "select\(type.uppercased())\(op)Imm",
                        documentation: """
                            `select` whose condition is `\(type).\(VMGen.snakeCase(pascalCase: op))` against a constant

                            Fused form of `\(type)\(op)Imm` followed by a `select` on its result
                            (issue 049). Neither the comparison's right operand nor its boolean
                            touches a frame slot.
                            """,
                        immediateLayout: .selectCmpImm
                    )
                )
            }
        }
        return results
    }

    static let selectCmpInsts: [Instruction] = buildSelectCmpInsts()

    // MARK: - Two-operation float superinstructions

    /// One of the two-operation float superinstructions: `result = (x op1 y) op2 z`.
    ///
    /// A serial float dependency chain (`z = z*z + c`) routes every link
    /// through a frame slot in a 3-address operand model: each handler ends in
    /// `str d0,[x0,x8]` and the next begins with `ldr d0,[x0,x9]` of the same
    /// address, paying a store-to-load-forwarding round trip where a register
    /// hand-off would pay nothing. These opcodes keep the intermediate of two
    /// adjacent float operations in a `d` register.
    ///
    /// **The two operations must be rounded separately.** WebAssembly forbids
    /// contracting `(a * b) + c` into a fused multiply-add: `fmadd` keeps the
    /// product at infinite precision, which gives a different result from
    /// `fmul` followed by `fadd` for a great many inputs. Swift does not
    /// contract by default, and the generated body binds the intermediate to a
    /// `let` and uses the ordinary `+`/`-`/`*`, so the emitted code is `fmul` +
    /// `fadd`. This is checked in the handler assembly, not merely assumed.
    struct FloatBinBinOpInfo {
        /// `f32` or `f64`.
        let type: String
        /// The first operation, in `Add`/`Sub`/`Mul` spelling.
        let op1: String
        /// The second operation.
        let op2: String

        var name: String { "\(type)\(op1)\(op2)" }

        /// The `Sp` subscript label for every operand and the result. All nine
        /// combinations are over `{add, sub, mul}`, which are lane-safe, so the `f32`
        /// forms compute the whole slot at once; see `f32LaneSafeBinOps`.
        var slot: String { type == "f32" ? "f32x2" : type }

        var instruction: Instruction {
            Instruction(
                name: name,
                documentation: """
                    `result = (x \(VMGen.snakeCase(pascalCase: op1)) y) \(VMGen.snakeCase(pascalCase: op2)) z`, on `\(type)` operands

                    Superinstruction fusing `\(type).\(VMGen.snakeCase(pascalCase: op1))` with the
                    `\(type).\(VMGen.snakeCase(pascalCase: op2))` that immediately consumes its result, keeping
                    the intermediate in a register instead of a frame slot. Each
                    operation rounds separately -- this is **not** a fused
                    multiply-add.
                    """,
                immediateLayout: .binBin
            )
        }

        /// `freg = (x <op1> y) <op2> z`: the superinstruction whose result goes
        /// straight into the float accumulator (issue 012 stage 2).
        ///
        /// `nil` for `f32`, which has no `freg` forms. A two-operation chain is
        /// the commonest producer of a consumed float temporary in the corpus
        /// (`mandelbrot`'s `(zx + zx) * zy` feeding `cy + t`, and 13
        /// `f64.mul.add` sites across the four float cases), so the
        /// superinstruction needs the same accumulator output an ordinary
        /// binary operation has.
        var toAccInstruction: Instruction? {
            guard type == "f64" else { return nil }
            return Instruction(
                name: "\(name)ToAcc",
                documentation: """
                    `freg = (x \(VMGen.snakeCase(pascalCase: op1)) y) \(VMGen.snakeCase(pascalCase: op2)) z`, on `\(type)` operands

                    The accumulator-producing form of `\(name)` (issue 012 stage 2).
                    Each operation still rounds separately -- this is **not** a fused
                    multiply-add -- and the only difference from `\(name)` is that the
                    result never reaches a frame slot.
                    """,
                immediateLayout: .accBinBin
            ).usingFreg(.write)
        }
    }

    /// The nine `(op1, op2)` combinations over `{add, sub, mul}`, for both
    /// float types.
    ///
    /// `div`, `min`, `max` and `copysign` are left out: they do not appear as
    /// the producer/consumer pair of a serial chain in the suite's float
    /// workloads, and each one added costs two more handlers.
    static let floatBinBinOps: [FloatBinBinOpInfo] = {
        var results: [FloatBinBinOpInfo] = []
        for type in floatValueTypes {
            for op1 in ["Add", "Sub", "Mul"] {
                for op2 in ["Add", "Sub", "Mul"] {
                    results.append(FloatBinBinOpInfo(type: type, op1: op1, op2: op2))
                }
            }
        }
        return results
    }()

    // MARK: - Two-operation integer superinstructions

    /// One of the two-operation integer superinstructions:
    /// `result = (x op1 y) op2 z`, or `result = z op2 (x op1 y)` when
    /// ``reversed`` is set.
    ///
    /// Integer workloads have the same shape the float superinstructions
    /// exploit -- a chain of two-operand ops each writing a value-stack
    /// temporary the very next instruction pops -- and pay the same price for
    /// it: a store, a dependent reload and a dispatch per link. These opcodes
    /// keep the intermediate in a general-purpose register.
    ///
    /// Unlike the float forms there is no rounding subtlety. Every operation
    /// here is exactly wrapping (`&+`, `&-`, `&*`) or a bit operation, and the
    /// shifts and rotates mask their amount modulo the width exactly as the
    /// unfused instruction does, because the generated body calls the very same
    /// `add`/`shl`/`rotl` helpers on `RawUnsignedInteger`. `div`/`rem` are
    /// excluded: they can trap, which would make the fused handler a throwing
    /// one and put its operand loads on a trapping path.
    struct IntBinBinOpInfo {
        /// `i32` or `i64`.
        let type: String
        /// The first (producing) operation, in `Add`/`ShrU`/... spelling.
        let op1: String
        /// The second (consuming) operation.
        let op2: String
        /// When set, the intermediate is the **right** operand of `op2`:
        /// `result = z op2 (x op1 y)`. Only worth an opcode for a
        /// non-commutative `op2` whose reversed shape is frequent; a
        /// commutative `op2` reaches the same code by swapping its operands.
        var reversed: Bool = false

        var name: String { "\(type)\(op1)\(op2)\(reversed ? "Rev" : "")" }

        var instruction: Instruction {
            let op1Name = VMGen.snakeCase(pascalCase: op1)
            let op2Name = VMGen.snakeCase(pascalCase: op2)
            let expression =
                reversed
                ? "`result = z \(op2Name) (x \(op1Name) y)`"
                : "`result = (x \(op1Name) y) \(op2Name) z`"
            return Instruction(
                name: name,
                documentation: """
                    \(expression), on `\(type)` operands

                    Superinstruction fusing `\(type).\(op1Name)` with the
                    `\(type).\(op2Name)` that immediately consumes its result, keeping
                    the intermediate in a register instead of a frame slot.
                    Wrapping and shift-amount masking are exactly those of the
                    two instructions it replaces.
                    """,
                immediateLayout: .binBin
            )
        }
    }

    /// The integer `(op1, op2)` pairs that get a superinstruction.
    ///
    /// Chosen from a static census of adjacent producer -> consumer pairs (the
    /// producer's result a value-stack temporary the next instruction pops)
    /// over the `wasmi-benchmarks` corpus -- the 15 `res/rust/cases/*/out.wasm`
    /// plus `res/wasm/coremark.wasm` -- counting only instructions inside a
    /// loop body. See the coverage table in `.track/issues/022`. 16 pairs per
    /// width cover 85% (`i32`) and 87% (`i64`) of all fusable pairs; the tail
    /// is a long list of pairs appearing once or twice each.
    static let intBinBinOps: [IntBinBinOpInfo] = {
        // (op1, op2), in descending order of static frequency.
        let i32Pairs = [
            ("Shl", "Add"), ("Mul", "Add"), ("Add", "Add"), ("And", "Add"),
            ("ShrU", "And"), ("Or", "And"), ("ShrU", "Add"), ("Sub", "And"),
            ("Shl", "Or"), ("Add", "And"), ("ShrU", "Or"), ("Xor", "ShrU"),
            ("Add", "Sub"), ("Xor", "Shl"), ("Sub", "Add"), ("And", "Shl"),
        ]
        let i64Pairs = [
            ("Xor", "Rotl"), ("Mul", "Add"), ("Shl", "And"), ("And", "Mul"),
            ("Shl", "Or"), ("Xor", "And"), ("Mul", "Xor"), ("And", "Xor"),
            ("Rotl", "Xor"), ("Sub", "And"), ("Xor", "Xor"), ("Or", "Or"),
            ("ShrU", "And"), ("And", "And"), ("Xor", "Mul"), ("Xor", "ShrU"),
        ]
        var results: [IntBinBinOpInfo] = []
        results += i32Pairs.map { IntBinBinOpInfo(type: "i32", op1: $0.0, op2: $0.1) }
        results += i64Pairs.map { IntBinBinOpInfo(type: "i64", op1: $0.0, op2: $0.1) }
        // `z - (x * y)` is the one reversed shape frequent enough to pay for an
        // opcode, and it is the *only* form `i32.mul -> i32.sub` occurs in in
        // the corpus (39 sites, every case): a `sub` whose subtrahend is the
        // product cannot be reached by swapping.
        results.append(IntBinBinOpInfo(type: "i32", op1: "Mul", op2: "Sub", reversed: true))
        return results
    }()

    // MARK: - Accumulator (`ireg`) forms

    /// The three accumulator forms of one integer binary operation (issue 012).
    ///
    /// A three-address register machine routes every intermediate through a
    /// frame slot: the producer stores its result and the consumer immediately
    /// loads it back, paying a store-to-load forwarding round trip (~4 cycles on
    /// Apple silicon) on a chain that has no slack to hide it. A static census
    /// of the wasmi-benchmarks corpus, taken *after* the two-operation
    /// superinstructions of issue 022 had already folded the pairs they cover,
    /// still finds 33.3% of all result-producing VM instructions to be
    /// single-use temporaries read by the very next instruction -- 21.2% of all
    /// operand memory traffic.
    ///
    /// These opcodes hand the value over in `ireg` instead. Three forms are
    /// needed, and only three, because the two ends of a chain are independent:
    ///
    /// | form | meaning | who emits it |
    /// |---|---|---|
    /// | `<op>ToAcc` | `ireg = sp[lhs] <op> sp[rhs]` | the producer at the head of a chain |
    /// | `<op>FromAcc` | `sp[result] = ireg <op> sp[operand]` | the consumer at the tail |
    /// | `<op>InAcc` | `ireg = ireg <op> sp[operand]` | a link in the middle |
    ///
    /// The value in `ireg` is always in the *slot* representation, i.e. an `i32`
    /// is zero-extended to 64 bits exactly as `sp[i32:]` stores it, so the two
    /// halves of a chain can be split at any point without a conversion. On
    /// AArch64 that costs nothing: a `w`-register write zeroes the upper half.
    ///
    /// `div`/`rem` are excluded for the same reason issue 022 excludes them:
    /// they trap, and a trapping producer on the accumulator path would put the
    /// deadness rule (`WASMKIT_DEAD_ACCUMULATORS` in `_CWasmKit.h`) on a path it
    /// does not hold on.
    struct IntAccBinOpInfo {
        /// `i32` or `i64`.
        let type: String
        /// The operation, in `Add`/`ShrU`/... spelling.
        let op: String

        /// Whether `a op b` and `b op a` are the same operation. A commutative
        /// consumer reaches the "accumulator is my right operand" shape by
        /// swapping its operands, so it needs no reversed opcode; the
        /// non-commutative ones simply do not fold in that position (issue 022
        /// measured reversed shapes at 72 of 3216 `i32` pairs).
        var isCommutative: Bool {
            ["Add", "Mul", "And", "Or", "Xor"].contains(op)
        }

        var toAccName: String { "\(type)\(op)ToAcc" }
        var fromAccName: String { "\(type)\(op)FromAcc" }
        var inAccName: String { "\(type)\(op)InAcc" }

        private func documentation(_ expression: String) -> String {
            """
            `\(expression)`, on `\(type)` operands

            An accumulator form of `\(type).\(VMGen.snakeCase(pascalCase: op))`
            (issue 012): `ireg` is the integer accumulator, a value handed
            straight from the handler that produces it to the handler that
            consumes it instead of through a frame slot. Wrapping and
            shift-amount masking are exactly those of the plain instruction.
            """
        }

        var toAcc: Instruction {
            Instruction(
                name: toAccName, documentation: documentation("ireg = x \(VMGen.snakeCase(pascalCase: op)) y"),
                immediateLayout: .accBinary
            ).usingIreg(.write)
        }
        var fromAcc: Instruction {
            Instruction(
                name: fromAccName, documentation: documentation("result = ireg \(VMGen.snakeCase(pascalCase: op)) y"),
                immediateLayout: .accUnary
            ).usingIreg(.read)
        }
        var inAcc: Instruction {
            Instruction(
                name: inAccName, documentation: documentation("ireg = ireg \(VMGen.snakeCase(pascalCase: op)) y"),
                immediateLayout: .acc
            ).usingIreg(.write)
        }
        /// `sp[result] = ireg = ireg <op> sp[operand]`: the chain link that
        /// *also* writes a frame slot (issue 012 stage 1b).
        ///
        /// This is the one place WasmKit needs wasmi's "result to both the
        /// accumulator and a slot" form. A loop whose last block parameter is
        /// carried round the back edge in `ireg` still has to leave the value
        /// in its slot whenever anything else reads it -- a `local.tee`, the
        /// loop's own result on the fall-through path -- and the store is free
        /// next to the round trip it removes: the loop-carried dependency
        /// becomes register-to-register.
        var fromAccToAccName: String { "\(type)\(op)FromAccToAcc" }
        var fromAccToAcc: Instruction {
            Instruction(
                name: fromAccToAccName,
                documentation: documentation("result = ireg = ireg \(VMGen.snakeCase(pascalCase: op)) y"),
                immediateLayout: .accUnary
            ).usingIreg(.write)
        }

        /// `sp[result] = ireg = sp[lhs] <op> sp[rhs]`: wasmi's `SlotAndReg`
        /// result (issue 031).
        ///
        /// The producer at the head of a chain whose value is *also* needed
        /// later -- it was relinked into a local's slot by issue 008, or the
        /// temporary has a second reader -- so the store cannot be dropped the
        /// way ``toAcc`` drops it. Handing the value on in `ireg` anyway costs
        /// nothing extra and saves the consumer its operand load and the pair
        /// its store-to-load forwarding hop. Same immediate layout as the plain
        /// slot form, so the translator rewinds one instruction and re-emits it
        /// with the same operand struct.
        var toAccAndSlotName: String { "\(type)\(op)ToAccAndSlot" }
        var toAccAndSlot: Instruction {
            Instruction(
                name: toAccAndSlotName,
                documentation: documentation("result = ireg = x \(VMGen.snakeCase(pascalCase: op)) y"),
                immediateLayout: .binary
            ).usingIreg(.write)
        }
    }

    /// The 11 non-trapping integer binary operations, for both widths.
    static let intAccBinOps: [IntAccBinOpInfo] = {
        let ops = ["Add", "Sub", "Mul", "And", "Or", "Xor", "Shl", "ShrS", "ShrU", "Rotl", "Rotr"]
        return intValueTypes.flatMap { type in
            ops.map { IntAccBinOpInfo(type: type, op: $0) }
        }
    }()

    /// The fused compare+branch forms whose left operand is the accumulator.
    ///
    /// The right operand never needs its own family: an integer comparison with
    /// its operands swapped is another integer comparison in the same set
    /// (`Eq`/`Ne` are symmetric, `Lt`<->`Gt`, `Le`<->`Ge`), so the translator
    /// swaps instead. Both branch polarities are likewise reached by
    /// complementing the predicate, exactly as ``brIfCmpInsts`` does.
    static func buildBrIfAccCmpInsts() -> [Instruction] {
        var results: [Instruction] = []
        for type in intValueTypes {
            for op in brIfCmpOps {
                let typeName = type.uppercased()
                results.append(
                    Instruction(
                        name: "brIf\(typeName)\(op)Acc",
                        documentation: """
                            Conditional pc-relative branch if `ireg \(VMGen.snakeCase(pascalCase: op)) y` holds for `\(type)` operands

                            The accumulator form of `brIf\(typeName)\(op)` (issue 012): the
                            comparison's left operand arrives in `ireg` from the handler that
                            produced it, so the branch reads one slot instead of two.
                            """,
                        isControl: true, mayUpdateFrame: false,
                        immediateLayout: .brIfAccCmpOperand
                    ).usingIreg(.read)
                )
            }
        }
        return results
    }

    static let brIfAccCmpInsts: [Instruction] = buildBrIfAccCmpInsts()

    /// The fused compare+branch forms whose left operand is the accumulator and
    /// whose right operand is a constant (issue 031 = issue 003 x issue 012).
    ///
    /// Without these the two optimisations exclude each other on the consumer
    /// side: `visitCmp` had to choose between reading the accumulated left
    /// operand and encoding the right one, and chose the accumulator, pushing
    /// the constant into a pool slot. These read *neither* operand from a frame
    /// slot, which is what makes a counted loop's exit test the 7-instruction
    /// `BranchI64NotEq_Ri` wasmi emits.
    static func buildBrIfAccCmpImmInsts() -> [Instruction] {
        var results: [Instruction] = []
        for type in intValueTypes {
            for op in brIfCmpOps {
                let typeName = type.uppercased()
                results.append(
                    Instruction(
                        name: "brIf\(typeName)\(op)AccImm",
                        documentation: """
                            Conditional pc-relative branch if `ireg \(VMGen.snakeCase(pascalCase: op)) imm` holds for `\(type)` operands

                            The accumulator-and-immediate form of `brIf\(typeName)\(op)`
                            (issue 031): the left operand arrives in `ireg` from the handler
                            that produced it and the right one is a constant carried in the
                            instruction, so the branch loads no frame slot at all.
                            """,
                        isControl: true, mayUpdateFrame: false,
                        immediateLayout: .brIfAccCmpImmOperand
                    ).usingIreg(.read)
                )
            }
        }
        return results
    }

    static let brIfAccCmpImmInsts: [Instruction] = buildBrIfAccCmpImmInsts()

    /// The fused bit-test branches (issue 023) whose left operand is the
    /// accumulator, in both polarities and both operand shapes (issue 031).
    ///
    /// `json-parse`'s hottest loop ends in `i32.shl` feeding `br_if_not.i32.and`,
    /// and without these the `shl` has to write a slot the branch reads back.
    /// Both polarities are separate opcodes for the reason `ControlFusedAnd`
    /// documents: complementing `(x & y) != 0` is the same test with the branch
    /// inverted, not another bit test.
    static func buildBrIfAndAccInsts(immediate: Bool) -> [Instruction] {
        var results: [Instruction] = []
        for type in intValueTypes {
            for polarity in ["brIf", "brIfNot"] {
                let typeName = type.uppercased()
                let suffix = immediate ? "AccImm" : "Acc"
                let rhs = immediate ? "imm" : "y"
                let test = polarity == "brIf" ? "!= 0" : "== 0"
                results.append(
                    Instruction(
                        name: "\(polarity)\(typeName)And\(suffix)",
                        documentation: """
                            Conditional pc-relative branch if `(ireg & \(rhs)) \(test)` for `\(type)` operands

                            The accumulator form of `\(polarity)\(typeName)And\(immediate ? "Imm" : "")`
                            (issue 031): the bit test's left operand arrives in `ireg` from
                            the handler that produced it.
                            """,
                        isControl: true, mayUpdateFrame: false,
                        immediateLayout: immediate ? .brIfAccCmpImmOperand : .brIfAccCmpOperand
                    ).usingIreg(.read)
                )
            }
        }
        return results
    }

    static let brIfAndAccInsts: [Instruction] = buildBrIfAndAccInsts(immediate: false)
    static let brIfAndAccImmInsts: [Instruction] = buildBrIfAndAccInsts(immediate: true)

    /// `sp[result] = ireg`: the accumulator spill.
    ///
    /// Issue 012 §2.4 named it and never needed it, because the fold was
    /// adjacency-only. Issue 032 needs it: it is how a value produced into
    /// `ireg` reaches its slot when the consumer that was going to read the
    /// register turns out to be one instruction further away.
    static let accToSlotInstruction = Instruction(
        name: "accToSlot",
        documentation: """
            Spill the integer accumulator into a frame slot

            `sp[result] = ireg`. Copies the raw 64-bit slot, so it is
            type-agnostic -- the inverse of `slotToAcc`.
            """,
        immediateLayout: .accStore
    ).usingIreg(.read)

    // MARK: - The float accumulator (`freg`), issue 012 stage 2

    /// The accumulator forms of one `f64` binary operation.
    ///
    /// `freg` is the float half of `ireg`: a `double` that arrives in `d0` and
    /// carries a value from the handler that produces it straight to the
    /// handler that consumes it, instead of through a frame slot. The forms
    /// mirror ``IntAccBinOpInfo``:
    ///
    /// | form | meaning |
    /// |---|---|
    /// | `<op>ToAcc` | `freg = sp[lhs] <op> sp[rhs]` |
    /// | `<op>FromAcc` | `sp[result] = freg <op> sp[operand]` |
    /// | `<op>InAcc` | `freg = freg <op> sp[operand]` |
    /// | `<op>FromAccRev` | `sp[result] = sp[operand] <op> freg` |
    /// | `<op>InAccRev` | `freg = sp[operand] <op> freg` |
    ///
    /// The two reversed forms exist only for `sub` and `div`: a commutative
    /// consumer reaches the "accumulator on the right" shape by swapping its
    /// operands (IEEE-754 `+` and `*` commute exactly, including for signed
    /// zeroes and infinities), while `a - freg` and `a / freg` have no such
    /// rewrite and are frequent in the corpus' float chains -- `nbody`'s
    /// reciprocal (`1 / (d * sqrt(d))`) and `spectralnorm`'s `2 / (i+j)(i+j+1)`
    /// are both `slot / freg`.
    ///
    /// `min`/`max` are excluded: their handlers contain a real call
    /// (`Swift.min`/`Swift.max` on the NaN and signed-zero paths), so they are
    /// on the ``spillsAccumulatorOnForward`` list and may not carry a live
    /// accumulator. `copysign` never appears as a chain link in the corpus.
    ///
    /// Only `f64` gets these forms. `f32` values occupy the *low half* of the
    /// 64-bit slot, and reaching that half of a `double` accumulator in Swift
    /// costs a general-purpose round trip in both directions
    /// (`fmov x8, d0 ; fmov s0, w8` to read, `fmov w8, s0 ; fmov d0, x8` to
    /// write -- four instructions and two cross-domain moves per link, more
    /// than the store-to-load hop they would remove). `f32` chains therefore
    /// keep their slot forms; the `f32` *memory* moves already fold through
    /// `ireg`, which is a pure bit copy (issue 012 stage 3).
    struct FloatAccBinOpInfo {
        /// Always `f64` today; kept as a field so the family reads like the
        /// integer one.
        let type: String
        /// The operation, in `Add`/`Sub`/`Mul`/`Div` spelling.
        let op: String

        /// Whether `a op b` and `b op a` are the same operation. Exact for
        /// IEEE-754 `+` and `*`; when both operands are NaN the two orders may
        /// return different NaN payloads, which Wasm explicitly leaves
        /// nondeterministic.
        var isCommutative: Bool { ["Add", "Mul"].contains(op) }

        var toAccName: String { "\(type)\(op)ToAcc" }
        var fromAccName: String { "\(type)\(op)FromAcc" }
        var inAccName: String { "\(type)\(op)InAcc" }
        var fromAccRevName: String { "\(type)\(op)FromAccRev" }
        var inAccRevName: String { "\(type)\(op)InAccRev" }

        private func documentation(_ expression: String) -> String {
            """
            `\(expression)`, on `\(type)` operands

            An accumulator form of `\(type).\(VMGen.snakeCase(pascalCase: op))`
            (issue 012 stage 2): `freg` is the float accumulator, a value handed
            straight from the handler that produces it to the handler that
            consumes it instead of through a frame slot. Rounding is exactly
            that of the plain instruction -- the same two `Double`s and the same
            single IEEE-754 operation, so no contraction is possible.
            """
        }

        var toAcc: Instruction {
            Instruction(
                name: toAccName,
                documentation: documentation("freg = x \(VMGen.snakeCase(pascalCase: op)) y"),
                immediateLayout: .accBinary
            ).usingFreg(.write)
        }
        var fromAcc: Instruction {
            Instruction(
                name: fromAccName,
                documentation: documentation("result = freg \(VMGen.snakeCase(pascalCase: op)) y"),
                immediateLayout: .accUnary
            ).usingFreg(.read)
        }
        var inAcc: Instruction {
            Instruction(
                name: inAccName,
                documentation: documentation("freg = freg \(VMGen.snakeCase(pascalCase: op)) y"),
                immediateLayout: .acc
            ).usingFreg(.write)
        }
        /// `sp[result] = sp[operand] <op> freg`, for a non-commutative `op`.
        var fromAccRev: Instruction? {
            guard !isCommutative else { return nil }
            return Instruction(
                name: fromAccRevName,
                documentation: documentation("result = y \(VMGen.snakeCase(pascalCase: op)) freg"),
                immediateLayout: .accUnary
            ).usingFreg(.read)
        }
        /// `freg = sp[operand] <op> freg`, for a non-commutative `op`.
        var inAccRev: Instruction? {
            guard !isCommutative else { return nil }
            return Instruction(
                name: inAccRevName,
                documentation: documentation("freg = y \(VMGen.snakeCase(pascalCase: op)) freg"),
                immediateLayout: .acc
            ).usingFreg(.write)
        }
    }

    /// The four non-trapping `f64` binary operations that take part in a chain.
    static let floatAccBinOps: [FloatAccBinOpInfo] =
        ["Add", "Sub", "Mul", "Div"].map { FloatAccBinOpInfo(type: "f64", op: $0) }

    /// The `f64` unary operations whose result can go straight into `freg`.
    ///
    /// Only `sqrt`, which is the one `f64` unary operation the benchmark corpus
    /// shows at the head of an adjacent producer/consumer pair (`nbody`'s
    /// `d * sqrt(d)`). `neg`, `abs`, `ceil`, `floor`, `trunc`, `nearest` and
    /// `promote_f32` appear in no such pair at all.
    ///
    /// The four integer-to-`f64` conversions do appear in one --
    /// `spectralnorm` and `matrix-mul` both compute `1 / f64(i)` -- and were
    /// built and then **removed**: folding `f64.convert_i64_u` into the
    /// `f64.div` that consumes it costs `spectralnorm` 35% (55.6 -> 75.1 ms)
    /// while gaining nothing anywhere else. The two instructions the fold
    /// removes shorten the handler between the division's `str` of its result
    /// and the superinstruction's `ldr` of the same slot, and the loop then
    /// takes ~40x the store-to-load memory-order violations
    /// (`ST_MEM_ORDER_VIOL_LD_NONSPEC` 0.08 -> 3.3 per 1k instructions, IPC
    /// 5.06 -> 3.42). Dropping just these four opcodes puts `spectralnorm` back
    /// at 0.997 of the control and leaves `nbody` at 0.77 and `mandelbrot` at
    /// 0.94. See "Stage 2 Result" in issue 012.
    static let floatAccUnaryOps: [UnOpInfo] = floatUnaryOps.filter { $0.name == "f64Sqrt" }

    /// `freg = <unop>(sp[operand])`: a unary operation producing into the float
    /// accumulator.
    static func floatAccUnaryToAcc(_ op: UnOpInfo) -> Instruction {
        Instruction(
            name: "\(op.name)ToAcc",
            documentation: """
                `freg = \(VMGen.snakeCase(pascalCase: op.op))(operand)`

                The accumulator-producing form of `\(op.name)` (issue 012 stage 2):
                the result goes to `freg` instead of a frame slot, so the handler
                has no store and the instruction that pops the value loads nothing.
                """,
            immediateLayout: .acc
        ).usingFreg(.write)
    }

    /// The fused float compare+branch forms whose left operand is `freg`.
    ///
    /// Ten opcodes cover the twelve (predicate, polarity) pairs, and only
    /// `f64` has them. Unlike the slot forms of issue 019 there is no operand
    /// swap available -- the accumulated value is pinned on the left -- so `gt`
    /// and `ge` need opcodes of their own rather than being `lt`/`le` with the
    /// operands exchanged. `eq` and `ne` still cover both polarities between
    /// them, because `f64.ne` is defined as `!(a == b)` and the two really are
    /// exact complements under NaN.
    static func buildBrIfFAccCmpInsts() -> [Instruction] {
        func make(_ name: String, _ taken: String, _ nan: String) -> Instruction {
            Instruction(
                name: name,
                documentation: """
                    Conditional pc-relative branch if `\(taken)` holds for `f64` operands

                    The accumulator form of the fused float compare+branch (issue 012
                    stage 2): the comparison's left operand arrives in `freg` from the
                    handler that produced it, so the branch loads one slot instead of
                    two. Taken when either operand is NaN: **\(nan)**.
                    """,
                isControl: true, mayUpdateFrame: false,
                immediateLayout: .brIfAccCmpOperand
            ).usingFreg(.read)
        }
        return [
            make("brIfF64EqAcc", "freg == y", "no"),
            make("brIfF64NeAcc", "freg != y", "yes"),
            make("brIfF64LtAcc", "freg < y", "no"),
            make("brIfF64LeAcc", "freg <= y", "no"),
            make("brIfF64GtAcc", "freg > y", "no"),
            make("brIfF64GeAcc", "freg >= y", "no"),
            make("brIfNotF64LtAcc", "!(freg < y)", "yes"),
            make("brIfNotF64LeAcc", "!(freg <= y)", "yes"),
            make("brIfNotF64GtAcc", "!(freg > y)", "yes"),
            make("brIfNotF64GeAcc", "!(freg >= y)", "yes"),
        ]
    }

    static let brIfFAccCmpInsts: [Instruction] = buildBrIfFAccCmpInsts()

    /// The `f64` load and store forms that move their *value* through `freg`.
    ///
    /// Only three are needed. A pure `f64.load` -> `f64.store` move keeps
    /// travelling through `ireg` (stage 3): it is a raw 64-bit copy either way,
    /// and routing it through `freg` would buy nothing and cost two more
    /// opcodes. These exist for the cases `ireg` cannot serve -- a loaded value
    /// consumed by float arithmetic, or an arithmetic result consumed by a
    /// store -- where a general-purpose accumulator would need an `fmov` in
    /// each direction.
    ///
    /// Like every stage 3 form these exist only for the two-code-slot
    /// ("narrow") encoding, so a 64-bit memory keeps the slot forms.
    static let floatAccMemoryInsts: [Instruction] = {
        func loadDoc(_ shape: String) -> String {
            """
            `\(shape)`, on a 32-bit memory with a 32-bit offset

            An accumulator form of `f64.load` (issue 012 stage 2) whose result
            goes to the float accumulator `freg` rather than to `ireg` or a
            frame slot, so that a float operation can consume it without a
            general-purpose round trip. Bounds checking and trap behaviour are
            exactly those of the plain instruction.
            """
        }
        var toFAcc = Instruction(
            name: "f64LoadToFAcc", documentation: loadDoc("freg = load(sp[pointer] + offset)"),
            mayThrow: false, useCurrentMemory: .read, immediateLayout: .accMemoryPointer
        ).usingFreg(.write)
        toFAcc.mayDispatchToTrap = true
        var fromAccToFAcc = Instruction(
            name: "f64LoadFromAccToFAcc", documentation: loadDoc("freg = load(ireg + offset)"),
            mayThrow: false, useCurrentMemory: .read, immediateLayout: .accMemoryOffset
        ).usingIreg(.read).usingFreg(.write)
        fromAccToFAcc.mayDispatchToTrap = true
        var storeFromFAcc = Instruction(
            name: "f64StoreFromFAcc",
            documentation: """
                `store(sp[pointer] + offset) = freg`, on a 32-bit memory with a 32-bit offset

                An accumulator form of `f64.store` (issue 012 stage 2): the stored
                value arrives in the float accumulator, so the handler loads no
                value slot and stores `d0` directly.
                """,
            mayThrow: false, useCurrentMemory: .read, immediateLayout: .accMemoryPointer
        ).usingFreg(.read)
        storeFromFAcc.mayDispatchToTrap = true
        return [toFAcc, fromAccToFAcc, storeFromFAcc]
    }()

    // MARK: - Instruction generation

    static func buildInstructions() -> [Instruction] {
        var instructions: [Instruction] = [
            // Variable
            Instruction(name: "copyStack", documentation: "Copy a register value to another register") {
                $0.field(name: "source", type: .LVReg)
                $0.field(name: "dest", type: .LVReg)
            },
            Instruction(name: "globalGet", documentation: "WebAssembly Core Instruction `global.get` for a scalar (64-bit slot) global", immediateLayout: .globalAndVRegOperand),
            Instruction(name: "globalSet", documentation: "WebAssembly Core Instruction `global.set` for a scalar (64-bit slot) global", immediateLayout: .globalAndVRegOperand),
            Instruction(name: "globalGetV128", documentation: "WebAssembly Core Instruction `global.get` for a `v128` global", immediateLayout: .globalAndVRegOperand),
            Instruction(name: "globalSetV128", documentation: "WebAssembly Core Instruction `global.set` for a `v128` global", immediateLayout: .globalAndVRegOperand),
            // Controls
            Instruction(
                name: "call", documentation: "WebAssembly Core Instruction `call`",
                isControl: true, mayThrow: true, mayUpdateFrame: true, useCurrentMemory: .write, immediateLayout: .call
            ),
            Instruction(
                name: "compilingCall", documentation: """
                Compile a callee function (if not compiled) and call it.

                This instruction is replaced by `internalCall` after the callee is compiled.
                """,
                isControl: true, mayThrow: true, mayUpdateFrame: true, immediateLayout: .call
            ),
            Instruction(
                name: "internalCall", documentation: """
                Call a function defined in the current module

                This instruction can skip switching the current instance.
                """,
                isControl: true, mayThrow: true, mayUpdateFrame: true, immediateLayout: .call
            ),
            Instruction(
                name: "callIndirect", documentation: """
                    WebAssembly Core Instruction `call_indirect`, fast path only

                    Resolves the entry out of the table entity baked into the immediate,
                    checks the type and the callee's code state, and lays the callee's
                    frame out inline. Everything else -- an out-of-bounds or null entry, a
                    type mismatch, a host callee, a callee that is not compiled yet, a
                    callee in another instance, a frame that would overflow the VM stack
                    or whose init image is too large to copy inline -- is handed to
                    `callIndirectSlow`, so that this handler contains no call and
                    therefore needs no stack frame.
                    """,
                isControl: true, mayThrow: false, mayUpdateFrame: true, useCurrentMemory: .none,
                immediateLayout: .callIndirectOperand
            ),
            Instruction(name: "resizeFrameHeader", documentation: """
                        Resize the frame header by increasing param/result slots and copying `sizeToCopy`
                        slots placed after the header
                        """,
                        mayThrow: true, mayUpdateFrame: true) {
                $0.field(name: "delta", type: .VReg)
                // A slot *count*, not a register, so it stays an unscaled index.
                $0.field(name: "sizeToCopy", type: .UInt16)
            },
            Instruction(name: "returnCall", documentation: "WebAssembly Core Instruction `return_call`",
                        isControl: true, mayThrow: true, mayUpdateFrame: true, useCurrentMemory: .write) {
                $0.field(name: "rawCallee", type: .UInt64)
            },
            Instruction(name: "returnCallIndirect", documentation: "WebAssembly Core Instruction `return_call_indirect`",
                        isControl: true, mayThrow: true, mayUpdateFrame: true, useCurrentMemory: .write) {
                $0.field(name: "rawTable", type: .UInt64)
                $0.field(name: "rawCallerInstance", type: .UInt64)
                $0.field(name: "rawType", type: .UInt32)
                $0.field(name: "index", type: .VReg)
            },
            Instruction(name: "unreachable", documentation: "WebAssembly Core Instruction `unreachable`",
                        isControl: true, mayThrow: true),
            Instruction(name: "nop", documentation: "WebAssembly Core Instruction `nop`"),
            Instruction(
                name: "br", documentation: "Unconditional pc-relative branch",
                isControl: true, mayUpdateFrame: false,
                immediate: "BrOperand"),
            Instruction(
                name: "brIf", documentation: "Conditional pc-relative branch if the condition is true",
                isControl: true, mayUpdateFrame: false, immediateLayout: .brIfOperand),
            Instruction(
                name: "brIfNot", documentation: "Conditional pc-relative branch if the condition is false",
                isControl: true, mayUpdateFrame: false, immediateLayout: .brIfOperand),
            // `index` is placed at byte offset 0 of its slot and `lastIndex`
            // (the entry count minus one, so the clamp is a bare `cmp`/`csel`)
            // right after it: a two-byte `VReg` at offset 0 costs one `sxth`
            // and keeps the frame access a plain `[base, index]` address, while
            // any other placement adds a shift. The pointer slot sits second so
            // that the two loads and the `pc` bump fold into one
            // `ldp x2, x3, [x1], #0x10`.
            Instruction(name: "brTable", documentation: "WebAssembly Core Instruction `br_table`",
                        isControl: true, mayUpdateFrame: false) {
                $0.field(name: "index", type: .VReg)
                $0.field(name: "lastIndex", type: .UInt16)
                $0.field(name: "rawBaseAddress", type: .UInt64)
            },
            Instruction(name: "_return", documentation: "Return from a function",
                        isControl: true, mayUpdateFrame: true, useCurrentMemory: .write,
                        immediateLayout: .returnOperand),
            Instruction(name: "endOfExecution", documentation: """
                        End the execution of the VM

                        This instruction is used to signal the end of the execution of the VM at
                        the root frame.
                        """,
                        isControl: true, mayThrow: true, mayUpdateFrame: true),
        ]
        let simdInsts: [Instruction] = [
            Instruction(name: "v128Const", documentation: "WebAssembly SIMD Instruction `v128.const`", immediateLayout: .v128Const),
            Instruction(name: "i8x16Shuffle", documentation: "WebAssembly SIMD Instruction `i8x16.shuffle`", immediateLayout: .i8x16Shuffle),
            Instruction(name: "simd", documentation: "WebAssembly SIMD instruction (runtime-dispatched)", mayThrow: true, useCurrentMemory: .read, immediateLayout: .simd),
        ]
        instructions += memoryLoadStoreInsts
        instructions += memoryOpInsts
        instructions += simdInsts
        instructions += numericOtherInsts
        instructions += intBinOps.map(\.instruction)
        instructions += intUnaryInsts.map(\.instruction)
        instructions += floatBinOps.map(\.instruction)
        instructions += floatUnaryOps.map(\.instruction)
        instructions += miscInsts
        instructions += memoryAtomicInsts
        instructions += atomicRmwOps.map(\.instruction)
        instructions += atomicRmw8Ops.map(\.instruction)
        instructions += atomicRmw16Ops.map(\.instruction)
        instructions += atomicRmw32Ops.map(\.instruction)
        instructions += atomicCmpxchgOps
        instructions += atomicWaitNotifyInsts
        // Exception handling
        instructions += exceptionHandlingInsts
        // NOTE: Appended last on purpose: keeping every pre-existing opcode ID
        // (and therefore the order and addresses of the existing direct-threaded
        // handlers in the linked binary) stable makes before/after handler
        // assembly diffs and benchmark comparisons meaningful.
        instructions += brIfCmpInsts
        instructions += [
            Instruction(
                name: "returnCrossInstance",
                documentation: """
                    Return from a function whose caller runs in another instance

                    Never emitted by the translator. `_return` dispatches to this when the
                    frame it pops was entered from a different instance, so that the common
                    intra-module return handler contains no call and therefore needs no
                    stack frame. It receives the *unmodified* `sp`/`pc` of the `_return`
                    that handed off to it.
                    """,
                isControl: true, mayUpdateFrame: true, useCurrentMemory: .write
            ),
            // `i64.eqz` folded into the branch that consumes its result.
            //
            // `brIf`/`brIfNot` read only the low 32 bits of the condition slot
            // (`sp[i32:]`), so they cannot stand in for a 64-bit zero test: a
            // value like 0x1_0000_0000 has a zero low half but is not zero.
            // These two read the full 64-bit slot instead.
            Instruction(
                name: "brIfI64Eqz",
                documentation: """
                    Conditional pc-relative branch if the 64-bit operand is zero

                    Fused form of `i64.eqz` followed by `br_if`.
                    """,
                isControl: true, mayUpdateFrame: false, immediateLayout: .brIfOperand
            ),
            Instruction(
                name: "brIfI64Nez",
                documentation: """
                    Conditional pc-relative branch if the 64-bit operand is not zero

                    Fused form of `i64.eqz` followed by `br_if_not`.
                    """,
                isControl: true, mayUpdateFrame: false, immediateLayout: .brIfOperand
            ),
        ]
        instructions += memoryTrapInsts
        instructions += memoryLoadStoreNarrowInsts
        instructions += [
            Instruction(
                name: "callIndirectSlow",
                documentation: """
                    Everything `call_indirect` can do that its fast handler does not

                    Never emitted by the translator. `callIndirect` dispatches here, with
                    `sp` unmodified and `pc` rewound to the start of the shared immediate,
                    whenever the entry is out of bounds or null, the type does not match,
                    the callee is a host function or is not compiled yet, the callee runs
                    in another instance, or the frame does not fit the fast path. It
                    redoes the resolution from scratch so that the trap it raises is the
                    one the spec asks for.
                    """,
                isControl: true, mayThrow: true, mayUpdateFrame: true, useCurrentMemory: .write,
                immediateLayout: .callIndirectOperand
            )
        ]
        // NOTE: Appended last, for the same reason `brIfCmpInsts` is: every
        // pre-existing opcode ID keeps its value, so the order (and therefore
        // the addresses) of the existing direct-threaded handlers do not move
        // and handler-assembly diffs stay meaningful.
        instructions += brIfFCmpInsts
        instructions += floatBinBinOps.map(\.instruction)
        // NOTE: Appended last, for the same reason `brIfCmpInsts` is.
        instructions += brIfAndInsts
        // A `copyStack` folded into the branch that immediately follows it.
        //
        // Every block/branch edge that carries values materializes them with
        // `copyStack`s emitted right before (or, in a landing pad, right
        // before) the branch, so `copy ; br*` is one of the most frequent
        // adjacencies in translated code. The copy is unconditional in both
        // positions -- it is straight-line code preceding the branch, or the
        // last instruction of a landing pad that only the taken path reaches --
        // so folding it into the branch is a pure peephole: the fused handler
        // performs the copy and then branches exactly as the pair did.
        //
        // NOTE: Appended last, for the same reason `brIfCmpInsts` is.
        instructions += [
            Instruction(
                name: "brIfCopy",
                documentation: """
                    Copy a register value to another register, then branch if the condition is true

                    Fused form of `copyStack` followed by `br_if`. The copy is
                    unconditional; only the branch is predicated.
                    """,
                isControl: true, mayUpdateFrame: false, immediateLayout: .brIfCopyOperand
            ),
            Instruction(
                name: "brIfNotCopy",
                documentation: """
                    Copy a register value to another register, then branch if the condition is false

                    Fused form of `copyStack` followed by `br_if_not`. The copy is
                    unconditional; only the branch is predicated.
                    """,
                isControl: true, mayUpdateFrame: false, immediateLayout: .brIfCopyOperand
            ),
            Instruction(
                name: "brCopy",
                documentation: """
                    Copy a register value to another register, then branch unconditionally

                    Fused form of `copyStack` followed by `br`.
                    """,
                isControl: true, mayUpdateFrame: false, immediateLayout: .brCopyOperand
            ),
        ]
        // The two-operation integer superinstructions.
        //
        // NOTE: Appended last, for the same reason `brIfCmpInsts` is: every
        // pre-existing opcode ID keeps its value, so the existing
        // direct-threaded handlers do not move in the linked binary and
        // before/after handler-assembly diffs stay meaningful.
        instructions += intBinBinOps.map(\.instruction)
        // The accumulator (`ireg`) forms, issue 012 stage 1.
        //
        // NOTE: Appended last, for the same reason `brIfCmpInsts` is: every
        // pre-existing opcode ID keeps its value, so the existing
        // direct-threaded handlers do not move in the linked binary and
        // before/after handler-assembly diffs stay meaningful.
        instructions += intAccBinOps.map(\.toAcc)
        instructions += intAccBinOps.map(\.fromAcc)
        instructions += intAccBinOps.map(\.inAcc)
        instructions += brIfAccCmpInsts
        instructions += [
            Instruction(
                name: "brIfAcc",
                documentation: """
                    Conditional pc-relative branch if the accumulator is non-zero

                    The accumulator form of `brIf` (issue 012): the condition arrives in
                    `ireg` from the handler that computed it, so the branch loads nothing.
                    Only the low 32 bits are tested, exactly as `brIf` tests only
                    `sp[i32:]` of its condition slot.
                    """,
                isControl: true, mayUpdateFrame: false,
                immediateLayout: .brIfAccOperand
            ).usingIreg(.read),
            Instruction(
                name: "brIfNotAcc",
                documentation: """
                    Conditional pc-relative branch if the accumulator is zero

                    The accumulator form of `brIfNot`. See `brIfAcc`.
                    """,
                isControl: true, mayUpdateFrame: false,
                immediateLayout: .brIfAccOperand
            ).usingIreg(.read),
            Instruction(
                name: "globalGetToAcc",
                documentation: """
                    `global.get` for a scalar global, straight into the accumulator

                    The accumulator form of `globalGet` (issue 012). It writes no frame
                    slot, so it is one code slot instead of two and the instruction that
                    pops the value loads nothing.
                    """,
                immediateLayout: .globalOperand
            ).usingIreg(.write),
        ]
        // The accumulator forms of the memory loads and stores, issue 012 stage 3.
        //
        // NOTE: Appended last, for the same reason the stage 1 forms are: every
        // pre-existing opcode ID keeps its value, so the existing
        // direct-threaded handlers do not move in the linked binary and
        // before/after handler-assembly diffs stay meaningful.
        instructions += memoryAccInsts
        // The loop-carried accumulator, issue 012 stage 1b. Appended last, as
        // every family before it was, so no pre-existing opcode ID moves.
        instructions += intAccBinOps.map(\.fromAccToAcc)
        instructions += [
            Instruction(
                name: "slotToAcc",
                documentation: """
                    Fill the integer accumulator from a frame slot

                    The seed of a loop-carried accumulator (issue 012 stage 1b): the
                    entry edge of a `loop` whose last block parameter travels in `ireg`
                    puts the value there, and a back edge that could not leave it there
                    refills it. Copies the raw 64-bit slot, so it is type-agnostic.
                    """,
                immediateLayout: .acc
            ).usingIreg(.write)
        ]
        // The float accumulator (`freg`) forms, issue 012 stage 2. Appended
        // last, as every family before it was, so no pre-existing opcode ID
        // moves and no existing direct-threaded handler changes address.
        instructions += floatAccBinOps.map(\.toAcc)
        instructions += floatAccBinOps.map(\.fromAcc)
        instructions += floatAccBinOps.map(\.inAcc)
        instructions += floatAccBinOps.compactMap(\.fromAccRev)
        instructions += floatAccBinOps.compactMap(\.inAccRev)
        instructions += floatBinBinOps.compactMap(\.toAccInstruction)
        instructions += brIfFAccCmpInsts
        instructions += floatAccUnaryOps.map(floatAccUnaryToAcc)
        instructions += floatAccMemoryInsts
        // NOTE: Appended after every family that landed before this one
        // (fused and-test branches, brIfCopy, the integer superinstructions and
        // the accumulator forms), so that every pre-existing opcode ID keeps
        // its value.
        instructions += intBinImmInsts.map(\.instruction)
        instructions += intCmpImmInsts.map(\.instruction)
        instructions += brIfCmpImmInsts
        instructions += brIfAndImmInsts
        instructions += intBinImmInsts.map(accImmInstruction)
        // Issue 031: results that reach the accumulator *and* their frame slot,
        // and the consumer forms that were missing for a value sitting in
        // `ireg`. Appended after every family that landed before this one, so
        // that every pre-existing opcode ID keeps its value and no existing
        // direct-threaded handler moves in the linked binary.
        instructions += intAccBinOps.map(\.toAccAndSlot)
        instructions += intBinImmInsts.map(accImmAndSlotInstruction)
        instructions += memoryLoadOps.map(\.toAccAndSlotInstruction)
        instructions += brIfAccCmpImmInsts
        instructions += brIfAndAccInsts
        instructions += brIfAndAccImmInsts
        instructions += [accToSlotInstruction]
        // Issue 029. Appended after every family that landed before it, so no
        // pre-existing opcode ID moves.
        instructions += [
            Instruction(
                name: "selectAcc",
                documentation: """
                    `select` whose condition arrives in the integer accumulator

                    The accumulator form of `select` (issues 012 and 029): the
                    instruction that computed the condition wrote `ireg` instead of a
                    frame slot, so this handler loads only the two candidate values.
                    Only the low 32 bits of `ireg` are tested, exactly as `select`
                    tests only `sp[i32:]` of its condition slot.
                    """,
                immediateLayout: .accSelect
            ).usingIreg(.read),
            // Issue 034.
            Instruction(
                name: "copyStack2",
                documentation: """
                    Two register copies in one dispatch

                    Emitted by a peephole over two adjacent `copyStack`s (issue 034).
                    Both sources are read before either destination is written, which is
                    equivalent to running the two copies in order because the translator
                    only pairs them when the second's source is not the first's
                    destination.
                    """,
                immediateLayout: .copyStack2
            ),
        ]
        // Issue 043. Appended last, like every family before them, so that no
        // pre-existing opcode ID moves.
        instructions += conversionTrapInsts
        // Issue 049: the `copyStack` folded into the load that reads what it
        // copied, and `select` whose condition is a comparison. Appended after
        // every family that landed before them, so that every pre-existing
        // opcode ID keeps its value and no existing direct-threaded handler
        // moves in the linked binary.
        instructions += memoryLoadOps.map(\.withCopyInstruction)
        instructions += selectCmpInsts
        return instructions
    }

    static let instructions: [Instruction] = buildInstructions()
}
