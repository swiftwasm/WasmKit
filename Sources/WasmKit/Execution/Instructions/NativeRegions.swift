/// Precompiled regions matched against lowered VM instructions after labels are
/// resolved. Only the entry instruction is replaced. All other instructions
/// remain valid entry points for branches from outside the matched region.
enum NativeRegionCatalog {
    static let maskedUpdateReturnHead = Instruction.nativeI32MaskedUpdateReturn(
        .init(rawGlobal: 0, frame: .zero, frameSize: .zero, pointer: .zero, returnOffset: 0)
    ).headSlotInline(threadingModel: .direct)

    /// The furthest stack slot checked by the original call sequence, in
    /// slots from the callee's frame pointer.
    @inline(never)
    static func maskedUpdateStackHeight(
        callee: InternalFunction, iseq: InstructionSequence, store: StoreRef
    ) -> Int? {
        let head = iseq.baseAddress.pointee
        if head == maskedUpdateReturnHead { return iseq.maxStackHeight }
        // A continuation catalog may have installed a native entry before
        // the call was linked. Its operand stream has a different layout.
        guard Instruction.hasDirectThreadedOpcode(head) else { return nil }

        var pc = iseq.baseAddress
        let end = pc + iseq.instructions.count
        guard iseq.parameterSlotCount == 1 else { return nil }
        let operand: Instruction.CopyCallOperand
        switch next(&pc, end: end) {
        case .compilingCopyCall(let call), .internalCopyCall(let call), .internalCopyCallSlow(let call):
            guard call.dest == LVReg(call.arguments) else { return nil }
            operand = call
        case .directCopyCall(var call):
            guard call.dest == LVReg(call.arguments) else { return nil }
            // The operand holds the address of the callee's code.
            call.rawCallee = CallHeader(entry: Pc(bitPattern: UInt(call.rawCallee)).unsafelyUnwrapped).rawFunction
            operand = call
        case .nativeI32MaskedUpdateCall(let call):
            // Linkage already verified the argument destination.
            operand = call
        default:
            return nil
        }
        let target = Instruction.CallOperand(
            rawCallee: operand.rawCallee, arguments: operand.arguments, spAddend: operand.spAddend
        ).callee
        guard case ._return? = next(&pc, end: end), target.type == callee.type,
            operand.source == LVReg(slotIndex: -iseq.entryOffset),
            let targetIseq = try? target.wasm.ensureCompiled(store: store),
            targetIseq.baseAddress.pointee == maskedUpdateReturnHead
        else { return nil }
        return max(iseq.maxStackHeight, Int(operand.spAddend.value) / MemoryLayout<StackSlot>.stride + targetIseq.maxStackHeight)
    }

    /// Match the entire body of a two-argument scalar leaf. In particular,
    /// instrumentation or any additional observable operation rules it out.
    static func matchesI64SubLeaf(_ iseq: InstructionSequence) -> Bool {
        guard Instruction.hasDirectThreadedOpcode(iseq.baseAddress.pointee) else { return false }
        var pc = iseq.baseAddress
        let end = pc + iseq.instructions.count
        let result = LVReg(slotIndex: -iseq.entryOffset)
        guard case .i64Sub(let sub)? = next(&pc, end: end),
            sub.lhs == VReg(slotIndex: -iseq.entryOffset),
            sub.rhs == VReg(slotIndex: 1 - iseq.entryOffset)
        else { return false }
        switch next(&pc, end: end) {
        case ._return?:
            return sub.result == result
        case .returnCopy(let copy)?:
            return copy.source == sub.result && copy.dest == result
        default:
            return false
        }
    }

    struct Pattern: Sendable {
        struct Member: Sendable {
            let opcode: OpcodeID
            let width: Int
        }

        let opcode: OpcodeID
        let members: [Member]
    }

    private struct ResolvedPattern: Sendable {
        let entry: CodeSlot
        let members: [CodeSlot]
        let offsets: [Int]
        let width: Int
        /// The second member, compared before the others. Usually it differs.
        let second: CodeSlot
        let secondOffset: Int

        init(_ pattern: Pattern) {
            var offset = 0
            var offsets: [Int] = []
            var members: [CodeSlot] = []
            for member in pattern.members {
                offsets.append(offset)
                members.append(CodeSlot(Instruction.handler(opcodeID: member.opcode)))
                offset += member.width
            }
            self.offsets = offsets
            self.members = members
            self.width = offset
            self.second = members[1]
            self.secondOffset = offsets[1]
            self.entry = CodeSlot(Instruction.handler(opcodeID: pattern.opcode))
        }
    }

    /// The generated patterns by their first opcode. An array rather than a
    /// dictionary: translation asks about every instruction it emits.
    private static let generatedByFirstOpcode: [[ResolvedPattern]] = {
        var table = [[ResolvedPattern]](repeating: [], count: Instruction.opcodeCount)
        for pattern in generatedPatterns {
            table[Int(pattern.members[0].opcode)].append(ResolvedPattern(pattern))
        }
        return table
    }()

    /// ``generatedByFirstOpcode`` laid out for the installer, which goes through
    /// the patterns of every candidate of every function: plain memory, so that
    /// looking at a pattern retains no array.
    private struct PatternTable: @unchecked Sendable {
        struct Entry {
            let entry: CodeSlot
            /// The second member, compared before the others. Usually it differs.
            let second: CodeSlot
            let secondOffset: Int32
            let width: Int32
            /// The members as a range of ``memberHeads`` and ``memberOffsets``.
            let memberStart: Int32
            let memberEnd: Int32
        }
        /// The patterns starting with each opcode, as a range of ``entries``.
        let ranges: UnsafePointer<(start: Int32, end: Int32)>
        let entries: UnsafePointer<Entry>
        let memberHeads: UnsafePointer<CodeSlot>
        let memberOffsets: UnsafePointer<Int32>

        init(_ patternsByFirstOpcode: [[ResolvedPattern]]) {
            let patternCount = patternsByFirstOpcode.reduce(0) { $0 + $1.count }
            let memberCount = patternsByFirstOpcode.reduce(0) { $0 + $1.reduce(0) { $0 + $1.members.count } }
            let ranges = UnsafeMutablePointer<(start: Int32, end: Int32)>.allocate(capacity: patternsByFirstOpcode.count)
            let entries = UnsafeMutablePointer<Entry>.allocate(capacity: patternCount)
            let memberHeads = UnsafeMutablePointer<CodeSlot>.allocate(capacity: memberCount)
            let memberOffsets = UnsafeMutablePointer<Int32>.allocate(capacity: memberCount)
            var entryIndex = 0
            var memberIndex = 0
            for (opcode, patterns) in patternsByFirstOpcode.enumerated() {
                let start = entryIndex
                for pattern in patterns {
                    let memberStart = memberIndex
                    for (head, offset) in zip(pattern.members, pattern.offsets) {
                        (memberHeads + memberIndex).initialize(to: head)
                        (memberOffsets + memberIndex).initialize(to: Int32(offset))
                        memberIndex += 1
                    }
                    (entries + entryIndex).initialize(
                        to: Entry(
                            entry: pattern.entry, second: pattern.second, secondOffset: Int32(pattern.secondOffset),
                            width: Int32(pattern.width), memberStart: Int32(memberStart), memberEnd: Int32(memberIndex)))
                    entryIndex += 1
                }
                (ranges + opcode).initialize(to: (Int32(start), Int32(entryIndex)))
            }
            self.ranges = UnsafePointer(ranges)
            self.entries = UnsafePointer(entries)
            self.memberHeads = UnsafePointer(memberHeads)
            self.memberOffsets = UnsafePointer(memberOffsets)
        }
    }

    private static let patternTable = PatternTable(generatedByFirstOpcode)

    /// The fused sequences as a trie over the opcodes of their members.
    ///
    /// A fused sequence is a run of adjacent instructions that one handler
    /// executes. Unlike the patterns above it is no instruction: it has no
    /// opcode and no operands of its own. Its handler replaces the head slot of
    /// the first member, and every member reads its operands where they are, so
    /// the rest of the run stays as it was emitted and a branch into the middle
    /// of it lands on an ordinary instruction.
    ///
    /// The sequences come from `Utilities/Sources/VMSpec/FusedSequences.swift`.
    /// There are many more of them than patterns, and several start with the
    /// same instructions, so the installer walks a trie and takes the longest
    /// match instead of trying them one by one. It asks about every instruction
    /// of every function, and nearly always the answer is that no sequence goes
    /// on from there, so a step is one probe of a hash table.
    ///
    /// The tables are generated constants (`VMGen.generateFusedSequenceTrie`).
    /// Opcodes that share a handler are one member: `canonical` maps each to the
    /// first of them. Node 0 is no node.
    struct FusedSequenceTrie: @unchecked Sendable {
        let canonical: UnsafePointer<UInt16>
        /// The node of a first member by its canonical opcode.
        let roots: UnsafePointer<UInt16>
        /// The node each node follows, the canonical opcode of the member that
        /// leads to it, and one more than the index of the sequence that ends
        /// at it, or zero.
        let parents: UnsafePointer<UInt16>
        let opcodes: UnsafePointer<UInt16>
        let sequences: UnsafePointer<UInt16>
        /// An open-addressing hash table of the nodes that follow another, by
        /// ``edgeHash(node:opcode:)``.
        let edges: UnsafePointer<UInt16>
        let edgeMask: Int
        /// The handler of each sequence.
        let handlers: UnsafePointer<UInt>

        /// The same as `VMGen.fusedEdgeHash(node:opcode:)`.
        @inline(__always)
        private static func edgeHash(node: Int, opcode: Int) -> Int {
            let hash = UInt32(truncatingIfNeeded: node) &* 0x9E37_79B1 &+ UInt32(truncatingIfNeeded: opcode) &* 0x85EB_CA6B
            return Int(hash ^ (hash >> 15))
        }

        /// The node of the sequences that start with `opcode`, or zero.
        @inline(__always)
        func root(_ opcode: Int) -> Int {
            Int(roots[Int(canonical[opcode])])
        }

        /// The node that follows `node` with a member whose opcode is `opcode`, or zero.
        @inline(__always)
        func child(of node: Int, _ opcode: Int) -> Int {
            let opcode = Int(canonical[opcode])
            var index = Self.edgeHash(node: node, opcode: opcode) & edgeMask
            while true {
                let child = Int(edges[index])
                if child == 0 || (Int(parents[child]) == node && Int(opcodes[child]) == opcode) { return child }
                index = (index &+ 1) & edgeMask
            }
        }

        /// The handler of the sequence that ends at `node`, or zero.
        @inline(__always)
        func handler(endingAt node: Int) -> CodeSlot {
            let sequence = Int(sequences[node])
            return sequence == 0 ? 0 : CodeSlot(handlers[sequence - 1])
        }
    }

    /// The handler of each fused sequence with the opcode of its first member,
    /// which is the instruction a reader of the code finds at that head slot.
    static var fusedSequenceHeadSlots: [(handler: CodeSlot, first: OpcodeID)] {
        guard let trie = fusedSequenceTrie else { return [] }
        var slots: [(handler: CodeSlot, first: OpcodeID)] = []
        var cursor = 0
        for sequence in 0..<fusedSequenceCount {
            slots.append((CodeSlot(trie.handlers[sequence]), OpcodeID(fusedSequenceMembers[cursor + 1])))
            cursor += Int(fusedSequenceMembers[cursor]) + 1
        }
        return slots
    }

    /// The handler of the longest fused sequence that the instructions with
    /// `opcodes` start with, or zero.
    static func fusedSequenceHandler(startingWith opcodes: [OpcodeID]) -> CodeSlot {
        guard let trie = fusedSequenceTrie, let first = opcodes.first else { return 0 }
        var node = trie.root(Int(first))
        var handler: CodeSlot = 0
        for opcode in opcodes.dropFirst() where node != 0 {
            node = trie.child(of: node, Int(opcode))
            if node != 0, trie.handler(endingAt: node) != 0 { handler = trie.handler(endingAt: node) }
        }
        return handler
    }

    private static let loadOpcode = Instruction.i32LoadMemory32(.init(pointer: .zero, result: .zero, offset: 0)).opcodeID
    private static let storeOpcode = Instruction.i32StoreMemory32(.init(pointer: .zero, value: .zero, offset: 0)).opcodeID

    private static let maskOpcode = Instruction.i32AndImm(.init(result: .zero, lhs: .zero, imm: 0)).opcodeID

    /// The instructions of a function being translated, for the installer to
    /// find the regions and fused sequences among them once the code is final.
    struct Sites: ~Copyable {
        /// The number of slots `i32LoadMemory32` and `i32StoreMemory32` take.
        private static let memory32Width = 2

        private struct Site {
            let offset: UInt32
            let opcode: UInt16
            /// False for a branch to a label: nothing starts at one.
            let startsRegion: Bool
        }

        /// Every instruction in order: a sequence is matched along them.
        private var sites: GrowableBuffer<Site>
        /// The indices in ``sites`` of the loads and stores the pair and
        /// masked-update regions can start at.
        private var memorySites: GrowableBuffer<UInt32>
        private let loadOpcode = UInt16(NativeRegionCatalog.loadOpcode)
        private let storeOpcode = UInt16(NativeRegionCatalog.storeOpcode)
        /// False for a function whose code gets no regions: nothing is recorded.
        let isEnabled: Bool

        init(isEnabled: Bool, scratch: TranslationScratch) {
            self.isEnabled = isEnabled
            self.sites = GrowableBuffer(reusing: &scratch.regionSites, capacity: 64)
            self.memorySites = GrowableBuffer(reusing: &scratch.memoryRegionSites)
        }

        consuming func recycle(into scratch: TranslationScratch) {
            sites.recycle(into: &scratch.regionSites)
            memorySites.recycle(into: &scratch.memoryRegionSites)
        }

        /// - Parameter startsRegion: whether a region or sequence may start at the
        ///   instruction; any instruction can be a later member of one.
        @inline(__always)
        mutating func record(_ opcode: OpcodeID, at offset: Int, startsRegion: Bool) {
            guard isEnabled else { return }
            let opcode = UInt16(truncatingIfNeeded: opcode)
            if opcode == loadOpcode || opcode == storeOpcode {
                memorySites.append(UInt32(truncatingIfNeeded: sites.count))
            }
            sites.append(Site(offset: UInt32(truncatingIfNeeded: offset), opcode: opcode, startsRegion: startsRegion))
        }

        mutating func rewind(to offset: Int) {
            guard isEnabled else { return }
            while let last = sites.last, Int(last.offset) >= offset { _ = sites.popLast() }
            while let last = memorySites.last, Int(last) >= sites.count { _ = memorySites.popLast() }
        }

        mutating func install(
            into buffer: UnsafeMutableBufferPointer<CodeSlot>, allocator: ISeqAllocator,
            stackLayout: StackLayout, constants: [UntypedValue], hasPrivateMemory: Bool, fusesSequences: Bool
        ) {
            guard isEnabled, !sites.isEmpty else { return }
            let base = buffer.baseAddress.unsafelyUnwrapped
            let end = base + buffer.count
            if hasPrivateMemory, stackLayout.parameterArea.type.results.isEmpty,
                stackLayout.parameterArea.type.parameters == [.i32],
                let frameSizeIndex = constants.firstIndex(of: .i32(48)),
                let leaf = NativeRegionCatalog.matchMaskedUpdateReturn(
                    base: base, end: end, frameSizeConstant: stackLayout.constReg(frameSizeIndex)),
                leaf.pointer == stackLayout.localReg(0)
            {
                let instruction = Instruction.nativeI32MaskedUpdateReturn(leaf)
                base.pointee = instruction.headSlotInline(threadingModel: .direct)
                var immediate = base + 1
                instruction.emitImmediate {
                    immediate.pointee = $0
                    immediate += 1
                }
            }
            sites.withUnsafeMutableBufferPointer { sites in
                memorySites.withUnsafeMutableBufferPointer { memorySites in
                    Self.installMemoryRegions(
                        sites: UnsafeBufferPointer(sites), memorySites: UnsafeBufferPointer(memorySites),
                        loadOpcode: loadOpcode, storeOpcode: storeOpcode, base: base, end: end, allocator: allocator)
                }
                Self.installSequencesAndPatterns(
                    sites: UnsafeBufferPointer(sites), base: base, end: end,
                    trie: fusesSequences ? NativeRegionCatalog.fusedSequenceTrie : nil)
            }
        }

        private static func installMemoryRegions(
            sites: UnsafeBufferPointer<Site>, memorySites: UnsafeBufferPointer<UInt32>,
            loadOpcode: UInt16, storeOpcode: UInt16, base: Pc, end: Pc, allocator: ISeqAllocator
        ) {
            guard !memorySites.isEmpty else { return }
            // The matchers below decode instructions. Look at the head slot of the one
            // after the candidate first, which rules out nearly all of them.
            func isFollowed(_ entry: Pc, by head: CodeSlot) -> Bool {
                end - entry > Self.memory32Width && entry[Self.memory32Width] == head
            }
            let maskHead = CodeSlot(Instruction.handler(opcodeID: NativeRegionCatalog.maskOpcode))
            for index in memorySites where sites[Int(index)].opcode == loadOpcode {
                let entry = base + Int(sites[Int(index)].offset)
                guard isFollowed(entry, by: maskHead) else { continue }
                if let region = NativeRegionCatalog.matchMaskedUpdate(at: entry, base: base, end: end) {
                    let instruction = Instruction.nativeI32MaskedUpdate(.init(rawRegion: allocator.allocateNativeRegion(region)))
                    entry.pointee = instruction.headSlotInline(threadingModel: .direct)
                    instruction.emitImmediate { entry[1] = $0 }
                }
            }
            let loadHead = CodeSlot(Instruction.handler(opcodeID: OpcodeID(loadOpcode)))
            var nextLoadStart = 0
            for index in memorySites where sites[Int(index)].opcode == loadOpcode {
                let start = Int(sites[Int(index)].offset)
                let entry = base + start
                guard start >= nextLoadStart, isFollowed(entry, by: loadHead) else { continue }
                if let pair = NativeRegionCatalog.matchLoadPair(at: entry, end: end) {
                    entry.pointee = pair.headSlotInline(threadingModel: .direct)
                    nextLoadStart = start + 4
                }
            }
            let storeHead = CodeSlot(Instruction.handler(opcodeID: OpcodeID(storeOpcode)))
            var nextStoreStart = 0
            for index in memorySites where sites[Int(index)].opcode == storeOpcode {
                let start = Int(sites[Int(index)].offset)
                let entry = base + start
                guard start >= nextStoreStart, isFollowed(entry, by: storeHead) else { continue }
                if let pair = NativeRegionCatalog.matchStorePair(at: entry, end: end) {
                    entry.pointee = pair.headSlotInline(threadingModel: .direct)
                    nextStoreStart = start + 4
                }
            }
        }

        private static func installSequencesAndPatterns(
            sites: UnsafeBufferPointer<Site>, base: Pc, end: Pc, trie: FusedSequenceTrie?
        ) {
            let table = NativeRegionCatalog.patternTable
            let handlers = Instruction.handlers
            var nextStart = 0
            // In order, so that the instructions after a site are still as
            // they were emitted when it is matched.
            for index in sites.indices {
                let site = sites[index]
                guard site.startsRegion else { continue }
                let opcode = Int(site.opcode)
                let start = Int(site.offset)
                let entry = base + start
                // A fused sequence covers its members only by its entry, so the
                // sites inside it get their own: a branch into a sequence
                // then runs fused code as well.
                // It also takes the place of a pattern that starts here: measured,
                // the sequences are the faster of the two where both match.
                //
                // A member counts only while its head slot is the one it was
                // emitted with: a region installed above may have taken it.
                if let trie {
                    var node = trie.root(opcode)
                    if node != 0, entry.pointee == CodeSlot(handlers[opcode]) {
                        var handler: CodeSlot = 0
                        var next = index + 1
                        while next < sites.count {
                            let member = sites[next]
                            node = trie.child(of: node, Int(member.opcode))
                            guard node != 0, base[Int(member.offset)] == CodeSlot(handlers[Int(member.opcode)]) else { break }
                            let ending = trie.handler(endingAt: node)
                            if ending != 0 { handler = ending }
                            next += 1
                        }
                        if handler != 0 {
                            entry.pointee = handler
                            continue
                        }
                    }
                }
                // Patterns do not start inside one another.
                let range = table.ranges[opcode]
                guard range.start != range.end, start >= nextStart else { continue }
                let remaining = end - entry
                patterns: for index in Int(range.start)..<Int(range.end) {
                    let pattern = table.entries[index]
                    guard Int(pattern.width) <= remaining, entry[Int(pattern.secondOffset)] == pattern.second else { continue }
                    for member in Int(pattern.memberStart)..<Int(pattern.memberEnd)
                    where entry[Int(table.memberOffsets[member])] != table.memberHeads[member] {
                        continue patterns
                    }
                    entry.pointee = pattern.entry
                    nextStart = start + Int(pattern.width)
                    break
                }
            }
        }
    }

    fileprivate struct MaskedUpdate {
        let pointer: VReg
        let loaded: VReg
        let firstResult: VReg
        let testedResult: VReg
        let updated: VReg
        let memoryOffset: UInt32
        let firstMask: UInt32
        let testedMask: UInt32
        let expected: UInt32
        let delta: UInt32
        let lowerBound: Int32
        /// Relative to the PC after the entry instruction's immediate.
        let maskedExit: Int32
        let updateExit: Int32
        let storedExit: Int32
    }

    private static func next(_ pc: inout Pc, end: Pc) -> Instruction? {
        guard pc < end else { return nil }
        return Instruction.load(from: &pc, threadingModel: .direct)
    }

    private static func matchLoadPair(at entry: Pc, end: Pc) -> Instruction? {
        var pc = entry
        guard case .i32LoadMemory32(let first)? = next(&pc, end: end),
            case .i32LoadMemory32(let second)? = next(&pc, end: end),
            first.pointer == second.pointer, first.result != first.pointer
        else { return nil }
        return .nativeI32LoadPair(first)
    }

    private static func matchStorePair(at entry: Pc, end: Pc) -> Instruction? {
        var pc = entry
        guard case .i32StoreMemory32(let first)? = next(&pc, end: end),
            case .i32StoreMemory32(let second)? = next(&pc, end: end),
            first.pointer == second.pointer
        else { return nil }
        return .nativeI32StorePair(first)
    }

    /// A void function's fast path from entry to its return. Every frame slot
    /// written along the path dies here. The only guest-visible writes are the
    /// checked memory store and an i32 global adjustment that cancels itself.
    private static func matchMaskedUpdateReturn(
        base: Pc, end: Pc, frameSizeConstant: VReg
    ) -> Instruction.NativeI32MaskedUpdateReturnOperand? {
        var pc = base
        guard case .i32GlobalSubSet(let enter)? = next(&pc, end: end),
            enter.rhs == frameSizeConstant
        else { return nil }
        let origin = pc
        guard case .brIfNot(let nullBranch)? = next(&pc, end: end),
            let region = matchMaskedUpdate(at: pc, base: base, end: end),
            nullBranch.condition == LVReg(region.pointer), enter.result != region.pointer,
            region.memoryOffset == 4, region.testedMask == 254, region.expected == 2,
            region.delta == UInt32(bitPattern: -512), region.lowerBound == 0,
            enter.result != region.loaded, enter.result != region.firstResult,
            enter.result != region.testedResult, enter.result != region.updated
        else { return nil }

        // The region's offsets are based just after the original load.
        guard case .i32LoadMemory32? = next(&pc, end: end) else { return nil }
        pc += Int(region.storedExit)
        guard case .br(let branch)? = next(&pc, end: end) else { return nil }
        let restore = pc - base + Int(branch)
        guard (0..<(end - base)).contains(restore) else { return nil }
        pc = base + restore
        guard case .i32AddImmGlobalSet(let leave)? = next(&pc, end: end),
            leave.rawGlobal == enter.rawGlobal, leave.lhs == enter.result, leave.imm == 48,
            case ._return? = next(&pc, end: end),
            let returnOffset = UInt16(exactly: pc - origin)
        else { return nil }
        return .init(rawGlobal: enter.rawGlobal, frame: enter.result, frameSize: enter.rhs, pointer: region.pointer, returnOffset: returnOffset)
    }

    /// Recognizes a load and two masks of the loaded word, then follows the
    /// comparison's taken edge to an immediate add, signed test and store.
    /// The two exits preserve every slot written by the original handlers.
    private static func matchMaskedUpdate(at entry: Pc, base: Pc, end: Pc) -> MaskedUpdate? {
        var pc = entry
        guard case .i32LoadMemory32(let load)? = next(&pc, end: end) else { return nil }
        let origin = pc
        guard case .i32AndImm(let firstMask)? = next(&pc, end: end),
            case .i32AndImm(let testedMask)? = next(&pc, end: end),
            case .brIfI32NeImm(let maskedBranch)? = next(&pc, end: end),
            firstMask.lhs == load.result, testedMask.lhs == load.result,
            firstMask.result != load.result, testedMask.result != load.result,
            maskedBranch.lhs == testedMask.result
        else { return nil }
        let maskedExit = pc - origin
        let updateStart = pc - base + Int(maskedBranch.offset)
        guard (0..<(end - base)).contains(updateStart) else { return nil }
        pc = base + updateStart
        guard case .i32AddImm(let update)? = next(&pc, end: end),
            case .brIfI32LtSImm(let signedBranch)? = next(&pc, end: end),
            update.lhs == load.result, signedBranch.lhs == update.result
        else { return nil }
        let updateExit = pc - origin + Int(signedBranch.offset)
        guard case .i32StoreMemory32(let store)? = next(&pc, end: end),
            store.pointer == load.pointer, store.offset == load.offset, store.value == update.result,
            load.pointer != load.result, load.pointer != firstMask.result,
            load.pointer != testedMask.result, load.pointer != update.result,
            let maskedExit = Int32(exactly: maskedExit),
            let updateExit = Int32(exactly: updateExit),
            let storedExit = Int32(exactly: pc - origin)
        else { return nil }
        return MaskedUpdate(
            pointer: load.pointer, loaded: load.result, firstResult: firstMask.result,
            testedResult: testedMask.result, updated: update.result, memoryOffset: load.offset,
            firstMask: UInt32(bitPattern: firstMask.imm), testedMask: UInt32(bitPattern: testedMask.imm),
            expected: maskedBranch.i32, delta: UInt32(bitPattern: update.imm), lowerBound: signedBranch.imm,
            maskedExit: maskedExit, updateExit: updateExit, storedExit: storedExit)
    }
}

extension Execution {
    @inline(__always)
    mutating func nativeI64SubCall(sp: Sp, pc: Pc, immediate: Instruction.Copy2CallOperand) -> (Pc, CodeSlot) {
        if _fastPath(hasStackSpace(at: sp.advanced(by: immediate.dest0))) {
            // Both sources are read before the potentially overlapping result.
            let result = sp[i64: immediate.source0] &- sp[i64: immediate.source1]
            sp[i64: immediate.arguments] = result
            return pc.next()
        }

        let first = sp[immediate.source0]
        let second = sp[immediate.source1]
        sp[immediate.arguments] = first
        sp[immediate.dest1] = second
        return (pc - 2, store.value.engine.internalCallSlowSlot)
    }

    @inline(__always)
    private func tryNativeMaskedUpdate(object: UInt64, md: Md, ms: Ms) -> Bool {
        guard _fastPath(object != 0 && object &+ 8 <= UInt64(ms)) else { return false }
        let word = md.unsafelyUnwrapped + Self.checkedByteOffset(object &+ 4)
        let loaded = UInt32(littleEndian: word.loadUnaligned(as: UInt32.self))
        let updated = loaded &- 512
        guard _fastPath(loaded & 254 != 2 && Int32(bitPattern: updated) >= 0) else { return false }
        word.bindMemory(to: UInt32.self, capacity: 1).pointee = updated.littleEndian
        return true
    }

    @inline(__always)
    mutating func nativeI32MaskedUpdateCall(sp: Sp, pc: Pc, md: Md, ms: Ms, immediate: Instruction.CopyCallOperand) -> (Pc, CodeSlot) {
        let limit = sp.advanced(by: immediate.dest)
        if _fastPath(hasStackSpace(at: limit)),
            tryNativeMaskedUpdate(object: UInt64(sp[i32: immediate.source]), md: md, ms: ms)
        {
            return pc.next()
        }

        // Recover the ordinary copy-and-call continuation. Small callees can
        // use the normal fast frame entry after a failed native guard.
        sp[immediate.arguments] = sp[immediate.source]
        let call = Instruction.CallOperand(rawCallee: immediate.rawCallee, arguments: immediate.arguments, spAddend: immediate.spAddend)
        if call.callee.assumeCompiled().0.hasSmallFrameInit {
            return (pc - 2, Instruction.internalCall(call).headSlotInline(threadingModel: .direct))
        }
        return (pc - 2, store.value.engine.internalCallSlowSlot)
    }

    @inline(__always)
    mutating func nativeI32MaskedUpdateSlotCall(sp: Sp, pc: Pc, md: Md, ms: Ms, immediate: Instruction.NativeI32MaskedUpdateSlotCallOperand) -> (Pc, CodeSlot) {
        let limit = sp.advanced(by: LVReg(storage: Int32(immediate.stackLimit)))
        if _fastPath(hasStackSpace(at: limit)),
            tryNativeMaskedUpdate(object: UInt64(sp[i32: immediate.arguments]), md: md, ms: ms)
        {
            return pc.next()
        }

        // The packed stack bound occupies CallOperand's padding. The original
        // two-slot call is still readable by the interpreter on a side exit.
        return (pc - 2, store.value.engine.internalCallSlowSlot)
    }

    @inline(__always)
    mutating func nativeI32MaskedUpdateReturn(sp: inout Sp, pc: Pc, md: inout Md, ms: inout Ms, immediate: Instruction.NativeI32MaskedUpdateReturnOperand) -> (Pc, CodeSlot) {
        if tryNativeMaskedUpdate(object: UInt64(sp[i32: immediate.pointer]), md: md, ms: ms) {
            return _return(sp: &sp, pc: pc + Int(immediate.returnOffset), md: &md, ms: &ms)
        }

        // Private memory can be read again on a side exit. Replay from the
        // original entry, including the global adjustment before a load trap.
        i32GlobalSubSet(sp: sp, immediate: .init(rawGlobal: immediate.rawGlobal, result: immediate.frame, rhs: immediate.frameSize))
        return pc.next()
    }

    @inline(__always)
    mutating func nativeI32MaskedUpdate(sp: Sp, pc: Pc, md: Md, ms: Ms, immediate: Instruction.NativeI32MaskedUpdateOperand) -> (Pc, CodeSlot) {
        let region = UnsafePointer<NativeRegionCatalog.MaskedUpdate>(bitPattern: UInt(truncatingIfNeeded: immediate.rawRegion))
            .unsafelyUnwrapped
        // The descriptor and VM frame are disjoint. Load operands at their
        // point of use so untaken exits do not keep offsets live in registers.
        let address = UInt64(sp[i32: region.pointee.pointer]) &+ UInt64(region.pointee.memoryOffset)
        if _slowPath(address &+ 4 > UInt64(ms)) {
            // Match the original load's trap PC, before writing any slots.
            return (pc + 1, Instruction.memoryOutOfBoundsTrapHeadSlot)
        }

        let source = md.unsafelyUnwrapped + Self.checkedByteOffset(address)
        let loaded = UInt32(littleEndian: source.loadUnaligned(as: UInt32.self))
        let tested = loaded & region.pointee.testedMask
        sp[i32: region.pointee.loaded] = loaded
        sp[i32: region.pointee.firstResult] = loaded & region.pointee.firstMask
        sp[i32: region.pointee.testedResult] = tested
        if tested == region.pointee.expected {
            return (pc + Int(region.pointee.maskedExit)).next()
        }

        let updated = loaded &+ region.pointee.delta
        sp[i32: region.pointee.updated] = updated
        if Int32(bitPattern: updated) < region.pointee.lowerBound {
            return (pc + Int(region.pointee.updateExit)).next()
        }

        // The checked load and this store access the same address and width.
        source.bindMemory(to: UInt32.self, capacity: 1).pointee = updated.littleEndian
        return (pc + Int(region.pointee.storedExit)).next()
    }
}

extension Execution {
    @inline(__always)
    mutating func nativeI32LoadPair(sp: Sp, pc: Pc, md: Md, ms: Ms, immediate: Instruction.AccMemoryPointerResultOperand) -> (Pc, CodeSlot) {
        let first = immediate
        var end = pc + 1
        let second = Instruction.AccMemoryPointerResultOperand.load(from: &end)
        let base = UInt64(sp[i32: first.pointer])
        if _fastPath(base &+ UInt64(max(first.offset, second.offset)) &+ 4 <= UInt64(ms)) {
            let data = md.unsafelyUnwrapped + Self.checkedByteOffset(base)
            sp[i32: first.result] = UInt32(littleEndian: data.loadUnaligned(fromByteOffset: Int(truncatingIfNeeded: first.offset), as: UInt32.self))
            sp[i32: second.result] = UInt32(littleEndian: data.loadUnaligned(fromByteOffset: Int(truncatingIfNeeded: second.offset), as: UInt32.self))
            return end.next()
        }
        // The second access might trap even when the first succeeds.
        if let trap = memoryLoad32(sp: sp, md: md, ms: ms, immediate: first) {
            return (pc + 1, trap.directThreadedHeadSlot)
        }
        return pc.next()
    }

    @inline(__always)
    mutating func nativeI32StorePair(sp: Sp, pc: Pc, md: Md, ms: Ms, immediate: Instruction.I32StoreMemory32Operand) -> (Pc, CodeSlot) {
        let first = immediate
        var end = pc + 1
        let second = Instruction.I32StoreMemory32Operand.load(from: &end)
        let base = UInt64(sp[i32: first.pointer])
        if _fastPath(base &+ UInt64(max(first.offset, second.offset)) &+ 4 <= UInt64(ms)) {
            let data = md.unsafelyUnwrapped + Self.checkedByteOffset(base)
            (data + Int(truncatingIfNeeded: first.offset)).bindMemory(to: UInt32.self, capacity: 1).pointee = sp[i32: first.value].littleEndian
            (data + Int(truncatingIfNeeded: second.offset)).bindMemory(to: UInt32.self, capacity: 1).pointee = sp[i32: second.value].littleEndian
            return end.next()
        }
        if let trap = memoryStore32(sp: sp, md: md, ms: ms, immediate: first) {
            return (pc + 1, trap.directThreadedHeadSlot)
        }
        return pc.next()
    }
}
