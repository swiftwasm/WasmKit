import WasmParser
import WasmTypes

struct CFunctionEmitter: AnyInstructionVisitor {
    typealias VisitorError = any Error
    enum Kind { case function, block, loop, conditional }

    struct Frame {
        let kind: Kind
        let label: Int
        let base: Int
        let parameters: Int
        let results: Int
        let entered: Bool
        var targeted = false
        var hasElse = false
    }

    private struct Segment {
        let body: String
        let incomingHeight: Int
        let labels: Set<String>
        let targets: Set<String>

        var hasLocalTargets: Bool { targets.isSubset(of: labels) }
    }

    let module: CEmitter
    let function: GuestFunction
    let continuationLayout: StackLayout?
    let typedLeaf: Bool
    let typedCallees: Set<FunctionIndex>
    let bindLiterals: Bool
    /// Set for an accelerator body, which reads what its slots stand for from a link record.
    let accelerated: AcceleratorBody?
    private var nextUse = 0
    private var slot: Int?
    private var makesCalls = false
    private var literalCount = 0
    var binaryOffset = 0
    var height = 0
    var maxHeight = 0
    var frames: [Frame]
    var reachable = true
    var nextLabel = 1
    var body = ""
    var directCallees: Set<Int> = []
    var continuationCalls: [CContinuationSite] = []
    private var precedingSegments: [Segment] = []
    private var incomingHeight = 0
    private var segmentLabels: Set<String> = []
    private var segmentTargets: Set<String> = []
    let splitClosedResumes: Bool
    var usesContinuationMemory = false
    var usesContinuationUnreachable = false
    var usesContinuationIntegerTraps = false
    private var hasBranch = false
    private var continuationGlobalCount = 0

    init(
        module: CEmitter, function: GuestFunction, continuationLayout: StackLayout? = nil,
        typedLeaf: Bool = false, typedCallees: Set<FunctionIndex> = [], bindLiterals: Bool = false,
        splitClosedResumes: Bool = false, accelerated: AcceleratorBody? = nil
    ) throws {
        self.module = module
        self.function = function
        self.continuationLayout = continuationLayout
        self.typedLeaf = typedLeaf
        self.typedCallees = typedCallees
        self.bindLiterals = bindLiterals
        self.splitClosedResumes = splitClosedResumes
        self.accelerated = accelerated
        for local in function.code.locals { _ = try CEmitter.cType(local) }
        frames = [.init(kind: .function, label: 0, base: 0, parameters: 0, results: function.type.results.count, entered: true)]
    }

    func finish() -> String {
        var result = typedLeaf || (accelerated != nil && !makesCalls) ? "" : "wk_enter(ctx);\n"
        if accelerated != nil { result += "WK_MEMORY_VARIABLES\n" }
        for (index, type) in function.type.parameters.enumerated() {
            result += "uint64_t l\(index) = \(CEmitter.encode("p\(index)", as: type));\n"
        }
        for index in function.code.locals.indices {
            result += "uint64_t l\(function.type.parameters.count + index) = 0;\n"
        }
        for index in 0..<maxHeight { result += "uint64_t s\(index);\n" }
        return result + body
    }

    func finishContinuation(symbolPrefix: String) -> String {
        let layout = continuationLayout!
        let localCount = function.type.parameters.count + function.code.locals.count
        let isLeaf = continuationCalls.isEmpty
        var result = ""
        var localDeclarations = ""
        for index in 0..<localCount {
            let local = UInt32(index)
            let slot = layout.localSlotIndex(local)
            let isParameter = layout.isParameter(local)
            let storage = bindLiterals && isParameter ? "WK_PARAMETERS[\(slot + layout.entryOffset)]" : "sp[\(slot)]"
            if isLeaf {
                // A leaf never resumes from another instruction handler, so
                // only its parameters need to be read from the guest frame.
                localDeclarations += "uint64_t l\(index) = \(isParameter ? storage : "0");\n"
            } else {
                result += "#define l\(index) \(storage)\n"
            }
        }
        let segments = precedingSegments + [currentSegment]
        let usesFixedOperands = bindLiterals || continuationGlobalCount != 0 || usesContinuationUnreachable || usesContinuationIntegerTraps || (hasBranch && !continuationCalls.isEmpty)
        var resumeOffsets = [0]
        if usesFixedOperands {
            let trapOffset = usesContinuationMemory ? 1 : 0
            let integerTrapBase = trapOffset + (usesContinuationUnreachable ? 1 : 0)
            let globalBase = integerTrapBase + (usesContinuationIntegerTraps ? 2 : 0)
            if usesContinuationIntegerTraps {
                result += "#define WK_DIVIDE_BY_ZERO_HEAD wk_base[\(integerTrapBase)]\n"
                result += "#define WK_INTEGER_OVERFLOW_HEAD wk_base[\(integerTrapBase + 1)]\n"
            }
            var offset = globalBase + continuationGlobalCount
            if bindLiterals {
                result += "#define WK_PARAMETERS (sp - wk_base[\(offset)])\n"
                result += "#define WK_LITERAL(index) wk_base[\(offset + 1) + (index)]\n"
                offset += 1 + literalCount
            }
            if usesContinuationUnreachable { result += "#define WK_UNREACHABLE_HEAD wk_base[\(trapOffset)]\n" }
            result += "#define WK_GLOBAL_STORAGE(index) ((void *)(uintptr_t)wk_base[\(globalBase) + (index)])\n"
            for (index, call) in continuationCalls.enumerated() {
                result += "#define WK_CALL_SLOT_\(index) \(offset + call.frameOperandSlots)\n"
                offset += call.slotsBeforeResume
                if !call.isTyped {
                    offset += 1
                    resumeOffsets.append(offset)
                    if usesContinuationMemory { offset += 1 }
                }
            }
            result += "#define WK_CALL_OPERANDS(index, pc) (wk_base + WK_CALL_SLOT_ ## index)\n"
            result += "#define WK_RETURN_OPERANDS(pc) (wk_base + \(offset))\n"
            result += "#define WK_ADVANCE_OPERANDS(pc, operands) ((void)0)\n"
        } else {
            for (index, call) in continuationCalls.enumerated() {
                result += "#define WK_CALL_SLOT_\(index) \(call.frameOperandSlots)\n"
            }
            result += "#define WK_CALL_OPERANDS(index, pc) ((uint64_t *)pc + WK_CALL_SLOT_ ## index)\n"
            result += "#define WK_RETURN_OPERANDS(pc) ((uint64_t *)pc)\n"
            result += "#define WK_ADVANCE_OPERANDS(pc, operands) ((pc) = (operands) + \(CContinuationCall.slotsBeforeResume))\n"
        }
        // Only branches need labels shared across native resumes. A straight-line
        // resume can recover the fixed operand base and execute its segment directly.
        let sharedBody = hasBranch && segments.count > 1
        let specializesResumes = sharedBody && segments.count <= 9 && segments.reduce(0) { $0 + $1.body.utf8.count } <= 48 * 1024
        let splitSharedBody = sharedBody && splitClosedResumes && !specializesResumes
        var owners: [String: Int] = [:]
        if splitSharedBody {
            for (index, segment) in segments.enumerated() {
                for label in segment.labels { owners[label] = index }
            }
        }
        let groups = splitSharedBody ? Self.resumeGroups(segments, owners: owners) : [Array(segments.indices)]
        var groupForSegment = Array(repeating: 0, count: segments.count)
        func bodyName(_ group: Int) -> String {
            group == 0 ? "\(symbolPrefix)_body" : "\(symbolPrefix)_body_group_\(group)"
        }
        if sharedBody {
            // Use the dead integer accumulator for the resume number. Each
            // public entry reconstructs the operand base before tail-entering
            // this body. Inline short bodies so Clang can remove the switch
            // and unreachable paths at each constant resume.
            let attributes = specializesResumes ? "__attribute__((always_inline)) static inline " : "__attribute__((noinline)) static "
            for (groupIndex, group) in groups.enumerated() {
                for index in group { groupForSegment[index] = groupIndex }
                if group.count == 1 { continue }
                result += attributes + continuationDeclaration(bodyName(groupIndex))
                result += "uint64_t *wk_base = pc;\n"
                if usesContinuationMemory { result += "uintptr_t wk_memory_trap = *wk_base;\n" }
                for slot in 0..<maxHeight { result += "uint64_t s\(slot);\n" }
                result += "switch (ireg) {\n"
                for index in group {
                    result += index == 0 ? "case 0: break;\n" : "case \(index): goto WK_RESUME_\(index);\n"
                }
                result += "default: __builtin_unreachable();\n}\n"
                for index in group {
                    let segment = segments[index]
                    if index != 0 {
                        result += "WK_RESUME_\(index):;\n"
                        for slot in 0..<segment.incomingHeight { result += "s\(slot) = sp[\(slot)];\n" }
                    }
                    result += segment.body
                }
                result += "}\n"
            }
        }
        for (index, segment) in segments.enumerated() {
            let symbol = index == 0 ? "\(symbolPrefix)_entry" : "\(symbolPrefix)_resume_\(index)"
            result += continuationDeclaration(symbol)
            if index == 0 { result += "WK_COUNT_ENTER(sp);\n" }
            let copiedSegments = splitSharedBody ? Self.closedResumeGroup(startingAt: index, segments: segments, owners: owners) : nil
            let standalone = copiedSegments != nil
            if sharedBody && !standalone {
                result += """
                    WASMKIT_TC_MUSTTAIL return \(bodyName(groupForSegment[index]))(
                        sp, (uint64_t *)pc - \(resumeOffsets[index]), md, ms, \(index), freg, state);
                    }

                    """
                continue
            }
            if standalone {
                result += "pc = (uint64_t *)pc - \(resumeOffsets[index]);\nireg = \(index);\n"
            }
            if usesFixedOperands {
                let operandBase = index == 0 || standalone ? "pc" : "(uint64_t *)pc - \(resumeOffsets[index])"
                result += "uint64_t *wk_base = \(operandBase);\n"
                if usesContinuationMemory { result += "uintptr_t wk_memory_trap = *wk_base;\n" }
            } else if usesContinuationMemory {
                result += "uintptr_t wk_memory_trap = *(const uint64_t *)pc;\npc = (uint64_t *)pc + 1;\n"
            }
            result += localDeclarations
            for slot in 0..<maxHeight {
                let initialValue = slot < segment.incomingHeight ? " = sp[\(slot)]" : ""
                result += "uint64_t s\(slot)\(initialValue);\n"
            }
            result += segment.body
            // Only the public resume reloads from the frame. A Wasm branch
            // into another copied segment carries the current C operands.
            // Every segment ends in a tail dispatch, so there is no fallthrough.
            for extra in copiedSegments ?? [] { result += segments[extra].body }
            result += "}\n"
        }
        result += "#undef WK_CALL_OPERANDS\n#undef WK_RETURN_OPERANDS\n#undef WK_ADVANCE_OPERANDS\n"
        if usesFixedOperands {
            result += "#undef WK_GLOBAL_STORAGE\n#undef WK_UNREACHABLE_HEAD\n"
            if usesContinuationIntegerTraps { result += "#undef WK_DIVIDE_BY_ZERO_HEAD\n#undef WK_INTEGER_OVERFLOW_HEAD\n" }
            if bindLiterals { result += "#undef WK_PARAMETERS\n#undef WK_LITERAL\n" }
        }
        for index in continuationCalls.indices { result += "#undef WK_CALL_SLOT_\(index)\n" }
        if !isLeaf {
            for index in 0..<localCount { result += "#undef l\(index)\n" }
        }
        return result
    }

    /// Group both ends of a native branch so C operands can stay live across
    /// the branch. Calls and public resumes still use the existing slot ABI.
    private static func resumeGroups(_ segments: [Segment], owners: [String: Int]) -> [[Int]] {
        var neighbors = Array(repeating: [Int](), count: segments.count)
        for (index, segment) in segments.enumerated() {
            for label in segment.targets {
                // If a target has no recorded owner, keep the original body.
                guard let target = owners[label] else { return [Array(segments.indices)] }
                if target == index { continue }
                neighbors[index].append(target)
                neighbors[target].append(index)
            }
        }
        var groups: [[Int]] = []
        var visited = Array(repeating: false, count: segments.count)
        for root in segments.indices where !visited[root] {
            var group = [root]
            var pending = [root]
            visited[root] = true
            while let index = pending.popLast() {
                for next in neighbors[index] where !visited[next] {
                    visited[next] = true
                    group.append(next)
                    pending.append(next)
                }
            }
            groups.append(group.sorted())
        }
        return groups
    }

    /// Returns the extra segments needed to keep every branch in the wrapper.
    /// Keep larger groups in the shared body to bound code duplication.
    private static func closedResumeGroup(startingAt root: Int, segments: [Segment], owners: [String: Int]) -> [Int]? {
        if segments[root].hasLocalTargets { return [] }
        let segmentLimit = 3
        let byteLimit = 24 * 1024
        var visited = Set([root])
        var pending = [root]
        var bytes = segments[root].body.utf8.count
        while let next = pending.popLast() {
            for label in segments[next].targets {
                guard let target = owners[label] else { return nil }
                if visited.insert(target).inserted {
                    bytes += segments[target].body.utf8.count
                    guard visited.count <= segmentLimit && bytes <= byteLimit else { return nil }
                    pending.append(target)
                }
            }
        }
        visited.remove(root)
        return visited.sorted()
    }

    private var currentSegment: Segment {
        Segment(body: body, incomingHeight: incomingHeight, labels: segmentLabels, targets: segmentTargets)
    }

    private mutating func endSegment(resumingAt height: Int) {
        precedingSegments.append(currentSegment)
        self.height = height
        incomingHeight = height
        body = ""
        segmentLabels.removeAll()
        segmentTargets.removeAll()
    }

    private mutating func emitLabel(_ label: String) {
        if splitClosedResumes { segmentLabels.insert(label) }
        body += "\(label):;\n"
    }

    private mutating func emitGoto(_ target: String) {
        if splitClosedResumes { segmentTargets.insert(target) }
        body += "goto \(target);\n"
    }

    private func continuationDeclaration(_ symbol: String) -> String {
        """
        WASMKIT_TC_CC void \(symbol)(
            Sp sp, Pc pc, Md md, Ms ms, uint64_t ireg, double freg,
            WASMKIT_TC_CONTEXT void *state) {

        """
    }

    private mutating func emitContinuationCall(_ index: FunctionIndex) throws {
        let imported = module.module.importedFunctionTypes.count
        guard Int(index) >= imported else { throw AOTError("continuation cannot call a host import") }
        let callee = module.module.functions[Int(index) - imported]
        let arguments = height - callee.type.parameters.count
        let delta = StackLayout.entryOffset(
            type: callee.type, localSlotCount: callee.code.locals.reduce(0) { $0 + $1.stackSlotCount },
            codeSize: callee.code.expression.count)
        guard VReg.canRepresent(slotIndex: arguments), LVReg.canRepresent(slotIndex: arguments + delta)
        else { throw AOTError("continuation call exceeds the frame slot range") }
        let isTyped = typedCallees.contains(index)
        let call = CContinuationCall(
            callee: index, arguments: arguments,
            calleeEntryOffset: isTyped ? delta : CContinuationCall.targetFrameWithImage, isTyped: isTyped)
        let operands = "WK_CALL_OPERANDS(\(continuationCalls.count), pc)"
        continuationCalls.append(.direct(call))
        if isTyped {
            let values = callee.type.parameters.enumerated().map { index, type in
                CEmitter.decode("s\(arguments + index)", as: type)
            }
            let args = (["sp", "pc", "md", "ms"] + values).joined(separator: ", ")
            body += "{\n" + call.cStackCheck(operands: operands)
            body += "WK_ADVANCE_OPERANDS(pc, operands);\n"
            height = arguments
            let expression = "wk_typed_\(index)(\(args))"
            if let type = callee.type.results.first {
                push(CEmitter.encode(expression, as: type))
            } else {
                body += expression + ";\n"
            }
            body += "}\n"
        } else {
            for slot in 0..<height {
                body += "sp[\(slot)] = s\(slot);\n"
            }
            body += "{\n" + call.cStackCheck(operands: operands) + call.cDispatch + "}\n"
            endSegment(resumingAt: arguments + callee.type.results.count)
            maxHeight = max(maxHeight, height)
        }
    }

    private mutating func emitContinuationIndirectCall(typeIndex: UInt32) throws {
        let type = try module.module.types.functionType(at: typeIndex)
        try CEmitter.check(type)
        let selector = height - 1
        let arguments = selector - type.parameters.count
        guard VReg.canRepresent(slotIndex: arguments), VReg.canRepresent(slotIndex: selector)
        else { throw AOTError("indirect continuation call exceeds the frame slot range") }
        let operand = "WK_CALL_OPERANDS(\(continuationCalls.count), pc)"
        continuationCalls.append(.indirect(type: typeIndex, arguments: arguments, selector: selector))
        for slot in 0..<height {
            body += "sp[\(slot)] = s\(slot);\n"
        }
        body += """
            {
            uint64_t *operands = \(operand);
            WK_COUNT_CALL();
            WASMKIT_TC_MUSTTAIL return ((wasmkit_tc_exec)(uintptr_t)*operands)(
                sp, operands + 1, md, ms, ireg, freg, state);
            }

            """
        endSegment(resumingAt: arguments + type.results.count)
        maxHeight = max(maxHeight, height)
    }

    mutating func pop() -> String {
        height -= 1
        return "s\(height)"
    }

    /// The constant offset of a memory access.
    func offset(_ memarg: MemArg) -> String {
        slot.map { "self[\($0 + 1)].bits" } ?? "UINT64_C(\(memarg.offset))"
    }

    mutating func push(_ expression: String) {
        body += "s\(height) = \(expression);\n"
        height += 1
        maxHeight = max(maxHeight, height)
    }

    mutating func begin(_ kind: Kind, _ type: BlockType) throws {
        let signature: FunctionType
        switch type {
        case .empty: signature = .init(parameters: [])
        case .type(let result): signature = .init(parameters: [], results: [result])
        case .funcType(let index): signature = try module.module.types.functionType(at: index)
        }
        let condition = kind == .conditional && reachable ? pop() : nil
        let label = nextLabel
        nextLabel += 1
        let parameters = signature.parameters.count
        frames.append(
            .init(
                kind: kind, label: label, base: height - (reachable ? parameters : 0),
                parameters: parameters, results: signature.results.count, entered: reachable))
        if let condition {
            body += "if (!(uint32_t)\(condition)) "
            emitGoto("E\(label)")
        }
        if kind == .loop { emitLabel("L\(label)") }
    }

    mutating func branch(_ depth: UInt32) {
        let index = frames.count - 1 - Int(depth)
        frames[index].targeted = true
        let frame = frames[index]
        let loop = frame.kind == .loop
        let arity = loop ? frame.parameters : frame.results
        // Branch values move downwards, so increasing index order preserves
        // the original values even when the source and destination overlap.
        for offset in 0..<arity where frame.base + offset != height - arity + offset {
            body += "s\(frame.base + offset) = s\(height - arity + offset);\n"
        }
        emitGoto("\(loop ? "L" : "B")\(frame.label)")
    }

    mutating func emitCall(_ type: FunctionType, target: String) throws {
        let arguments = type.parameters.reversed().map { CEmitter.decode(pop(), as: $0) }.reversed()
        let call: String
        if accelerated != nil {
            let result = try type.results.first.map(CEmitter.cType) ?? "void"
            let parameters = try type.parameters.map(CEmitter.cType)
            let signature = "\(result) (*)(\((["wk_instance *", "const wk_link *"] + parameters).joined(separator: ", ")))"
            call = "\(type.results.isEmpty ? "WK_CALL_VOID" : "WK_CALL")(\(target), (\(signature))\(arguments.map { ", " + $0 }.joined()))"
            makesCalls = true
        } else {
            call = "\(target)(\((["ctx"] + arguments).joined(separator: ", ")))"
        }
        if let result = type.results.first { push(CEmitter.encode(call, as: result)) } else { body += "\(call);\n" }
    }

    mutating func visit(_ instruction: WasmParser.Instruction) throws {
        if let accelerated {
            // Advance for unreachable instructions too, which the key includes.
            switch instruction {
            case .call, .callIndirect, .globalGet, .globalSet, .i32Const, .i64Const, .load, .store:
                slot = accelerated.uses[nextUse]
                nextUse += 1
            default: slot = nil
            }
        }
        if bindLiterals {
            switch instruction {
            case .i32Const, .i64Const: literalCount += 1
            default: break
            }
        }
        if continuationLayout != nil || typedLeaf {
            try checkContinuationInstruction(instruction)
        }
        switch instruction {
        case .block(let type):
            try begin(.block, type)
            return
        case .loop(let type):
            try begin(.loop, type)
            return
        case .if(let type):
            try begin(.conditional, type)
            return
        case .else:
            let index = frames.count - 1
            if reachable {
                emitGoto("B\(frames[index].label)")
                frames[index].targeted = true
            }
            frames[index].hasElse = true
            emitLabel("E\(frames[index].label)")
            reachable = frames[index].entered
            height = frames[index].base + frames[index].parameters
            return
        case .end:
            let frame = frames.removeLast()
            if frame.kind == .conditional && !frame.hasElse { emitLabel("E\(frame.label)") }
            emitLabel("B\(frame.label)")
            reachable =
                reachable || (frame.targeted && frame.kind != .loop)
                || (frame.kind == .conditional && frame.entered && !frame.hasElse)
            height = frame.base + frame.results
            if frame.kind == .function {
                if let layout = continuationLayout {
                    if reachable && !function.type.results.isEmpty {
                        let slot = layout.returnSlotIndex(0)
                        body += bindLiterals ? "WK_PARAMETERS[\(slot + layout.entryOffset)] = s0;\n" : "sp[\(slot)] = s0;\n"
                    }
                    body += """
                        WASMKIT_DEAD_ACCUMULATOR(uint64_t, dead_ireg);
                        WASMKIT_DEAD_ACCUMULATOR(double, dead_freg);
                        if (sp[-2] & 1) {
                            uint64_t *operands = WK_RETURN_OPERANDS(pc);
                            WASMKIT_TC_MUSTTAIL return ((wasmkit_tc_exec)(uintptr_t)*operands)(
                                sp, operands + 1, md, ms, dead_ireg, dead_freg, state);
                        }
                        uint64_t *resume = (uint64_t *)(uintptr_t)sp[-2];
                        Sp caller = (Sp)(uintptr_t)sp[-1];
                        WASMKIT_TC_MUSTTAIL return ((wasmkit_tc_exec)(uintptr_t)*resume)(
                            caller, resume + 1, md, ms, dead_ireg, dead_freg, state);

                        """
                } else {
                    if !typedLeaf && accelerated == nil { body += "wk_leave(ctx);\n" }
                    if let result = function.type.results.first {
                        // Unreachable functions still need a C return expression.
                        body += reachable ? "return \(CEmitter.decode("s0", as: result));\n" : "return 0;\n"
                    }
                }
            }
            return
        default: break
        }

        guard reachable else { return }
        switch instruction {
        case .unreachable:
            if continuationLayout != nil {
                usesContinuationUnreachable = true
                body += """
                    WASMKIT_TC_MUSTTAIL return ((wasmkit_tc_exec)(uintptr_t)WK_UNREACHABLE_HEAD)(
                        sp, pc, md, ms, ireg, freg, state);

                    """
            } else {
                body += "wk_trap(ctx, WK_UNREACHABLE);\n"
            }
            reachable = false
        case .nop: break
        case .br(let depth):
            branch(depth)
            reachable = false
        case .brIf(let depth):
            let condition = pop()
            body += "if ((uint32_t)\(condition)) {\n"
            branch(depth)
            body += "}\n"
        case .brTable(let table):
            let selector = pop()
            body += "switch ((uint32_t)\(selector)) {\n"
            for (index, depth) in table.labelIndices.enumerated() {
                body += "case \(index):\n"
                branch(depth)
            }
            body += "default:\n"
            branch(table.defaultIndex)
            body += "}\n"
            reachable = false
        case .return:
            branch(UInt32(frames.count - 1))
            reachable = false
        case .call(let index):
            if continuationLayout != nil {
                try emitContinuationCall(index)
            } else if let slot {
                try emitCall(module.signatures[Int(index)], target: "self[\(slot + 1)].target")
            } else {
                directCallees.insert(Int(index))
                try emitCall(module.signatures[Int(index)], target: "wk_f\(index)")
            }
        case .callIndirect(let index, let table):
            if continuationLayout != nil {
                try emitContinuationIndirectCall(typeIndex: index)
                return
            }
            guard table == 0 else { throw AOTError("unsupported table index \(table)") }
            let type = try module.module.types.functionType(at: index)
            try CEmitter.check(type)
            if let slot {
                let selector = pop()
                try emitCall(type, target: "wk_indirect(ctx, (uint32_t)\(selector), self[\(slot + 1)].bits)")
                return
            }
            let result = try type.results.first.map(CEmitter.cType) ?? "void"
            let parameters = try type.parameters.map(CEmitter.cType)
            let signature = (["wk_instance *"] + parameters).joined(separator: ", ")
            let selector = pop()
            let typeID = module.typeIDs[type] ?? -1
            try emitCall(type, target: "((\(result) (*)(\(signature)))wk_indirect(ctx, (uint32_t)\(selector), \(typeID)))")
        case .drop: _ = pop()
        case .select, .typedSelect:
            let condition = pop()
            let rhs = pop()
            let lhs = pop()
            push("(uint32_t)\(condition) ? \(lhs) : \(rhs)")
        case .localGet(let index): push("l\(index)")
        case .localSet(let index): body += "l\(index) = \(pop());\n"
        case .localTee(let index): body += "l\(index) = s\(height - 1);\n"
        case .globalGet(let index):
            if continuationLayout != nil {
                body += "{\nuint64_t value;\n__builtin_memcpy(&value, WK_GLOBAL_STORAGE(\(continuationGlobalCount - 1)), sizeof(value));\n"
                push("value")
                body += "}\n"
            } else if let slot {
                push("*self[\(slot + 1)].global")
            } else {
                push("ctx->globals[\(index)]")
            }
        case .globalSet(let index):
            let value = pop()
            if continuationLayout != nil {
                body += "{\nuint64_t value = \(value);\n"
                body += "__builtin_memcpy(WK_GLOBAL_STORAGE(\(continuationGlobalCount - 1)), &value, sizeof(value));\n}\n"
            } else if let slot {
                // A narrow value must not leave the upper half of its slot set,
                // which is how the VM stores it.
                let type = module.module.globals[Int(index)].type.valueType
                let narrow = type == .i32 || type == .f32
                body += "*self[\(slot + 1)].global = \(narrow ? "(uint32_t)" : "")\(value);\n"
            } else {
                body += "ctx->globals[\(index)] = \(value);\n"
            }
        case .i32Const where slot != nil, .i64Const where slot != nil: push("self[\(slot! + 1)].bits")
        case .i32Const(let value): push(bindLiterals ? "WK_LITERAL(\(literalCount - 1))" : "UINT32_C(\(UInt32(bitPattern: value)))")
        case .i64Const(let value): push(bindLiterals ? "WK_LITERAL(\(literalCount - 1))" : "UINT64_C(\(UInt64(bitPattern: value)))")
        case .f32Const(let value): push("UINT32_C(\(value.bitPattern))")
        case .f64Const(let value): push("UINT64_C(\(value.bitPattern))")
        case .i32Eqz, .i64Eqz:
            let operand = pop()
            push("\(operand) == 0")
        case .load(let op, let memarg): try load(op, memarg)
        case .store(let op, let memarg): try store(op, memarg)
        case .memorySize: push("(uint32_t)(\(accelerated == nil ? "ctx->memory_size" : "wk_memory_size") >> 16)")
        case .memoryGrow:
            let pages = pop()
            push("wk_grow(ctx, (uint32_t)\(pages))")
        case .memoryCopy:
            let size = pop()
            let source = pop()
            let destination = pop()
            if continuationLayout != nil {
                body += "{\nuint64_t len = (uint32_t)\(size), from = (uint32_t)\(source), to = (uint32_t)\(destination);\n"
                body += continuationMemoryCheck("to + len > (uint64_t)ms || from + len > (uint64_t)ms")
                body += "if (len) __builtin_memmove((uint8_t *)md + to, (const uint8_t *)md + from, len);\n}\n"
            } else {
                body += "wk_copy(ctx, \(destination), \(source), \(size));\n"
            }
        case .memoryFill:
            let size = pop()
            let value = pop()
            let destination = pop()
            if continuationLayout != nil {
                body += "{\nuint64_t len = (uint32_t)\(size), to = (uint32_t)\(destination);\n"
                body += continuationMemoryCheck("to + len > (uint64_t)ms")
                body += "if (len) __builtin_memset((uint8_t *)md + to, (uint8_t)\(value), len);\n}\n"
            } else {
                body += "wk_fill(ctx, \(destination), \(value), \(size));\n"
            }
        case .unary(let op): try numeric(String(describing: op), operands: 1)
        case .cmp(let op): try numeric(String(describing: op), operands: 2)
        case .binary(let op): try numeric(String(describing: op), operands: 2)
        case .conversion(let op): try convert(String(describing: op))
        default: throw AOTError("unsupported instruction at byte \(binaryOffset): \(instruction)")
        }
    }

    private mutating func checkContinuationInstruction(_ instruction: WasmParser.Instruction) throws {
        switch instruction {
        case .call where !typedLeaf: return
        case .callIndirect where !typedLeaf: return
        case .unreachable where !typedLeaf: return
        case .block(.empty), .block(.type), .loop(.empty), .loop(.type), .if(.empty), .if(.type),
            .else, .br, .brIf, .brTable, .return:
            hasBranch = true
            return
        case .globalGet(let index), .globalSet(let index):
            if !typedLeaf {
                _ = try CEmitter.cType(module.module.globals[Int(index)].type.valueType)
                continuationGlobalCount += 1
                return
            }
        case .load(_, let memarg), .store(_, let memarg):
            if !typedLeaf && memarg.memory == 0 && memarg.offset <= UInt64(UInt32.max)
                && module.module.memoryTypes.count == 1
            {
                usesContinuationMemory = true
                return
            }
        case .memoryCopy(dstMem: 0, srcMem: 0), .memoryFill(memory: 0):
            if !typedLeaf && module.module.memoryTypes.count == 1 {
                usesContinuationMemory = true
                return
            }
        case .end, .nop, .drop, .select, .typedSelect,
            .localGet, .localSet, .localTee, .i32Const, .i64Const, .f32Const, .f64Const, .i32Eqz, .i64Eqz:
            return
        case .cmp(let op):
            if String(describing: op).hasPrefix("i") { return }
        case .unary(let op):
            if String(describing: op).hasPrefix("i") { return }
        case .conversion(.i32WrapI64), .conversion(.i64ExtendI32S), .conversion(.i64ExtendI32U):
            return
        case .binary(let op):
            switch op {
            case .i32DivS, .i32DivU, .i32RemS, .i32RemU, .i64DivS, .i64DivU, .i64RemS, .i64RemU:
                if !typedLeaf { return }
            case .i32Add, .i32Sub, .i32Mul, .i64Add, .i64Sub, .i64Mul,
                .i32And, .i32Or, .i32Xor, .i32Shl, .i32ShrS, .i32ShrU, .i32Rotl, .i32Rotr,
                .i64And, .i64Or, .i64Xor, .i64Shl, .i64ShrS, .i64ShrU, .i64Rotl, .i64Rotr:
                return
            default: break
            }
        default: break
        }
        throw AOTError("unsupported instruction in continuation leaf: \(instruction)")
    }

}
