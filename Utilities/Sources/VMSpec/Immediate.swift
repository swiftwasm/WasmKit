extension VMGen {

    static let CodeSlotSize: Int = 8

    /// A primitive type less than or equal to 64 bits.
    struct PrimitiveType {
        var name: String
        var size: Int
        var alignment: Int { size }
        var bitWidth: Int { size * 8 }
    }

    /// A field in an immediate type.
    struct ImmediateField {
        var name: String
        var type: PrimitiveType
    }

    /// A layout for an immediate type of VM instructions.
    struct ImmediateLayout {
        var name: String
        var fields: [ImmediateField] = []

        init(name: String) {
            self.name = name
        }

        init(name: String, _ build: (inout Self) -> Void) {
            self.name = name
            build(&self)
        }

        /// The order the fields are physically laid out in, when it differs from the
        /// declaration order. See ``pack(_:)``.
        private var physicalOrder: [String]?

        mutating func field(name: String, type: PrimitiveType) {
            fields.append(ImmediateField(name: name, type: type))
        }

        /// Overrides the byte order the fields are packed into the code slots in,
        /// without changing the order of the generated struct's stored properties
        /// (and therefore of its memberwise initializer, which the translator calls).
        ///
        /// Placement matters because of one AArch64 addressing mode: a signed 4-byte
        /// register field sitting at byte offset 0 of a slot is extracted for free,
        /// LLVM folding its sign extension into `str x9, [x0, w8, sxtw]` -- and an
        /// extended-register **store** address measurably lengthens the store-to-load
        /// chain between two handlers that pass a value through a stack slot
        /// (`execute/mandelbrot`, a serial `f64` chain, ran 84 ms with the extended
        /// store and 51 ms with a plain one). Every other placement costs exactly one
        /// `sbfx`/`asr` and gives a plain `[base, index]` address, so the result
        /// register of a hot handler is placed away from offset 0 on purpose.
        mutating func pack(_ names: String...) {
            precondition(
                Set(names) == Set(fields.map(\.name)) && names.count == fields.count,
                "\(self.name): pack() must list every field exactly once"
            )
            physicalOrder = names
        }

        /// The fields in the order they are laid out in the code slots.
        var placedFieldOrder: [ImmediateField] {
            guard let physicalOrder else { return fields }
            return physicalOrder.map { name in fields.first { $0.name == name }! }
        }

        /// A field together with the byte offset it occupies inside its code slot.
        struct PlacedField {
            var field: ImmediateField
            /// Byte offset of the field from the start of its containing code slot.
            var byteOffset: Int

            var name: String { field.name }
            var type: PrimitiveType { field.type }
            /// Bit position of the field inside the slot read as one little-endian
            /// 64-bit word.
            var bitOffset: Int { byteOffset * 8 }
        }

        typealias SlotLayout = [PlacedField]

        /// Splits the fields into CodeSlot sized slots.
        func slots() -> [SlotLayout] {
            let slotSize = VMGen.CodeSlotSize
            var slots: [SlotLayout] = []
            var currentSlot: SlotLayout = []
            var currentSize = 0

            for field in placedFieldOrder {
                currentSize = VMGen.alignUp(currentSize, to: field.type.alignment)
                if currentSize + field.type.size > slotSize {
                    slots.append(currentSlot)
                    currentSlot = []
                    currentSize = 0
                }
                currentSlot.append(PlacedField(field: field, byteOffset: currentSize))
                currentSize += field.type.size
            }
            if !currentSlot.isEmpty {
                slots.append(currentSlot)
            }

            return slots
        }

        /// The expression that extracts `field` out of the code slot read as the
        /// 64-bit word `word`. Mirrors the byte placement `emit(to:)` produces, on a
        /// little-endian host (``buildDeclaration()`` guards the big-endian case).
        private static func wordExtraction(of field: PlacedField, from word: String) -> String {
            let shifted = field.bitOffset == 0 ? word : "\(word) >> \(field.bitOffset)"
            switch field.type.name {
            case "VReg": return "VReg(byteOffset: Int16(truncatingIfNeeded: \(shifted)))"
            case "BrOffset": return "BrOffset(storage: Int32(truncatingIfNeeded: \(shifted)))"
            case "LVReg": return "LVReg(storage: Int32(truncatingIfNeeded: \(shifted)))"
            case "LLVReg": return "LLVReg(storage: Int64(truncatingIfNeeded: \(shifted)))"
            case "UntypedValue": return "UntypedValue(storage: \(shifted))"
            default: return "\(field.type.name)(truncatingIfNeeded: \(shifted))"
            }
        }

        /// Builds the type declaration derived from the layout.
        func buildDeclaration() -> String {
            let fieldDeclarations = fields.map { field in
                "    var \(field.name): \(field.type.name)"
            }.joined(separator: "\n")
            let slotCount = self.slots().count
            var output = """
            struct \(name): Equatable, InstructionImmediate {
            \(fieldDeclarations)

                /// The number of code slots this immediate occupies. A
                /// compile-time constant so that a branch handler can recover
                /// the address of its own first immediate slot from the `pc` it
                /// is handed; see `InstructionImmediate.branchTarget(_:from:)`.
                @inline(__always) static var slotCount: Int { \(slotCount) }

            """

            // Emit `load` method

            output += """

                @inline(__always) static func load(from pc: inout Pc) -> Self {

            """

            let slots = self.slots()

            func makeSlotTupleType(slot: SlotLayout) -> (tupleName: String, elements: [(type: String, name: String?)]) {
                var elemenets: [(type: String, String?)] = slot.map { ($0.type.name, $0.name) }
                var elementsSize = slot.reduce(0) {
                    VMGen.alignUp($0, to: $1.type.alignment) + $1.type.size
                }
                // Padding to make the tuple size CodeSlotSize
                while elementsSize < VMGen.CodeSlotSize {
                    elemenets.append(("UInt8", nil))
                    elementsSize += 1
                }
                return ("(" + elemenets.map { $0.type }.joined(separator: ", ") + ")", elemenets)
            }

            for slot in slots {
                let (tupleTy, elements) = makeSlotTupleType(slot: slot)
                output += """
                        let (\(elements.map { $0.name ?? "_" }.joined(separator: ", "))) = pc.read(\(tupleTy).self)

                """
            }

            output += """
                    return Self(\(fields.map { "\($0.name): \($0.name)" }.joined(separator: ", ")))
                }
            """

            // Emit `loadWords` method: the same decoding, but reading each code slot
            // as a single 64-bit word and extracting the fields with shifts.
            //
            // Two reasons the handlers that can use it prefer it over `load`:
            //
            // 1. The typed reads above lower to one narrow load per field
            //    (`ldrsw`/`ldrsh`/...); this form is one 64-bit load plus a
            //    `sbfx`/`asr` per field, and an extraction is cheaper than a load.
            // 2. More importantly, the 64-bit load of the *last* immediate slot can
            //    pair with the 64-bit load of the next handler pointer that follows
            //    it in the instruction sequence, so LLVM folds both loads and the
            //    `pc` advance into a single `ldp x8, x4, [x1], #0x10`. Narrow typed
            //    reads cannot pair with it. `VMGen` emits the next-handler read
            //    immediately after the immediate load for exactly this reason; see
            //    `Instruction.readsNextHandlerUpFront`.
            //
            // The bit positions assume a little-endian host, since they mirror the
            // byte placement of the tuple `emit(to:)` writes; on a big-endian host
            // this falls back to the typed reads.

            output += """

                @inline(__always) static func loadWords(from pc: inout Pc) -> Self {
                    #if !_endian(little)
                    return load(from: &pc)
                    #else

            """

            for (index, slot) in slots.enumerated() {
                if slot.count == 1, slot[0].type.size == VMGen.CodeSlotSize {
                    // Already a single 64-bit load; leave it typed.
                    output += """
                            let \(slot[0].name) = pc.read(\(slot[0].type.name).self)

                    """
                    continue
                }
                let word = "word\(index)"
                output += """
                        let \(word) = pc.read(UInt64.self)

                """
                for field in slot {
                    output += """
                            let \(field.name) = \(Self.wordExtraction(of: field, from: word))

                    """
                }
            }

            output += """
                    return Self(\(fields.map { "\($0.name): \($0.name)" }.joined(separator: ", ")))
                    #endif
                }
            """

            // Emit `emit` method

            output += """

                @inline(__always) static func emit(to emitSlot: ((Self) -> CodeSlot) -> Void) {

            """

            for slot in slots {
                let (tupleTy, elements) = makeSlotTupleType(slot: slot)
                if slot.count == 1, slot[0].type.size == VMGen.CodeSlotSize {
                    // Special case for a single field that is the size of a CodeSlot
                    // to avoid suspicious warning diagnostic from the compiler.
                    switch slot[0].type.name {
                    case "UInt64":
                        output += """
                                emitSlot { $0.\(slot[0].name) }

                        """
                        continue
                    default: break
                    }
                }

                output += """
                        emitSlot { unsafeBitCast((\(elements.map { $0.name.flatMap { "$0.\($0)" } ?? "0" }.joined(separator: ", "))) as \(tupleTy), to: CodeSlot.self) }

                """
            }

            output += """

                }
            """


            output += """

            }

            """
            return output
        }
    }
}

extension VMGen.ImmediateLayout {
    static let binary = Self(name: "BinaryOperand") {
        $0.field(name: "result", type: .LVReg)
        $0.field(name: "lhs", type: .VReg)
        $0.field(name: "rhs", type: .VReg)
        // Keep `result` out of byte offset 0 so its store is a plain
        // `str x9, [x0, x8]`; see `ImmediateLayout.pack(_:)`.
        $0.pack("lhs", "rhs", "result")
    }

    /// Immediate layout of the integer arithmetic and comparison instructions
    /// that take their right operand as a constant baked into the instruction
    /// (`i32AddImm`, `i64AndImm`, `i32LtUImm`, ...).
    ///
    /// Two pre-shifted 2-byte ``VReg``s (issue 017) plus a 4-byte immediate fill
    /// exactly one 8-byte code slot, so an immediate-operand instruction is two
    /// code slots -- the same size as the register-register instruction it
    /// replaces, minus one stack load and one constant-pool slot.
    ///
    /// `result` sits at byte offset 0, which is safe: it is a *2*-byte field, so
    /// LLVM extracts it with an `sxth`/`sbfx` and the store keeps a plain
    /// `[base, index]` address. The addressing-mode hazard ``pack(_:)``
    /// documents only applies to a 4-byte signed field at offset 0.
    static let binaryImm = Self(name: "BinaryImmOperand") {
        $0.field(name: "result", type: .VReg)
        $0.field(name: "lhs", type: .VReg)
        $0.field(name: "imm", type: .Int32)
    }

    static let unary = Self(name: "UnaryOperand") {
        $0.field(name: "result", type: .LVReg)
        $0.field(name: "input", type: .LVReg)
    }

    static let load = Self(name: "LoadOperand") {
        $0.field(name: "offset", type: .UInt64)
        $0.field(name: "pointer", type: .VReg)
        $0.field(name: "result", type: .VReg)
    }

    static let store = Self(name: "StoreOperand") {
        $0.field(name: "offset", type: .UInt64)
        $0.field(name: "pointer", type: .VReg)
        $0.field(name: "value", type: .VReg)
    }

    /// Immediate layout of a load on a 32-bit memory whose static offset fits in
    /// `UInt32`, which is every load an LLVM-compiled guest emits. The offset shares the
    /// register slot instead of taking a code slot of its own, so the instruction is two
    /// code slots instead of three.
    static let loadNarrow = Self(name: "LoadOperandNarrow") {
        $0.field(name: "pointer", type: .VReg)
        $0.field(name: "result", type: .VReg)
        $0.field(name: "offset", type: .UInt32)
    }

    /// Immediate layout of a narrow load that also performs the `copyStack`
    /// that preceded it (issue 049).
    ///
    /// The first code slot is bit-for-bit ``loadNarrow``, so the load half of
    /// the handler compiles to exactly the code the plain narrow load does; the
    /// second carries the copy's destination. The copy's *source* needs no field
    /// of its own: the translator only fuses when the copy's destination is the
    /// load's pointer operand, which it then rewrites to the copy's source, so
    /// the value to store is the one the handler has already loaded to form the
    /// guest address.
    static let loadNarrowWithCopy = Self(name: "LoadOperandNarrowWithCopy") {
        $0.field(name: "pointer", type: .VReg)
        $0.field(name: "result", type: .VReg)
        $0.field(name: "offset", type: .UInt32)
        $0.field(name: "copyDest", type: .VReg)
    }

    /// Immediate layout of a store on a 32-bit memory. See ``loadNarrow``.
    static let storeNarrow = Self(name: "StoreOperandNarrow") {
        $0.field(name: "pointer", type: .VReg)
        $0.field(name: "value", type: .VReg)
        $0.field(name: "offset", type: .UInt32)
    }

    static let globalAndVRegOperand = Self(name: "GlobalAndVRegOperand") {
        $0.field(name: "reg", type: .LLVReg)
        $0.field(name: "rawGlobal", type: .UInt64)
    }

    /// The immediate shared by `callIndirect` and `callIndirectSlow`.
    ///
    /// `rawTable` and `rawCallerInstance` are baked by the translator: both are
    /// fixed for the lifetime of the function being translated (a function
    /// belongs to exactly one instance, and an instance's table list is fixed at
    /// instantiation), so neither handler chases the instance to find them.
    ///
    /// `rawSlowHandler` is `callIndirectSlow`'s head slot, the same trick
    /// `ReturnOperand` uses: `callIndirect` hands anything but the fast case off
    /// by returning it, which keeps every call out of the fast handler.
    static let callIndirectOperand = Self(name: "CallIndirectOperand") {
        $0.field(name: "rawTable", type: .UInt64)
        $0.field(name: "rawCallerInstance", type: .UInt64)
        $0.field(name: "rawType", type: .UInt32)
        $0.field(name: "index", type: .VReg)
        $0.field(name: "spAddend", type: .VReg)
        $0.field(name: "rawSlowHandler", type: .UInt64)
    }

    /// The immediate of `_return`: the head slot of the `returnCrossInstance`
    /// handler, so that `_return` can hand a cross-instance return off without
    /// reading the engine configuration (which would mean a call, and a call
    /// means a stack frame on the hottest return path).
    static let returnOperand = Self(name: "ReturnOperand") {
        $0.field(name: "crossInstanceHandler", type: .UInt64)
    }

    /// Immediate layout of `br_if`/`br_if_not` (and the fused `i64.eqz`/`i64.nez`
    /// forms, which have the same shape).
    ///
    /// The branch offset is placed *first*, at byte offset 0, and the condition
    /// register second. That is the opposite of what ``pack(_:)`` usually asks
    /// for, and it is deliberate: with the condition at offset 0 LLVM reads it
    /// with a post-indexed `ldrsw x9, [x1], #0x8` -- which bumps `pc` to the
    /// fall-through slot as a side effect, and therefore needs a `mov x8, x1`
    /// to keep the anchor the taken arm resolves against (the Apple-guide audit
    /// flags exactly this under 2.8.1). Reading the condition from `[x1, #0x4]`
    /// instead leaves `pc` alone, and the one `add` each arm needs lands in that
    /// arm: 7 instructions on the taken path where the packed-the-other-way form
    /// spends 8, at the cost of one on the fall-through.
    ///
    /// That trade is the right way round for the shape these opcodes appear in:
    /// a `br_if` at the bottom of a loop takes its branch on every iteration but
    /// the last.
    static let brIfOperand = Self(name: "BrIfOperand") {
        $0.field(name: "condition", type: .LVReg)
        $0.field(name: "offset", type: .BrOffset)
        $0.pack("offset", "condition")
    }

    /// Immediate layout of the fused `copyStack` + conditional branch
    /// instructions (`brIfCopy` / `brIfNotCopy`).
    ///
    /// The first slot is bit-for-bit ``VMGen/Instruction/copyStack``'s immediate
    /// and the second is ``brIfOperand``, so the handler's copy half compiles to
    /// exactly the same three instructions `copyStack` does (`ldpsw` of the two
    /// pre-shifted registers, `ldr`, `str`) and its branch half to exactly
    /// `brIf`'s. Three code slots replace the four the two instructions took.
    static let brIfCopyOperand = Self(name: "BrIfCopyOperand") {
        $0.field(name: "source", type: .LVReg)
        $0.field(name: "dest", type: .LVReg)
        $0.field(name: "condition", type: .LVReg)
        $0.field(name: "offset", type: .BrOffset)
    }

    /// Immediate layout of the fused `copyStack` + `br` instruction (`brCopy`).
    static let brCopyOperand = Self(name: "BrCopyOperand") {
        $0.field(name: "source", type: .LVReg)
        $0.field(name: "dest", type: .LVReg)
        $0.field(name: "offset", type: .BrOffset)
    }

    /// Immediate layout of the fused integer compare + branch instructions
    /// (`brIf{I32,I64}{Eq,Ne,...}`). Fits in a single 8-byte code slot.
    static let brIfCmpOperand = Self(name: "BrIfCmpOperand") {
        $0.field(name: "lhs", type: .VReg)
        $0.field(name: "rhs", type: .VReg)
        $0.field(name: "offset", type: .BrOffset)
    }

    /// Immediate layout of the fused "compare against a constant, then branch"
    /// instructions (`brIf{I32,I64}{Eq,Ne,...}Imm`). **Two** code slots.
    ///
    /// The branch offset does not fit next to a 32-bit immediate in one slot, so
    /// this is the one immediate layout that deliberately spends a second slot.
    /// A 16-bit offset would fit (measured over the 20 wasmi-benchmarks modules:
    /// 188 of 371,779 branch offsets, 0.05%, need more than 16 bits, all of them
    /// in `ffmpeg`/`spidermonkey`), but it would buy nothing: the offset is read
    /// with one load either way, so the narrow form has the *same* instruction
    /// count and saves only a code slot -- while needing a wide fallback family
    /// for the forward branches whose offset is not yet known when the
    /// instruction's size has to be committed.
    static let brIfCmpImmOperand = Self(name: "BrIfCmpImmOperand") {
        $0.field(name: "lhs", type: .VReg)
        $0.field(name: "imm", type: .Int32)
        $0.field(name: "offset", type: .BrOffset)
    }

    /// Immediate layout of the two-operation superinstructions (`f64MulAdd`,
    /// `i32ShlAdd` and friends): `result = (x <op1> y) <op2> z`, or
    /// `result = z <op2> (x <op1> y)` for the reversed forms.
    ///
    /// Four registers at two bytes each fill one 8-byte code slot exactly, so
    /// the superinstruction is two code slots where the two instructions it
    /// replaces are four. `result` is a plain pre-shifted ``VReg`` rather than
    /// an ``LVReg``; nothing is lost, since a store into a 64-bit slot folds
    /// the scale into its addressing mode either way.
    static let binBin = Self(name: "BinBinOperand") {
        $0.field(name: "result", type: .VReg)
        $0.field(name: "x", type: .VReg)
        $0.field(name: "y", type: .VReg)
        $0.field(name: "z", type: .VReg)
    }

    // MARK: - Accumulator (`ireg`) immediate layouts
    //
    // An accumulator form carries one operand fewer than the slot form it
    // replaces: the value that would have travelled through a frame slot is
    // handed over in a register instead (issue 012). Every one of these fits in
    // a single code slot.

    /// `ireg = sp[lhs] <op> sp[rhs]`: the accumulator-*producing* form of a
    /// binary operation. There is no result field -- the result is the
    /// accumulator -- so the handler has no store at all.
    static let accBinary = Self(name: "AccBinaryOperand") {
        $0.field(name: "lhs", type: .VReg)
        $0.field(name: "rhs", type: .VReg)
    }

    /// `sp[result] = ireg <op> sp[operand]`: the accumulator-*consuming* form,
    /// writing its result back to a frame slot.
    ///
    /// `operand` is placed first so that `result` does not sit at byte offset 0;
    /// see ``ImmediateLayout/pack(_:)`` for why that matters to the store's
    /// addressing mode.
    static let accUnary = Self(name: "AccUnaryOperand") {
        $0.field(name: "result", type: .LVReg)
        $0.field(name: "operand", type: .VReg)
        $0.pack("operand", "result")
    }

    /// `ireg = sp[lhs] <op> imm`: the accumulator-producing form of an
    /// immediate-operand binary operation.
    ///
    /// Without this the two optimisations would exclude each other on the
    /// producer side: the head of almost every accumulator chain takes a
    /// constant (`i32.add x, 4`), so encoding the constant into the instruction
    /// would stop the chain from starting. Only the *producing* form is needed
    /// -- the consumer at the other end is a different instruction and keeps its
    /// own `FromAcc`/`InAcc` opcodes.
    static let accBinaryImm = Self(name: "AccBinaryImmOperand") {
        $0.field(name: "lhs", type: .VReg)
        $0.field(name: "imm", type: .Int32)
    }

    /// `ireg = ireg <op> sp[operand]`: the chaining form, which both consumes
    /// and produces the accumulator and so touches no result slot at all.
    static let acc = Self(name: "AccOperand") {
        $0.field(name: "operand", type: .VReg)
    }

    /// `freg = (sp[x] <op1> sp[y]) <op2> sp[z]`: the accumulator-producing form
    /// of a two-operation superinstruction (issue 012 stage 2).
    ///
    /// ``binBin`` minus the result field: three pre-shifted registers at two
    /// bytes each, so the superinstruction stays one code slot plus its opcode
    /// where the slot-writing form is two.
    static let accBinBin = Self(name: "AccBinBinOperand") {
        $0.field(name: "x", type: .VReg)
        $0.field(name: "y", type: .VReg)
        $0.field(name: "z", type: .VReg)
    }

    /// `if ireg <cmp> sp[rhs] then branch`: a fused compare+branch whose left
    /// operand is the accumulator.
    static let brIfAccCmpOperand = Self(name: "BrIfAccCmpOperand") {
        $0.field(name: "rhs", type: .VReg)
        $0.field(name: "offset", type: .BrOffset)
    }

    /// `if ireg != 0 then branch`, and the `brIfNotAcc` complement.
    static let brIfAccOperand = Self(name: "BrIfAccOperand") {
        $0.field(name: "offset", type: .BrOffset)
    }

    /// `if ireg <cmp> imm then branch`: a fused compare+branch whose left
    /// operand is the accumulator and whose right operand is a constant
    /// (issue 031).
    ///
    /// The accumulator carries the left operand and the constant is baked into
    /// the instruction, so *neither* operand is read from a frame slot and the
    /// whole immediate -- constant and branch offset -- fits one code slot,
    /// where ``brIfCmpImmOperand`` needs two. This is the shape wasmi's
    /// `BranchI64NotEq_Ri` has, and the one a counted loop wants: the counter
    /// travels in `ireg` and the bound is a literal.
    static let brIfAccCmpImmOperand = Self(name: "BrIfAccCmpImmOperand") {
        $0.field(name: "imm", type: .Int32)
        $0.field(name: "offset", type: .BrOffset)
    }

    /// `sp[result] = ireg`: the accumulator spill (issue 012 §2.4, built for
    /// issue 031/032).
    ///
    /// One pre-shifted ``LLVReg`` fills the slot exactly, so the store is a
    /// plain `str x4, [x0, x8]` with no shift and no sign extension -- the
    /// addressing shape ``pack(_:)`` exists to protect. Copies the raw 64-bit
    /// slot, so it is type-agnostic, exactly like `slotToAcc` in the other
    /// direction.
    static let accStore = Self(name: "AccStoreOperand") {
        $0.field(name: "result", type: .LLVReg)
    }

    /// Two `copyStack`s in one instruction (issue 034).
    ///
    /// Four pre-shifted two-byte ``VReg``s fill one code slot exactly, so the
    /// pair costs one code slot instead of two and one dispatch instead of two,
    /// and its two load/store pairs are independent -- the machine can overlap
    /// them, where two handler bodies are serialised by the dispatch between
    /// them. The registers are ``VReg`` rather than ``LVReg`` only because four
    /// of them have to fit; the translator already rejects a frame that does not
    /// fit the `Int16` range (`checkFrameFitsVRegRange`).
    static let copyStack2 = Self(name: "CopyStack2Operand") {
        $0.field(name: "source0", type: .VReg)
        $0.field(name: "dest0", type: .VReg)
        $0.field(name: "source1", type: .VReg)
        $0.field(name: "dest1", type: .VReg)
    }

    /// `sp[result] = ireg != 0 ? sp[onTrue] : sp[onFalse]`: `select` whose
    /// condition arrives in the accumulator instead of a frame slot (issue
    /// 029). Three pre-shifted ``VReg``s fit in one code slot, the same size as
    /// the four-register slot form -- what is saved is the producing compare's
    /// store and this handler's load of the condition.
    static let accSelect = Self(name: "AccSelectOperand") {
        $0.field(name: "result", type: .VReg)
        $0.field(name: "onTrue", type: .VReg)
        $0.field(name: "onFalse", type: .VReg)
        // `onTrue` at byte offset 0, for the reason spelled out on
        // `VMGen.Instruction`'s `select` definition (issue 040).
        $0.pack("onTrue", "result", "onFalse")
    }

    /// `sp[result] = (sp[lhs] <cmp> sp[rhs]) ? sp[onTrue] : sp[onFalse]`:
    /// `select` whose condition is a comparison of two frame slots (issue 049).
    ///
    /// Five pre-shifted ``VReg``s are ten bytes, so this is the one `select`
    /// immediate that spends two code slots -- still one fewer than the three
    /// the comparison and the slot-form `select` take between them, and one
    /// dispatch instead of two.
    ///
    /// `onTrue` sits at byte offset 0 of the first slot and `onFalse` at byte
    /// offset 0 of the second, for the reason spelled out on
    /// ``VMGen/Instruction``'s `select` definition (issue 040): the handler
    /// `csel`s a *register index* and loads once, and neither candidate needs a
    /// shift to come out of its word, so InstCombine's `foldSelectOpOp` has
    /// nothing to hoist out of the select.
    static let selectCmp = Self(name: "SelectCmpOperand") {
        $0.field(name: "result", type: .VReg)
        $0.field(name: "lhs", type: .VReg)
        $0.field(name: "rhs", type: .VReg)
        $0.field(name: "onTrue", type: .VReg)
        $0.field(name: "onFalse", type: .VReg)
        $0.pack("onTrue", "lhs", "rhs", "result", "onFalse")
    }

    /// `sp[result] = (sp[lhs] <cmp> imm) ? sp[onTrue] : sp[onFalse]`: the same
    /// fusion with the comparison's right operand baked into the instruction
    /// (issue 049).
    ///
    /// Twelve bytes, so two code slots again, and neither operand of the
    /// comparison beyond `lhs` is read from a frame slot. See
    /// ``brIfCmpImmOperand`` for the `Int32` width and the `i64` sign extension.
    static let selectCmpImm = Self(name: "SelectCmpImmOperand") {
        $0.field(name: "result", type: .VReg)
        $0.field(name: "lhs", type: .VReg)
        $0.field(name: "imm", type: .Int32)
        $0.field(name: "onTrue", type: .VReg)
        $0.field(name: "onFalse", type: .VReg)
        $0.pack("onTrue", "lhs", "imm", "onFalse", "result")
    }

    /// A global read straight into the accumulator: no result slot, so the
    /// instruction is one code slot where ``globalAndVRegOperand`` is two.
    static let globalOperand = Self(name: "GlobalOperand") {
        $0.field(name: "rawGlobal", type: .UInt64)
    }

    // MARK: - Accumulator (`ireg`) memory immediate layouts
    //
    // Issue 012 stage 3. Each one is issue 015's two-code-slot ("narrow")
    // load/store encoding minus the operand the accumulator carries, so each
    // fits in a *single* code slot: a 32-bit memory's static offset is a
    // `UInt32` and the one remaining register is a two-byte `VReg`.
    //
    // The register field stays a `VReg` rather than a pre-shifted `LVReg` on
    // purpose. A signed four-byte field at byte offset 0 is extracted for free
    // by folding its sign extension into the access address
    // (`str x8, [x0, w9, sxtw]`), and an extended-register address measurably
    // lengthens the store-to-load chain between two handlers -- see
    // ``ImmediateLayout/pack(_:)`` and issue 020. `VReg` + `lsl #3` keeps every
    // address a plain `[base, index]`.

    /// `ireg = load(sp[pointer] + offset)` (`*LoadToAcc`), and
    /// `store(sp[pointer] + offset) = ireg` (`*StoreFromAcc`): the guest
    /// address still comes from a frame slot, the *value* travels in `ireg`.
    static let accMemoryPointer = Self(name: "AccMemoryPointerOperand") {
        $0.field(name: "pointer", type: .VReg)
        $0.field(name: "offset", type: .UInt32)
    }

    /// `sp[result] = load(ireg + offset)` (`*LoadFromAcc`): the guest *address*
    /// arrives in `ireg`, so the handler loads no pointer slot and the address
    /// is a plain `add ireg, offset` available in the first cycle.
    static let accMemoryResult = Self(name: "AccMemoryResultOperand") {
        $0.field(name: "result", type: .VReg)
        $0.field(name: "offset", type: .UInt32)
    }

    /// `store(ireg + offset) = sp[value]` (`*StoreAddrFromAcc`).
    static let accMemoryValue = Self(name: "AccMemoryValueOperand") {
        $0.field(name: "value", type: .VReg)
        $0.field(name: "offset", type: .UInt32)
    }

    /// `ireg = load(ireg + offset)` (`*LoadInAcc`): the pointer-chase link,
    /// which touches no frame slot at all.
    static let accMemoryOffset = Self(name: "AccMemoryOffsetOperand") {
        $0.field(name: "offset", type: .UInt32)
    }

    static let call = Self(name: "CallOperand") {
        $0.field(name: "rawCallee", type: .UInt64)
        $0.field(name: "spAddend", type: .VReg)
    }

    static let v128Const = Self(name: "V128ConstOperand") {
        $0.field(name: "lo", type: .UInt64)
        $0.field(name: "hi", type: .UInt64)
        $0.field(name: "result", type: .VReg)
    }

    static let i8x16Shuffle = Self(name: "I8x16ShuffleOperand") {
        for i in 0..<16 {
            $0.field(name: "lane\(i)", type: .UInt8)
        }
        $0.field(name: "lhs", type: .VReg)
        $0.field(name: "rhs", type: .VReg)
        $0.field(name: "result", type: .VReg)
    }

    static let simd = Self(name: "SimdOperand") {
        $0.field(name: "opcode", type: .UInt16)
        $0.field(name: "lane", type: .UInt8)
        $0.field(name: "reserved", type: .UInt8)
        $0.field(name: "offset", type: .UInt64)
        $0.field(name: "input0", type: .VReg)
        $0.field(name: "input1", type: .VReg)
        $0.field(name: "input2", type: .VReg)
        $0.field(name: "result", type: .VReg)
    }

    static let rmw = Self(name: "RmwOperand") {
        $0.field(name: "offset", type: .UInt64)
        $0.field(name: "pointer", type: .VReg)
        $0.field(name: "value", type: .VReg)
        $0.field(name: "result", type: .VReg)
    }

    static let cmpxchg = Self(name: "CmpxchgOperand") {
        $0.field(name: "offset", type: .UInt64)
        $0.field(name: "pointer", type: .VReg)
        $0.field(name: "expected", type: .VReg)
        $0.field(name: "replacement", type: .VReg)
        $0.field(name: "result", type: .VReg)
    }

    static let atomicWait = Self(name: "AtomicWaitOperand") {
        $0.field(name: "offset", type: .UInt64)
        $0.field(name: "pointer", type: .VReg)
        $0.field(name: "expected", type: .VReg)
        $0.field(name: "timeout", type: .VReg)
        $0.field(name: "result", type: .VReg)
    }

    static let atomicNotify = Self(name: "AtomicNotifyOperand") {
        $0.field(name: "offset", type: .UInt64)
        $0.field(name: "pointer", type: .VReg)
        $0.field(name: "count", type: .VReg)
        $0.field(name: "result", type: .VReg)
    }
}

extension VMGen.PrimitiveType {
    /// An expression that produces the zero value of this type, used for the
    /// dummy instruction values the generator builds.
    var zeroLiteral: String {
        switch name {
        // Register types are wrappers around a pre-shifted byte offset and take
        // no integer literal.
        case "VReg", "LVReg", "LLVReg", "BrOffset": return "\(name).zero"
        default: return "\(name)(0)"
        }
    }

    static let VReg = Self(name: "VReg", size: 2)
    static let LVReg = Self(name: "LVReg", size: 4)
    static let LLVReg = Self(name: "LLVReg", size: 8)
    static let Int32 = Self(name: "Int32", size: 4)
    /// A pc-relative branch target, pre-scaled to bytes (issue 026).
    static let BrOffset = Self(name: "BrOffset", size: 4)
    static let UInt8 = Self(name: "UInt8", size: 1)
    static let UInt16 = Self(name: "UInt16", size: 2)
    static let UInt32 = Self(name: "UInt32", size: 4)
    static let UInt64 = Self(name: "UInt64", size: 8)
    static let UntypedValue = Self(name: "UntypedValue", size: 8)
    static let MemoryIndex = Self.UInt32
    static let FunctionIndex = Self.UInt32
    static let ElementIndex = Self.UInt32
}
