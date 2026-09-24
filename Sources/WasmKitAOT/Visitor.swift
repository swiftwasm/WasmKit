// The instruction visitor: one method per instruction, as `WasmParser` hands them over.
//
// Every method the protocol requires is written out, including the instructions the generator
// does not compile, which throw `UnsupportedFeature` and so leave their function to the
// interpreter. That matters: `InstructionVisitor` has a default implementation for every method
// that does nothing at all, so a method left out here would not fail to compile, it would
// silently emit no code for that instruction.
//
// Fuel is charged once per operator by the loop in `emit()`, as the interpreter's translator
// does, and the operators that generate no code give the unit back here.

import WasmParser
import WasmTypes

extension FunctionEmitter {
    // MARK: - Instructions the generator compiles

    mutating func visitBlock(blockType: BlockType) throws(UnsupportedFeature) {
        refundFuelForFreeOperator()
        try checkNesting()
        guard isReachable else { return enterDeadFrame(.block) }
        let (params, results) = blockSignature(blockType)
        let resultVars = try declareResultVariables(results)
        let label = fresh("B")
        var frame = Frame(kind: .block, label: label, params: params, results: results, resultVars: resultVars, height: stack.count - params.count)
        frame.startLine = emit("\(label): do {")
        indentLevel += 1
        frames.append(frame)
        return
    }

    mutating func visitLoop(blockType: BlockType) throws(UnsupportedFeature) {
        refundFuelForFreeOperator()
        try checkNesting()
        guard isReachable else { return enterDeadFrame(.loop) }
        let (params, results) = blockSignature(blockType)
        let arguments = pop(params.count)
        var paramVars: [String] = []
        for (t, argument) in zip(params, arguments) {
            let name = fresh("q")
            declare(name, type: t, initializer: read(argument), isVariable: true)
            paramVars.append(name)
        }
        let resultVars = try declareResultVariables(results)
        let label = fresh("L")
        var frame = Frame(kind: .loop, label: label, params: params, results: results, resultVars: resultVars, height: stack.count)
        emit("\(label): while true {")
        indentLevel += 1
        frame.paramVars = paramVars
        frame.hasFuelRegion = chargesFuel
        frames.append(frame)
        for (t, variable) in zip(params, paramVars) {
            push(temporary(t, read(variable)))
        }
        // Every iteration is charged, which is what bounds a guest that loops without calling.
        openFuelRegion()
        return
    }

    mutating func visitIf(blockType: BlockType) throws(UnsupportedFeature) {
        try checkNesting()
        guard isReachable else { return enterDeadFrame(.ifThen) }
        let (params, results) = blockSignature(blockType)
        let condition = pop()
        let arguments = pop(params.count)
        let resultVars = try declareResultVariables(results)
        let label = fresh("B")
        var frame = Frame(kind: .ifThen, label: label, params: params, results: results, resultVars: resultVars, height: stack.count)
        emit("\(label): if \(self.condition(condition)) {")
        indentLevel += 1
        frame.ifParams = arguments
        frame.hasFuelRegion = chargesFuel
        frames.append(frame)
        arguments.forEach { push($0) }
        openFuelRegion()
        return
    }

    mutating func visitElse() throws(UnsupportedFeature) {
        refundFuelForFreeOperator()
        var frame = frames.removeLast()
        guard frame.isLive else {
            frames.append(frame)
            return
        }
        if frame.reachable { assignFallthroughResults(of: frame) }
        frame.thenFellThrough = frame.reachable
        if frame.hasFuelRegion { closeFuelRegion() }
        indentLevel -= 1
        emit("} else {")
        indentLevel += 1
        stack.removeLast(stack.count - frame.height)
        frame.ifParams.forEach { push($0) }
        frame.kind = .ifElse
        frame.reachable = true
        frames.append(frame)
        if frame.hasFuelRegion { openFuelRegion() }
        return
    }

    mutating func visitEnd() throws(UnsupportedFeature) {
        refundFuelForFreeOperator()
        try endFrame()
        return
    }

    mutating func visitUnreachable() throws(UnsupportedFeature) {
        refundFuelForFreeOperator()
        guard isReachable else { return }
        emit("throw AOTOps.unreachable()")
        markUnreachable()
    }

    mutating func visitNop() throws(UnsupportedFeature) {
        refundFuelForFreeOperator()
    }

    mutating func visitBr(relativeDepth: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        try emitBranch(to: frames.count - 1 - Int(relativeDepth))
        markUnreachable()
    }

    mutating func visitBrIf(relativeDepth: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        let condition = pop()
        emit("if \(self.condition(condition)) {")
        indentLevel += 1
        try emitBranch(to: frames.count - 1 - Int(relativeDepth))
        indentLevel -= 1
        emit("}")
    }

    mutating func visitBrTable(targets: BrTable) throws(UnsupportedFeature) {
        guard isReachable else { return }
        let index = pop()
        // A guest's `switch` arrives as a chain of blocks that exist only to be the arms'
        // labels, with this `br_table` innermost; recognising that shape and emitting one Swift
        // `switch` keeps the body structured, where lowering the chain as it stands would nest a
        // level per arm.
        if recogniseSwitch(targets: targets, index: index) { return }
        emit("switch AOTOps.opaque(\(read(index))) {")
        var casesByDepth: [UInt32: [Int]] = [:]
        var order: [UInt32] = []
        for (value, depth) in targets.labelIndices.enumerated() {
            if casesByDepth[depth] == nil { order.append(depth) }
            casesByDepth[depth, default: []].append(value)
        }
        for depth in order where depth != targets.defaultIndex {
            emit("case \(casesByDepth[depth]!.map(String.init).joined(separator: ", ")):")
            indentLevel += 1
            try emitBranch(to: frames.count - 1 - Int(depth))
            indentLevel -= 1
        }
        emit("default:")
        indentLevel += 1
        try emitBranch(to: frames.count - 1 - Int(targets.defaultIndex))
        indentLevel -= 1
        emit("}")
        markUnreachable()
    }

    /// Turns the enclosing chain of blocks into one `switch`, if that is what it is: blocks that
    /// hold nothing but the next one, every one of them an arm this `br_table` picks.
    ///
    /// Returns whether it did. The blocks have emitted their `do {` statements by now, which is
    /// why they are taken back here rather than predicted: it costs one line each and the arms'
    /// code has not started.
    mutating func recogniseSwitch(targets: BrTable, index: Operand) -> Bool {
        guard recognisesSwitches else { return false }
        // Innermost first, the blocks that hold nothing but the next one. The innermost holds
        // this `br_table` and whatever computed its index, which is why it is not required to be
        // empty and the others are.
        let length = pendingChain()
        let chain = Array(((frames.count - length)..<frames.count).reversed())
        // One arm per block, the outermost closing the switch: fewer than three blocks is not
        // worth recognising, and is not what a switch looks like.
        guard chain.count >= 3 else { return false }
        // Every arm has to be a case the table picks, or Swift has no label to give it.
        var values: [Int: [Int]] = [:]
        for (value, depth) in targets.labelIndices.enumerated() {
            values[Int(depth), default: []].append(value)
        }
        let arms = chain.count - 1
        guard (0..<arms).allSatisfy({ values[$0] != nil }),
            values.keys.allSatisfy({ $0 < chain.count }),
            Int(targets.defaultIndex) == chain.count - 1
        else { return false }

        // Take the blocks' statements back and put a switch in their place.
        let innermost = frames[chain[0]].startLine
        for frame in chain { lines[frames[frame].startLine] = "" }
        indentLevel -= chain.count
        // The index was computed while the blocks were still open, so it is indented for a depth
        // that no longer exists.
        for line in (innermost + 1)..<lines.count where !lines[line].isEmpty {
            lines[line] = indent + trimmedIndent(lines[line])
        }
        // A declaration is written out at the end from the indent it recorded, so that has to
        // move as well.
        var moved: [String] = []
        for (name, binding) in bindings {
            if binding.line > innermost { moved.append(name) }
        }
        let armIndent = indent
        for name in moved { bindings[name]?.indent = armIndent }
        for (depth, frame) in chain.enumerated() {
            frames[frame].isSwitchBlock = true
            frames[frame].switchValues = values[depth] ?? []
            // The table reaches every one of them, which is what makes the code after each
            // block's end reachable.
            frames[frame].branchedTo = true
        }
        frames[chain[chain.count - 1]].closesSwitch = true
        switchLabel = fresh("S")
        emit("\(switchLabel): switch AOTOps.opaque(\(read(index))) {")
        indentLevel += 1
        markUnreachable()
        return true
    }

    mutating func visitReturn() throws(UnsupportedFeature) {
        refundFuelForFreeOperator()
        guard isReachable else { return }
        emitReturn(pop(peek: type.results.count))
        markUnreachable()
    }

    mutating func visitCall(functionIndex: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        isLeaf = false
        let calleeType = info.functionType(functionIndex)
        for t in calleeType.parameters + calleeType.results { try Self.checkSupported(t) }
        let arguments = pop(calleeType.parameters.count)
        if compiled.contains(functionIndex) {
            emitCall("f\(functionIndex)", arguments: arguments, results: calleeType.results, throughFrame: false)
        } else {
            emitCall(
                "c.call(\(functionIndex), frameHeaderSize: \(Self.frameHeaderSize(calleeType)))", arguments: arguments,
                results: calleeType.results, throughFrame: true)
        }
    }

    mutating func visitCallIndirect(typeIndex: UInt32, tableIndex: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        isLeaf = false
        let calleeType = info.types[Int(typeIndex)]
        for t in calleeType.parameters + calleeType.results { try Self.checkSupported(t) }
        guard !info.isTable64(tableIndex) else { throw UnsupportedFeature("a 64-bit table") }
        let element = pop()
        let arguments = pop(calleeType.parameters.count)
        let target = fresh("t")
        declare(
            target, typeName: "AOTFunctionReference",
            initializer: "c.resolveIndirect(table: \(tableIndex), typeIndex: \(typeIndex), element: UInt64(\(read(element))))",
            isVariable: false, isThrowing: true)
        indirectSignatures.insert(calleeType)
        emitCall(
            "\(Self.dispatcherName(calleeType))", arguments: [Operand(name: target, type: .i32)] + arguments,
            results: calleeType.results, throughFrame: false)
    }

    mutating func visitDrop() throws(UnsupportedFeature) {
        refundFuelForFreeOperator()
        guard isReachable else { return }
        _ = pop()
    }

    mutating func visitSelect() throws(UnsupportedFeature) {
        guard isReachable else { return }
        let condition = pop()
        let b = pop()
        let a = pop()
        push(temporary(a.type, "\(self.condition(condition)) ? \(read(a)) : \(read(b))"))
    }

    mutating func visitTypedSelect(type: ValueType) throws(UnsupportedFeature) {
        guard isReachable else { return }
        let condition = pop()
        let b = pop()
        let a = pop()
        push(temporary(a.type, "\(self.condition(condition)) ? \(read(a)) : \(read(b))"))
    }

    mutating func visitLocalGet(localIndex: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        push(temporary(localTypes[Int(localIndex)], read("l\(localIndex)")))
    }

    mutating func visitLocalSet(localIndex: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        let value = pop()
        assign("l\(localIndex)", read(value))
    }

    mutating func visitLocalTee(localIndex: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        let value = pop()
        assign("l\(localIndex)", read(value))
        push(value)
    }

    mutating func visitGlobalGet(globalIndex: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        let t = info.globalTypes[Int(globalIndex)].valueType
        try Self.checkSupported(t)
        // A `v128` global's storage is a `V128Storage`, two words at the address the table
        // holds; see `AOTContext.global(_:)`.
        push(temporary(t, Self.readSlots(globalPointer(globalIndex), 0, t)))
    }

    mutating func visitGlobalSet(globalIndex: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        let t = info.globalTypes[Int(globalIndex)].valueType
        try Self.checkSupported(t)
        let value = pop()
        let pointer = globalPointer(globalIndex)
        for line in Self.writeSlots(pointer, 0, t, read(value)) { emit(line) }
    }

    mutating func visitLoad(_ load: Instruction.Load, memarg: MemArg) throws(UnsupportedFeature) {
        guard isReachable else { return }
        try emitLoad(load, memarg: memarg)
    }

    mutating func visitStore(_ store: Instruction.Store, memarg: MemArg) throws(UnsupportedFeature) {
        guard isReachable else { return }
        try emitStore(store, memarg: memarg)
    }

    mutating func visitMemorySize(memory: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        try requireMemory(memory)
        push(temporary(.i32, "c.memorySize()"))
    }

    mutating func visitMemoryGrow(memory: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        isLeaf = false
        try requireMemory(memory)
        let delta = pop()
        push(temporary(.i32, "c.memoryGrow(\(read(delta)))", throwing: true))
        refreshMemory()
    }

    mutating func visitMemoryFill(memory: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        try requireMemory(memory)
        let (destination, value, count) = (stack[stack.count - 3], stack[stack.count - 2], stack[stack.count - 1])
        _ = pop(3)
        emit("try c.memoryFill(destination: \(read(destination)), value: \(read(value)), count: \(read(count)))")
    }

    mutating func visitMemoryCopy(dstMem: UInt32, srcMem: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        try requireMemory(dstMem)
        try requireMemory(srcMem)
        let (destination, source, count) = (stack[stack.count - 3], stack[stack.count - 2], stack[stack.count - 1])
        _ = pop(3)
        emit("try c.memoryCopy(destination: \(read(destination)), source: \(read(source)), count: \(read(count)))")
    }

    mutating func visitMemoryInit(dataIndex: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        try requireMemory(0)
        let (destination, source, count) = (stack[stack.count - 3], stack[stack.count - 2], stack[stack.count - 1])
        _ = pop(3)
        emit("try c.memoryInit(segment: \(dataIndex), destination: \(read(destination)), source: \(read(source)), count: \(read(count)))")
    }

    mutating func visitDataDrop(dataIndex: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        emit("c.dataDrop(segment: \(dataIndex))")
    }

    mutating func visitTableGet(table: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        try requireTable32(table)
        let element = pop()
        push(temporary(.ref(info.tables[Int(table)].elementType), "c.tableGet(\(table), \(read(element)))", throwing: true))
    }

    mutating func visitTableSet(table: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        try requireTable32(table)
        let value = pop()
        let element = pop()
        emit("try c.tableSet(\(table), \(read(element)), \(read(value)))")
    }

    mutating func visitTableSize(table: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        try requireTable32(table)
        push(temporary(.i32, "c.tableSize(\(table))"))
    }

    mutating func visitTableGrow(table: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        try requireTable32(table)
        let delta = pop()
        let value = pop()
        push(temporary(.i32, "c.tableGrow(\(table), \(read(value)), \(read(delta)))", throwing: true))
    }

    mutating func visitTableFill(table: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        try requireTable32(table)
        let (destination, value, count) = (stack[stack.count - 3], stack[stack.count - 2], stack[stack.count - 1])
        _ = pop(3)
        emit("try c.tableFill(\(table), destination: \(read(destination)), value: \(read(value)), count: \(read(count)))")
    }

    mutating func visitTableCopy(dstTable: UInt32, srcTable: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        try requireTable32(dstTable)
        try requireTable32(srcTable)
        let (destination, source, count) = (stack[stack.count - 3], stack[stack.count - 2], stack[stack.count - 1])
        _ = pop(3)
        emit(
            "try c.tableCopy(destinationTable: \(dstTable), sourceTable: \(srcTable), destination: \(read(destination)), source: \(read(source)), count: \(read(count)))"
        )
    }

    mutating func visitTableInit(elemIndex: UInt32, table: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        try requireTable32(table)
        let (destination, source, count) = (stack[stack.count - 3], stack[stack.count - 2], stack[stack.count - 1])
        _ = pop(3)
        emit("try c.tableInit(\(table), segment: \(elemIndex), destination: \(read(destination)), source: \(read(source)), count: \(read(count)))")
    }

    mutating func visitElemDrop(elemIndex: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        emit("c.elemDrop(segment: \(elemIndex))")
    }

    mutating func visitI32Const(value: Int32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        push(temporary(.i32, "0x\(String(UInt32(bitPattern: value), radix: 16))"))
    }

    mutating func visitI64Const(value: Int64) throws(UnsupportedFeature) {
        guard isReachable else { return }
        push(temporary(.i64, "0x\(String(UInt64(bitPattern: value), radix: 16))"))
    }

    mutating func visitF32Const(value: IEEE754.Float32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        push(temporary(.f32, "Float(bitPattern: 0x\(String(value.bitPattern, radix: 16)))"))
    }

    mutating func visitF64Const(value: IEEE754.Float64) throws(UnsupportedFeature) {
        guard isReachable else { return }
        push(temporary(.f64, "Double(bitPattern: 0x\(String(value.bitPattern, radix: 16)))"))
    }

    mutating func visitRefNull(type: HeapType) throws(UnsupportedFeature) {
        guard isReachable else { return }
        if type == .abstract(.exnRef) { throw UnsupportedFeature("exnref values") }
        push(temporary(.ref(ReferenceType(isNullable: true, heapType: type)), Self.nullReference))
    }

    mutating func visitRefIsNull() throws(UnsupportedFeature) {
        guard isReachable else { return }
        let value = pop()
        push(temporary(.i32, "AOTOps.bool(\(read(value)) & \(Self.nullReference) != 0)"))
    }

    mutating func visitRefFunc(functionIndex: UInt32) throws(UnsupportedFeature) {
        guard isReachable else { return }
        push(temporary(.ref(.funcRef), "c.refFunc(\(functionIndex))"))
    }

    mutating func visitI32Eqz() throws(UnsupportedFeature) {
        guard isReachable else { return }
        let a = pop()
        push(temporary(.i32, "AOTOps.bool(\(read(a)) == 0)"))
    }

    mutating func visitI64Eqz() throws(UnsupportedFeature) {
        guard isReachable else { return }
        let a = pop()
        push(temporary(.i32, "AOTOps.bool(\(read(a)) == 0)"))
    }

    mutating func visitCmp(_ cmp: Instruction.Cmp) throws(UnsupportedFeature) {
        guard isReachable else { return }
        let b = pop()
        let a = pop()
        push(temporary(.i32, "AOTOps.bool(\(Self.comparison(cmp, read(a), read(b))))"))
    }

    mutating func visitUnary(_ unary: Instruction.Unary) throws(UnsupportedFeature) {
        guard isReachable else { return }
        let a = pop()
        let (t, expression) = Self.unary(unary, read(a))
        push(temporary(t, expression))
    }

    mutating func visitBinary(_ binary: Instruction.Binary) throws(UnsupportedFeature) {
        guard isReachable else { return }
        let b = pop()
        let a = pop()
        let (t, expression, throwing) = Self.binary(binary, read(a), read(b))
        push(temporary(t, expression, throwing: throwing))
    }

    mutating func visitConversion(_ conversion: Instruction.Conversion) throws(UnsupportedFeature) {
        guard isReachable else { return }
        let a = pop()
        let (t, expression, throwing) = Self.conversion(conversion, read(a))
        push(temporary(t, expression, throwing: throwing))
    }

    mutating func visitV128Const(value: V128) throws(UnsupportedFeature) {
        guard isReachable else { return }
        emitVectorConst(value)
    }

    mutating func visitSimd(_ simd: Instruction.Simd) throws(UnsupportedFeature) {
        guard isReachable else { return }
        try emitSimd(simd)
    }

    mutating func visitSimdLane(_ instruction: Instruction.SimdLane, lane: UInt8) throws(UnsupportedFeature) {
        guard isReachable else { return }
        try emitSimdLane(instruction, lane: lane)
    }

    mutating func visitSimdMemLane(_ instruction: Instruction.SimdMemLane, memarg: MemArg, lane: UInt8) throws(UnsupportedFeature) {
        guard isReachable else { return }
        try emitSimdMemLane(instruction, memarg: memarg, lane: lane)
    }

    mutating func visitI8x16Shuffle(lanes: V128ShuffleMask) throws(UnsupportedFeature) {
        guard isReachable else { return }
        try emitShuffle(lanes)
    }

    // MARK: - Instructions left to the interpreter

    mutating func visitThrow(tagIndex: UInt32) throws(UnsupportedFeature) {
        throw UnsupportedFeature("throw")
    }

    mutating func visitThrowRef() throws(UnsupportedFeature) {
        throw UnsupportedFeature("throw ref")
    }

    mutating func visitReturnCall(functionIndex: UInt32) throws(UnsupportedFeature) {
        throw UnsupportedFeature("return call")
    }

    mutating func visitReturnCallIndirect(typeIndex: UInt32, tableIndex: UInt32) throws(UnsupportedFeature) {
        throw UnsupportedFeature("return call indirect")
    }

    mutating func visitCallRef(typeIndex: UInt32) throws(UnsupportedFeature) {
        throw UnsupportedFeature("call ref")
    }

    mutating func visitReturnCallRef(typeIndex: UInt32) throws(UnsupportedFeature) {
        throw UnsupportedFeature("return call ref")
    }

    mutating func visitTryTable(blockType: BlockType, tryCatch: TryCatch) throws(UnsupportedFeature) {
        throw UnsupportedFeature("try table")
    }

    mutating func visitRefAsNonNull() throws(UnsupportedFeature) {
        throw UnsupportedFeature("ref as non null")
    }

    mutating func visitBrOnNull(relativeDepth: UInt32) throws(UnsupportedFeature) {
        throw UnsupportedFeature("br on null")
    }

    mutating func visitBrOnNonNull(relativeDepth: UInt32) throws(UnsupportedFeature) {
        throw UnsupportedFeature("br on non null")
    }

    mutating func visitAtomicFence() throws(UnsupportedFeature) {
        throw UnsupportedFeature("atomic fence")
    }

    mutating func visitMemoryAtomicNotify(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("memory atomic notify")
    }

    mutating func visitMemoryAtomicWait32(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("memory atomic wait32")
    }

    mutating func visitMemoryAtomicWait64(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("memory atomic wait64")
    }

    mutating func visitI32AtomicRmwAdd(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i32atomic rmw add")
    }

    mutating func visitI64AtomicRmwAdd(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw add")
    }

    mutating func visitI32AtomicRmw8AddU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i32atomic rmw8add u")
    }

    mutating func visitI32AtomicRmw16AddU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i32atomic rmw16add u")
    }

    mutating func visitI64AtomicRmw8AddU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw8add u")
    }

    mutating func visitI64AtomicRmw16AddU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw16add u")
    }

    mutating func visitI64AtomicRmw32AddU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw32add u")
    }

    mutating func visitI32AtomicRmwSub(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i32atomic rmw sub")
    }

    mutating func visitI64AtomicRmwSub(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw sub")
    }

    mutating func visitI32AtomicRmw8SubU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i32atomic rmw8sub u")
    }

    mutating func visitI32AtomicRmw16SubU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i32atomic rmw16sub u")
    }

    mutating func visitI64AtomicRmw8SubU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw8sub u")
    }

    mutating func visitI64AtomicRmw16SubU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw16sub u")
    }

    mutating func visitI64AtomicRmw32SubU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw32sub u")
    }

    mutating func visitI32AtomicRmwAnd(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i32atomic rmw and")
    }

    mutating func visitI64AtomicRmwAnd(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw and")
    }

    mutating func visitI32AtomicRmw8AndU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i32atomic rmw8and u")
    }

    mutating func visitI32AtomicRmw16AndU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i32atomic rmw16and u")
    }

    mutating func visitI64AtomicRmw8AndU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw8and u")
    }

    mutating func visitI64AtomicRmw16AndU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw16and u")
    }

    mutating func visitI64AtomicRmw32AndU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw32and u")
    }

    mutating func visitI32AtomicRmwOr(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i32atomic rmw or")
    }

    mutating func visitI64AtomicRmwOr(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw or")
    }

    mutating func visitI32AtomicRmw8OrU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i32atomic rmw8or u")
    }

    mutating func visitI32AtomicRmw16OrU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i32atomic rmw16or u")
    }

    mutating func visitI64AtomicRmw8OrU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw8or u")
    }

    mutating func visitI64AtomicRmw16OrU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw16or u")
    }

    mutating func visitI64AtomicRmw32OrU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw32or u")
    }

    mutating func visitI32AtomicRmwXor(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i32atomic rmw xor")
    }

    mutating func visitI64AtomicRmwXor(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw xor")
    }

    mutating func visitI32AtomicRmw8XorU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i32atomic rmw8xor u")
    }

    mutating func visitI32AtomicRmw16XorU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i32atomic rmw16xor u")
    }

    mutating func visitI64AtomicRmw8XorU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw8xor u")
    }

    mutating func visitI64AtomicRmw16XorU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw16xor u")
    }

    mutating func visitI64AtomicRmw32XorU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw32xor u")
    }

    mutating func visitI32AtomicRmwXchg(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i32atomic rmw xchg")
    }

    mutating func visitI64AtomicRmwXchg(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw xchg")
    }

    mutating func visitI32AtomicRmw8XchgU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i32atomic rmw8xchg u")
    }

    mutating func visitI32AtomicRmw16XchgU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i32atomic rmw16xchg u")
    }

    mutating func visitI64AtomicRmw8XchgU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw8xchg u")
    }

    mutating func visitI64AtomicRmw16XchgU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw16xchg u")
    }

    mutating func visitI64AtomicRmw32XchgU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw32xchg u")
    }

    mutating func visitI32AtomicRmwCmpxchg(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i32atomic rmw cmpxchg")
    }

    mutating func visitI64AtomicRmwCmpxchg(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw cmpxchg")
    }

    mutating func visitI32AtomicRmw8CmpxchgU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i32atomic rmw8cmpxchg u")
    }

    mutating func visitI32AtomicRmw16CmpxchgU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i32atomic rmw16cmpxchg u")
    }

    mutating func visitI64AtomicRmw8CmpxchgU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw8cmpxchg u")
    }

    mutating func visitI64AtomicRmw16CmpxchgU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw16cmpxchg u")
    }

    mutating func visitI64AtomicRmw32CmpxchgU(memarg: MemArg) throws(UnsupportedFeature) {
        throw UnsupportedFeature("i64atomic rmw32cmpxchg u")
    }

    /// An opcode `WasmParser` does not know: it reports the error itself.
    mutating func visitUnknown(_ opcode: [UInt8]) throws(UnsupportedFeature) -> Bool { false }
}
