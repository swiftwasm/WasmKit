// Compiles one function body to a Swift function.
//
// The emitter walks the body once, keeping the operand stack as a list of Swift names: every value
// pushed becomes a fresh `let`, so a later `local.set` cannot change a value already on the stack.
// Structured control flow maps onto labeled Swift statements: `block` is `B: do {}` left with
// `break B`, `loop` is `L: while true {}` re-entered with `continue L`, and `if` is a labeled `if`.
// Values that flow out of a construct go through variables declared before it. Code after an
// unconditional branch is dead in Wasm and is not emitted; nor is code after a construct that
// nothing leaves, which keeps the output free of "will never be executed" warnings.
//
// The output must also compile without warnings, because packages that treat warnings as errors
// compile it. Declarations are therefore patched once the body is done: a temporary nobody read
// becomes `_ = expression`, a variable never reassigned becomes a `let`, and one never read gets a
// `_ = name` after its declaration.
//
// Generated code must never trip one of Swift's own checks (overflow, a failing conversion,
// division by zero), because that terminates the host instead of raising a Wasm trap. Arithmetic
// is written with the wrapping operators, and everything with Wasm-specific rules goes through
// `AOTOps`, which shares the interpreter's implementation.

import WasmParser
import WasmTypes

@_spi(AOT) import WasmKit

/// A function body uses something the generator does not compile; it stays in the interpreter.
struct UnsupportedFeature: Error {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

/// Counts how deeply a body's constructs nest, for ``FunctionEmitter/flattens(_:)``.
private struct NestingCounter: AnyInstructionVisitor {
    typealias VisitorError = UnsupportedFeature
    var binaryOffset = 0
    // The body itself is a frame, as it is to the emitter, so that both count the same way.
    var depth = 1
    var deepest = 1

    mutating func visit(_ instruction: Instruction) throws(UnsupportedFeature) {
        switch instruction {
        case .block, .loop, .if:
            depth += 1
            deepest = max(deepest, depth)
        case .end:
            depth -= 1
        default:
            break
        }
    }
}

struct FunctionEmitter: AnyInstructionVisitor {
    typealias VisitorError = UnsupportedFeature

    let info: ModuleInfo
    let functionIndex: UInt32
    /// The functions compiled to Swift, which this one calls directly.
    let compiled: Set<UInt32>
    /// Whether the code charges fuel the way the interpreter does; see `openFuelRegion`.
    let chargesFuel: Bool
    /// Whether accesses are left to the engine's guard pages; see ``AOTGuardedMemory``.
    let guardsMemory: Bool
    /// Whether the body's control flow becomes a state machine rather than nested statements;
    /// see ``flattens(_:)``.
    let flattens: Bool
    var binaryOffset: Int = 0

    private let type: FunctionType
    private var localTypes: [ValueType] = []

    struct Operand {
        let name: String
        let type: ValueType
    }

    private struct Frame {
        enum Kind { case function, block, loop, ifThen, ifElse }
        var kind: Kind
        var label: String
        var params: [ValueType]
        var results: [ValueType]
        /// The variables the construct's results leave through.
        var resultVars: [String]
        /// The variables a loop's parameters come back through on `continue`.
        var paramVars: [String] = []
        /// The operand stack height below the construct's parameters.
        var height: Int
        /// Whether the code being emitted is reachable.
        var reachable = true
        /// Whether the construct was entered from reachable code; a dead construct emits nothing.
        var isLive = true
        /// Whether a branch leaves the construct through its end.
        var branchedTo = false
        /// Whether the `then` arm of an `if` fell through to its end.
        var thenFellThrough = false
        /// The parameters of an `if`, for its `else` arm.
        var ifParams: [Operand] = []
        /// Whether the construct opened a fuel region of its own.
        var hasFuelRegion = false
        /// The state the construct's end is, when control flow is flattened: what a branch out
        /// of it and its fallthrough both go to.
        var endState = 0
        /// The state an `if` takes when its condition is false.
        var elseState = 0
        /// The state a `loop` starts over from.
        var headState = 0
    }

    /// A stretch of code charged for up front: a function body, a loop body or an arm of an
    /// `if`, as the interpreter's translator defines them.
    private struct FuelRegion {
        /// The line that charges the region, written once its cost is known.
        let line: Int
        let indent: String
        var cost: UInt64 = 0
    }
    private var fuelRegions: [FuelRegion] = []

    /// A declared name, and what patching its declaration needs.
    private struct Binding {
        var line: Int
        var indent: String
        var isVariable: Bool
        var typeName: String
        var initializer: String
        var isThrowing = false
        var reads = 0
        var writes = 0
        var writeLines: [Int] = []
        /// The value the name starts as, when the declaration has to move to the function's
        /// scope because the flattened form reads it in another state. Nil where there is no
        /// such value, which keeps the declaration where it is.
        var zero: String?
        /// Whether the declaration is inside a state rather than in the prologue.
        var inState = false
    }

    private var lines: [String] = []
    private var indentLevel = 2
    private var stack: [Operand] = []
    private var frames: [Frame] = []
    private var bindings: [String: Binding] = [:]
    private var counter = 0
    /// Whether the module's memory 0 is one native code can access.
    private let hasNativeMemory: Bool
    /// The line declaring `m`, the function's copy of `c.memory`.
    private var memoryDeclarationLine: Int?
    /// The globals the body touches, whose addresses are loaded once in the prologue.
    private var globalPointers: [UInt32] = []
    /// The `call_indirect` signatures this body uses, for which a dispatcher is emitted.
    private(set) var indirectSignatures: Set<FunctionType> = []
    /// Whether the body calls anything. A function that calls nothing cannot be part of a cycle,
    /// so it cannot recurse and does not have to check the machine stack; see `stackCheck`.
    private(set) var isLeaf = true
    /// An overestimate of the function's frame, filled in by `emit`.
    private(set) var frameSizeEstimate = 0
    private var stackCheckIndent = ""
    /// The states of the flattened form, as the line each one starts at, in emission order.
    private var segments: [(state: Int, line: Int)] = []
    /// The next state number to hand out.
    private var stateCount = 0
    /// Whether the prologue is still being emitted, where a declaration is already at the
    /// function's scope and needs no hoisting.
    private var inPrologue = true
    /// The declarations hoisted out of the states, in the order they were made.
    private var hoisted: [String] = []

    /// The deepest block nesting a body may have and still be compiled.
    ///
    /// Swift rejects source whose structures nest more than 256 deep, and Wasm nests a block per
    /// arm of a `br_table`, so a guest's switch over a few hundred cases would produce Swift that
    /// does not compile at all. The limit leaves room for the levels the emitter adds around the
    /// body. Flattening such a function into a loop over a state variable would compile, and is
    /// the way to support it if one ever turns up hot.
    static let nestingLimit = 192

    /// The most named values a body may have and still be compiled; see `emit()`.
    ///
    /// A body of this size is already tens of thousands of lines of Swift, and its frame at
    /// `-Onone` is a couple of megabytes, which the stack check accounts for.
    static let valueLimit = 65536

    /// The most statements a compiled function may have and still be marked
    /// `@inline(__always)`, which only functions that call nothing are.
    ///
    /// Measured on Dhrystone, in Dhrystones per second: 61 M with nothing marked, 63.4 M at 50,
    /// 65.1 M at 100, 64.0 M at 150 and 59.3 M at 250, where inlining costs more in register
    /// pressure and instruction cache than the call it removes. CoreMark has no function this
    /// small and is unaffected.
    static let inlineAlwaysLimit = 100

    /// The line `emit` leaves where the machine stack check goes.
    static let stackCheckPlaceholder = "#__aot_stack_check__"

    /// The check to put in a function's placeholder line, or nothing for a leaf function.
    ///
    /// A leaf function calls nothing, so it cannot recurse; its frame is covered by the check in
    /// the caller, which reserves `leafSlack` on top of its own frame.
    static func stackCheck(isLeaf: Bool, frameSize: Int, leafSlack: Int, indent: String = "        ") -> String {
        guard !isLeaf else { return "" }
        return "\(indent)if c.isStackExhausted(frameSize: \(frameSize + leafSlack)) { throw AOTOps.callStackExhausted() }"
    }

    /// Whether a body's control flow has to be flattened: Swift rejects source whose structures
    /// nest deeper than 256, and Wasm nests a block per arm of a `br_table`, so a guest's switch
    /// over a few hundred cases cannot be nested statements at all.
    static func flattens(_ code: Code) -> Bool {
        var counter = NestingCounter()
        var parser = ExpressionParser(code: code)
        while let visit = try? parser.parse() {
            try? visit(visitor: &counter)
        }
        return counter.deepest > nestingLimit
    }

    init(
        info: ModuleInfo, functionIndex: UInt32, compiled: Set<UInt32>, chargesFuel: Bool = false,
        guardsMemory: Bool = false, flattens: Bool? = nil
    ) {
        self.info = info
        self.functionIndex = functionIndex
        self.compiled = compiled
        self.chargesFuel = chargesFuel
        self.guardsMemory = guardsMemory
        self.flattens = flattens ?? Self.flattens(info.code(functionIndex))
        self.type = info.functionType(functionIndex)
        if let memory = info.memories.first {
            hasNativeMemory = !memory.isMemory64 && !memory.shared
        } else {
            hasNativeMemory = false
        }
    }

    /// Emits the function and its entry thunk.
    mutating func emit() throws(UnsupportedFeature) -> String {
        for t in type.parameters + type.results { try Self.checkSupported(t) }
        let code = info.code(functionIndex)
        for t in code.locals { try Self.checkSupported(t) }
        localTypes = type.parameters + code.locals

        let parameters = type.parameters.enumerated().map { ", _ a\($0.offset): \(Self.swiftType($0.element))" }.joined()
        let signature = "    static func f\(functionIndex)(_ c: AOTContext\(parameters)) throws\(Self.resultClause(type.results)) {"
        let headerLine = lines.count
        lines.append(signature)
        let stackCheckLine = emit("")
        self.stackCheckIndent = indent
        for (index, t) in localTypes.enumerated() {
            let initializer = index < type.parameters.count ? "a\(index)" : Self.zero(t)
            declare("l\(index)", type: t, initializer: initializer, isVariable: true)
        }
        if hasNativeMemory {
            memoryDeclarationLine = declare("m", typeName: "AOTMemory", initializer: "c.memory", isVariable: true)
        }

        inPrologue = false
        if flattens {
            // The states live inside a loop and a switch, so their lines sit two levels deeper.
            indentLevel = 4
            startState(newState())
        }
        frames.append(Frame(kind: .function, label: "", params: [], results: type.results, resultVars: [], height: 0))
        openFuelRegion()
        var parser = ExpressionParser(code: code)
        do {
            while let visit = try parser.parse() {
                try visit(visitor: &self)
            }
        } catch let error as UnsupportedFeature {
            throw error
        } catch {
            throw UnsupportedFeature("the body could not be parsed: \(error)")
        }
        lines.append("    }")
        // Swift's inliner leaves functions of this shape out of line, where clang inlines the
        // same ones; asking for it is worth 7% on Dhrystone, and asking for it on larger
        // functions costs more than that (see `inlineAlwaysLimit`).
        var header = signature
        if isLeaf, lines.filter({ !$0.isEmpty }).count <= Self.inlineAlwaysLimit {
            header = "    @inline(__always)\n" + header
        }
        if let name = info.names[functionIndex] {
            header = "    // \(name)\n" + header
        }
        lines[headerLine] = header
        // Without optimization every named value has a stack slot, and a function with thousands
        // of them has a frame larger than the guard page below the stack; see
        // `AOTContext.isStackExhausted(frameSize:)`. Overestimate generously.
        frameSizeEstimate = 4096 + 32 * bindings.count
        // A body past this size is left to the interpreter. Two reasons, and either alone would
        // be enough: the Swift it turns into takes a disproportionate time to compile, and the
        // frame it is assumed to need at `-Onone` would be larger than the machine stack, so its
        // own stack check would refuse to run it whatever the state of the stack.
        guard bindings.count <= Self.valueLimit else {
            throw UnsupportedFeature(
                "a body with \(bindings.count) values, more than the \(Self.valueLimit) the generator compiles")
        }
        // Whether this function needs the check at all is decided once every function's frame is
        // known (see `stackCheck`), so leave a placeholder.
        lines[stackCheckLine] = Self.stackCheckPlaceholder
        patchDeclarations()
        // The globals are only known once the body is emitted; their declarations belong in the
        // prologue, right after the stack check.
        let prologue = globalPointers.sorted().map {
            "\(stackCheckIndent)let g\($0): UnsafeMutablePointer<UInt64> = c.global(\($0))"
        }
        if flattens {
            return flattenedBody(prologue: prologue) + "\n" + entryThunk() + "\n"
        }
        lines.insert(contentsOf: prologue, at: stackCheckLine + 1)
        return lines.filter { !$0.isEmpty }.joined(separator: "\n") + "\n" + entryThunk() + "\n"
    }

    /// The body as a state machine: what the states share declared at the function's scope, then
    /// a loop that dispatches on the state a branch left behind.
    private func flattenedBody(prologue: [String]) -> String {
        // Everything before the first state is the prologue the states share.
        let bodyStart = segments.first?.line ?? lines.count - 1
        var out = lines[0..<bodyStart].filter { !$0.isEmpty }
        out += prologue
        out += hoisted
        // A body whose control flow never left the first state needs no state machine: nothing
        // ever branches, so the lines are the body.
        guard stateCount > 1 else {
            out += lines[bodyStart...].filter { !$0.isEmpty }
            return out.joined(separator: "\n")
        }
        out.append("        var s: Int = 0")
        out.append("        D: while true {")
        out.append("            switch s {")
        var written: Set<Int> = []
        for (index, segment) in segments.enumerated() {
            let end = index + 1 < segments.count ? segments[index + 1].line : lines.count - 1
            let body = lines[segment.line..<end].filter { !$0.isEmpty }
            written.insert(segment.state)
            out.append("            case \(segment.state):")
            // A state with nothing in it is one no branch can reach, because every construct's
            // end emits its own transition.
            out += body.isEmpty ? ["                throw AOTOps.unreachable()"] : body
        }
        for state in 0..<stateCount where !written.contains(state) {
            out.append("            case \(state):")
            out.append("                throw AOTOps.unreachable()")
        }
        out.append("            default:")
        out.append("                throw AOTOps.unreachable()")
        out.append("            }")
        out.append("        }")
        out.append("    }")
        return out.joined(separator: "\n")
    }

    // MARK: - Types

    private static func checkSupported(_ type: ValueType) throws(UnsupportedFeature) {
        switch type {
        case .ref(let reference) where reference.heapType == .abstract(.exnRef):
            throw UnsupportedFeature("exnref values")
        default: break
        }
    }

    static func swiftType(_ type: ValueType) -> String {
        switch type {
        case .i32: return "UInt32"
        case .i64: return "UInt64"
        case .f32: return "Float"
        case .f64: return "Double"
        case .v128: return "AOTVector"
        case .ref: return "UInt64"
        }
    }

    static func resultClause(_ results: [ValueType]) -> String {
        switch results.count {
        case 0: return ""
        case 1: return " -> \(swiftType(results[0]))"
        default: return " -> (\(results.map(swiftType).joined(separator: ", ")))"
        }
    }

    /// The zero value of a local, which for a reference is null.
    private static func zero(_ type: ValueType) -> String {
        switch type {
        case .ref: return nullReference
        case .v128: return "AOTVector.zero"
        default: return "0"
        }
    }

    /// The slot encoding of a null reference, as the interpreter stores it.
    private static let nullReference = "0x8000_0000_0000_0000"

    /// The slot each of `types` starts at, as `FrameHeaderLayout` assigns them.
    static func slotOffsets(of types: [ValueType]) -> [Int] {
        var offsets: [Int] = []
        var next = 0
        for t in types {
            offsets.append(next)
            next += slotCount(t)
        }
        return offsets
    }

    /// The slots a value of `type` occupies, as `ValueType.stackSlotCount` counts them.
    static func slotCount(_ type: ValueType) -> Int {
        if case .v128 = type { return 2 }
        return 1
    }

    /// The total slots `types` occupy.
    static func slotCount(of types: [ValueType]) -> Int {
        types.reduce(0) { $0 + slotCount($1) }
    }

    /// The Swift value held in the slots of a `type` value starting at `slots[offset]`.
    static func readSlots(_ slots: String, _ offset: Int, _ type: ValueType) -> String {
        if case .v128 = type {
            return "AOTVector(lo: \(slots)[\(offset)], hi: \(slots)[\(offset + 1)])"
        }
        return fromSlot("\(slots)[\(offset)]", type)
    }

    /// The statements writing `value`, which must be a name rather than an expression with
    /// effects, into the slots of a `type` value starting at `slots[offset]`.
    static func writeSlots(_ slots: String, _ offset: Int, _ type: ValueType, _ value: String) -> [String] {
        if case .v128 = type {
            return ["\(slots)[\(offset)] = \(value).lo", "\(slots)[\(offset + 1)] = \(value).hi"]
        }
        return ["\(slots)[\(offset)] = \(toSlot(value, type))"]
    }

    /// The Swift value of a 64-bit slot's contents.
    static func fromSlot(_ slot: String, _ type: ValueType) -> String {
        switch type {
        case .i32: return "UInt32(truncatingIfNeeded: \(slot))"
        case .f32: return "Float(bitPattern: UInt32(truncatingIfNeeded: \(slot)))"
        case .f64: return "Double(bitPattern: \(slot))"
        case .i64, .ref, .v128: return slot
        }
    }

    /// The 64-bit slot contents of a Swift value.
    static func toSlot(_ value: String, _ type: ValueType) -> String {
        switch type {
        case .i32: return "UInt64(\(value))"
        case .f32: return "UInt64(\(value).bitPattern)"
        case .f64: return "\(value).bitPattern"
        case .i64, .ref, .v128: return value
        }
    }

    // MARK: - States of the flattened form

    /// Hands out a state number.
    private mutating func newState() -> Int {
        stateCount += 1
        return stateCount - 1
    }

    /// Starts emitting into `state`, whose lines run from here.
    private mutating func startState(_ state: Int) {
        segments.append((state, lines.count))
    }

    /// Goes to `state`, ending the lines emitted so far.
    private mutating func go(to state: Int) {
        emit("s = \(state); continue D")
    }

    // MARK: - Lines and names

    /// The indentation of the next line, which stops deepening past ``indentLimit``.
    ///
    /// Wasm nests a block per arm of a `br_table`, so a guest's switch over a thousand cases is a
    /// thousand levels deep, and indenting all of it puts more whitespace in the file than code:
    /// one function of a Swift macro plugin came out 120 MB, 99% of it spaces.
    private var indent: String { String(repeating: "    ", count: min(indentLevel, Self.indentLimit)) }

    /// The deepest indentation the emitter writes. Beyond this the nesting is still there, it
    /// just stops being shown.
    static let indentLimit = 16

    @discardableResult
    mutating func emit(_ line: String) -> Int {
        lines.append(indent + line)
        return lines.count - 1
    }

    /// The name of the local holding the address of global `index`.
    ///
    /// The address of a global does not change once the instance exists, so reaching it costs
    /// two loads in the prologue instead of two on every access.
    private mutating func globalPointer(_ index: UInt32) -> String {
        if !globalPointers.contains(index) { globalPointers.append(index) }
        return "g\(index)"
    }

    private mutating func fresh(_ prefix: String) -> String {
        counter += 1
        return "\(prefix)\(counter)"
    }

    @discardableResult
    private mutating func declare(
        _ name: String, type: ValueType, initializer: String, isVariable: Bool, isThrowing: Bool = false
    ) -> Int {
        declare(
            name, typeName: Self.swiftType(type), initializer: initializer, isVariable: isVariable,
            isThrowing: isThrowing, zero: Self.zero(type))
    }

    @discardableResult
    private mutating func declare(
        _ name: String, typeName: String, initializer: String, isVariable: Bool,
        isThrowing: Bool = false, zero: String? = nil
    ) -> Int {
        let line = emit("")
        bindings[name] = Binding(
            line: line, indent: indent, isVariable: isVariable, typeName: typeName,
            initializer: initializer, isThrowing: isThrowing, zero: zero, inState: !inPrologue
        )
        return line
    }

    /// Declares a temporary holding `expression` and returns it as an operand.
    mutating func temporary(_ type: ValueType, _ expression: String, throwing: Bool = false) -> Operand {
        let name = fresh("t")
        declare(name, type: type, initializer: expression, isVariable: false, isThrowing: throwing)
        return Operand(name: name, type: type)
    }

    mutating func read(_ operand: Operand) -> String {
        read(operand.name)
    }

    mutating func read(_ name: String) -> String {
        bindings[name]?.reads += 1
        return name
    }

    private mutating func assign(_ name: String, _ value: String) {
        let line = emit("\(name) = \(value)")
        bindings[name]?.writes += 1
        bindings[name]?.writeLines.append(line)
    }

    /// Writes the declarations out now that it is known how each name was used.
    private mutating func patchDeclarations() {
        for (name, binding) in bindings {
            let value = (binding.isThrowing ? "try " : "") + binding.initializer
            if name == "m" {
                // `m` only caches `c.memory`; drop it entirely when nothing read it.
                if binding.reads == 0 {
                    lines[binding.line] = ""
                    for line in binding.writeLines { lines[line] = "" }
                    continue
                }
                // Guarded accesses read only the base, which the engine that runs them keeps at
                // one address for the memory's lifetime (see `AOTGuardedMemory`), so a body with
                // no check left in it does not have to re-read `m` after a call or a grow.
                if guardsMemory && !needsMemorySize {
                    for line in binding.writeLines { lines[line] = "" }
                    lines[binding.line] =
                        "\(binding.indent)let m: \(binding.typeName) = \(binding.initializer)"
                    continue
                }
            }
            // A value the flattened form defines in one state and reads in another cannot be
            // declared inside a state at all, so its declaration moves to the function's scope
            // and what is left where it was is the assignment.
            // Written counts as well as read: a block's result is assigned in the state that
            // branches and read in the state branched to, and one that nothing reads still has
            // to exist for the assignment.
            if flattens, binding.inState, binding.reads > 0 || binding.writes > 0, let zero = binding.zero {
                hoisted.append(
                    "        var \(name): \(binding.typeName) = \(zero)"
                        + (binding.reads == 0 ? "; _ = \(name)" : ""))
                // The assignment stays even where it repeats the starting value, so that the
                // name is always written somewhere and Swift does not ask for a `let`.
                lines[binding.line] = "\(binding.indent)\(name) = \(value)"
                continue
            }
            if !binding.isVariable {
                // An unread temporary keeps its type: without it a literal would be an `Int`.
                lines[binding.line] =
                    binding.reads == 0
                    ? "\(binding.indent)let _: \(binding.typeName) = \(value)"
                    : "\(binding.indent)let \(name): \(binding.typeName) = \(value)"
                continue
            }
            let keyword = binding.writes == 0 ? "let" : "var"
            var line = "\(binding.indent)\(keyword) \(name): \(binding.typeName) = \(value)"
            if binding.reads == 0 { line += "; _ = \(name)" }
            lines[binding.line] = line
        }
    }

    /// A branch condition: whether `operand` is nonzero, hidden from Swift's constant folding
    /// (see `AOTOps.opaque`).
    private mutating func condition(_ operand: Operand) -> String {
        "AOTOps.opaque(\(read(operand))) != 0"
    }

    // MARK: - Fuel
    //
    // Fuel is charged exactly as the interpreter charges it, so that the fuel a guest consumes
    // does not depend on which of its functions were compiled: one unit per operator in reachable
    // code, except those that generate no code, summed per region and charged at the region's
    // head (see `FuelRegion` in `Translator.swift`).

    /// Starts a region at the current position.
    private mutating func openFuelRegion() {
        guard chargesFuel else { return }
        let line = emit("")
        fuelRegions.append(FuelRegion(line: line, indent: indent))
    }

    /// Ends the current region and writes its charge.
    private mutating func closeFuelRegion() {
        guard chargesFuel, let region = fuelRegions.popLast() else { return }
        if region.cost > 0 {
            lines[region.line] = "\(region.indent)try c.consumeFuel(\(region.cost))"
        }
    }

    /// Prices `instruction` at one unit in the current region, before it is emitted: an `if`
    /// belongs to the region that evaluates its condition, not to the arm it guards.
    private mutating func chargeFuel(for instruction: Instruction) {
        guard chargesFuel, isReachable, !fuelRegions.isEmpty else { return }
        switch instruction {
        case .unreachable, .nop, .block, .loop, .else, .end, .return, .drop: return
        default: fuelRegions[fuelRegions.count - 1].cost += 1
        }
    }

    // MARK: - Stack

    mutating func push(_ operand: Operand) { stack.append(operand) }

    mutating func pop() -> Operand { stack.removeLast() }

    mutating func pop(_ count: Int) -> [Operand] {
        let values = Array(stack.suffix(count))
        stack.removeLast(count)
        return values
    }

    private var isReachable: Bool { frames[frames.count - 1].reachable }

    private mutating func markUnreachable() {
        frames[frames.count - 1].reachable = false
        stack.removeLast(stack.count - frames[frames.count - 1].height)
    }

    // MARK: - Control flow

    private func blockSignature(_ blockType: BlockType) -> (params: [ValueType], results: [ValueType]) {
        switch blockType {
        case .empty: return ([], [])
        case .type(let type): return ([], [type])
        case .funcType(let index): return (info.types[Int(index)].parameters, info.types[Int(index)].results)
        }
    }

    /// Enters a construct in dead code: nothing inside it is emitted.
    /// Refuses a body that nests deeper than Swift compiles; see ``nestingLimit``.
    private func checkNesting() throws(UnsupportedFeature) {
        guard frames.count < Self.nestingLimit else {
            throw UnsupportedFeature("blocks nested more than \(Self.nestingLimit) deep")
        }
    }

    private mutating func enterDeadFrame(_ kind: Frame.Kind) {
        var frame = Frame(kind: kind, label: "", params: [], results: [], resultVars: [], height: stack.count)
        frame.reachable = false
        frame.isLive = false
        frames.append(frame)
    }

    private mutating func declareResultVariables(_ results: [ValueType]) throws(UnsupportedFeature) -> [String] {
        var names: [String] = []
        for t in results {
            try Self.checkSupported(t)
            let name = fresh("v")
            declare(name, type: t, initializer: Self.zero(t), isVariable: true)
            names.append(name)
        }
        return names
    }

    /// Emits the transfer of the top operands to `frames[index]` and the jump there.
    private mutating func emitBranch(to index: Int) {
        let target = frames[index]
        switch target.kind {
        case .function:
            emitReturn(pop(peek: target.results.count))
        case .loop:
            let values = pop(peek: target.params.count)
            for (variable, value) in zip(target.paramVars, values) {
                assign(variable, read(value))
            }
            if flattens { go(to: target.headState) } else { emit("continue \(target.label)") }
        case .block, .ifThen, .ifElse:
            let values = pop(peek: target.results.count)
            for (variable, value) in zip(target.resultVars, values) {
                assign(variable, read(value))
            }
            frames[index].branchedTo = true
            if flattens { go(to: target.endState) } else { emit("break \(target.label)") }
        }
    }

    /// The top `count` operands, left on the stack.
    private func pop(peek count: Int) -> [Operand] {
        Array(stack.suffix(count))
    }

    private mutating func emitReturn(_ values: [Operand]) {
        let names = values.map { read($0) }
        switch names.count {
        case 0: emit("return")
        case 1: emit("return \(names[0])")
        default: emit("return (\(names.joined(separator: ", ")))")
        }
    }

    /// Assigns the construct's results from the top of the stack when its end is reachable.
    private mutating func assignFallthroughResults(of frame: Frame) {
        let values = pop(peek: frame.results.count)
        for (variable, value) in zip(frame.resultVars, values) {
            assign(variable, read(value))
        }
    }

    // MARK: - Memory

    mutating func memory() throws(UnsupportedFeature) -> String {
        guard hasNativeMemory else { throw UnsupportedFeature("memory other than a 32-bit, non-shared memory 0") }
        return read("m")
    }

    private mutating func requireMemory(_ index: UInt32) throws(UnsupportedFeature) {
        guard index == 0, hasNativeMemory else {
            throw UnsupportedFeature("memory other than a 32-bit, non-shared memory 0")
        }
    }

    private func requireTable32(_ index: UInt32) throws(UnsupportedFeature) {
        guard !info.isTable64(index) else { throw UnsupportedFeature("a 64-bit table") }
    }

    /// Refreshes `m` after anything that may have grown or moved the memory.
    private mutating func refreshMemory() {
        guard hasNativeMemory else { return }
        assign("m", "c.memory")
    }

    // MARK: - Calls

    private mutating func emitCall(
        _ callee: String, arguments: [Operand], results: [ValueType], throughFrame: Bool
    ) {
        if throughFrame {
            let argumentOffsets = Self.slotOffsets(of: arguments.map(\.type))
            var writes: [String] = []
            for (index, argument) in arguments.enumerated() {
                writes += Self.writeSlots("f", argumentOffsets[index], argument.type, read(argument))
            }
            let closure = writes.isEmpty ? "{ _ in }" : "{ f in \(writes.joined(separator: "; ")) }"
            let call = "\(callee) \(closure)"
            if results.isEmpty {
                emit("_ = try \(call)")
            } else {
                let frame = fresh("t")
                declare(frame, typeName: "AOTFrame", initializer: call, isVariable: false, isThrowing: true)
                let resultOffsets = Self.slotOffsets(of: results)
                for (index, t) in results.enumerated() {
                    push(temporary(t, Self.readSlots(read(frame), resultOffsets[index], t)))
                }
            }
        } else {
            let call = "\(callee)(\((["c"] + arguments.map { read($0) }).joined(separator: ", ")))"
            switch results.count {
            case 0:
                emit("try \(call)")
            case 1:
                push(temporary(results[0], call, throwing: true))
            default:
                let tuple = fresh("t")
                declare(
                    tuple, typeName: "(\(results.map(Self.swiftType).joined(separator: ", ")))",
                    initializer: call, isVariable: false, isThrowing: true)
                for (index, t) in results.enumerated() {
                    push(temporary(t, "\(read(tuple)).\(index)"))
                }
            }
        }
        refreshMemory()
    }

    /// The name of the dispatcher of `call_indirect` with `type`.
    static func dispatcherName(_ type: FunctionType) -> String {
        func code(_ t: ValueType) -> String {
            switch t {
            case .i32: return "i"
            case .i64: return "l"
            case .f32: return "f"
            case .f64: return "d"
            case .v128: return "v"
            case .ref: return "r"
            }
        }
        return "d_" + type.parameters.map(code).joined() + "_" + type.results.map(code).joined()
    }

    /// The dispatchers of `call_indirect`: a direct call when the target is compiled code of the
    /// same instance, a call through the runtime otherwise.
    static func dispatchers(info: ModuleInfo, compiled: Set<UInt32>, signatures: Set<FunctionType>) -> [String] {
        signatures.sorted { dispatcherName($0) < dispatcherName($1) }.map { type in
            let parameters = type.parameters.enumerated().map { ", _ a\($0.offset): \(swiftType($0.element))" }.joined()
            let arguments = (["c"] + type.parameters.indices.map { "a\($0)" }).joined(separator: ", ")
            let parameterOffsets = slotOffsets(of: type.parameters)
            let writes = type.parameters.enumerated().flatMap {
                writeSlots("f", parameterOffsets[$0.offset], $0.element, "a\($0.offset)")
            }
            let closure = writes.isEmpty ? "{ _ in }" : "{ f in \(writes.joined(separator: "; ")) }"
            let resultOffsets = slotOffsets(of: type.results)
            let resultValues = type.results.enumerated().map {
                readSlots("frame", resultOffsets[$0.offset], $0.element)
            }
            var fallback: [String]
            let call = "try c.call(target, frameHeaderSize: \(frameHeaderSize(type))) \(closure)"
            switch resultValues.count {
            case 0: fallback = ["_ = \(call)"]
            case 1: fallback = ["let frame = \(call)", "return \(resultValues[0])"]
            default: fallback = ["let frame = \(call)", "return (\(resultValues.joined(separator: ", ")))"]
            }
            var body: [String]
            let targets = compiled.sorted().filter { info.functionType($0) == type }
            if targets.isEmpty {
                body = fallback
            } else {
                body = ["switch c.precompiledIndex(of: target) {"]
                for index in targets {
                    body += ["case \(index): return try f\(index)(\(arguments))"]
                }
                body += ["default:"] + fallback.map { "    " + $0 }
                if resultValues.isEmpty { body += ["    return"] }
                body += ["}"]
            }
            return """
                    static func \(dispatcherName(type))(_ c: AOTContext, _ target: AOTFunctionReference\(parameters)) throws\(resultClause(type.results)) {
                \(body.map { "        " + $0 }.joined(separator: "\n"))
                    }

                """
        }
    }

    /// The size in slots of the frame header of a function of `type`, as `FrameHeaderLayout`
    /// computes it: the larger of the parameter and result areas, plus the three saved slots.
    static func frameHeaderSize(_ type: FunctionType) -> Int {
        max(slotCount(of: type.parameters), slotCount(of: type.results)) + 3
    }

    // MARK: - Entry thunk

    /// The function `callNative` calls: parameters from the frame, results back into it, at the
    /// slots `FrameHeaderLayout` assigns them.
    private func entryThunk() -> String {
        let size = Self.frameHeaderSize(type)
        let paramOffsets = Self.slotOffsets(of: type.parameters)
        let resultOffsets = Self.slotOffsets(of: type.results)
        let arguments = type.parameters.enumerated().map {
            Self.readSlots("frame", paramOffsets[$0.offset] - size, $0.element)
        }
        let call = "try f\(functionIndex)(\((["c"] + arguments).joined(separator: ", ")))"
        var body: [String]
        switch type.results.count {
        case 0: body = [call]
        case 1:
            body = ["let result = \(call)"]
                + Self.writeSlots("frame", resultOffsets[0] - size, type.results[0], "result")
        default:
            body = ["let results = \(call)"]
            for (index, t) in type.results.enumerated() {
                body += Self.writeSlots("frame", resultOffsets[index] - size, t, "results.\(index)")
            }
        }
        return """
                static func e\(functionIndex)(_ c: AOTContext, _ frame: AOTFrame) throws {
            \(body.map { "        " + $0 }.joined(separator: "\n"))
                }

            """
    }

    // MARK: - Instructions

    mutating func visit(_ instruction: Instruction) throws(UnsupportedFeature) {
        chargeFuel(for: instruction)
        // Control instructions are tracked even in dead code, to match `else` and `end`.
        switch instruction {
        case .block(let blockType):
            if !flattens { try checkNesting() }
            guard isReachable else { return enterDeadFrame(.block) }
            let (params, results) = blockSignature(blockType)
            let resultVars = try declareResultVariables(results)
            let label = fresh("B")
            var frame = Frame(kind: .block, label: label, params: params, results: results, resultVars: resultVars, height: stack.count - params.count)
            if flattens {
                // The block itself emits nothing: what it is, to the code inside it, is the state
                // its end is, which a branch out of it goes to.
                frame.endState = newState()
            } else {
                emit("\(label): do {")
                indentLevel += 1
            }
            frames.append(frame)
            return
        case .loop(let blockType):
            if !flattens { try checkNesting() }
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
            if flattens {
                frame.headState = newState()
                frame.endState = newState()
                go(to: frame.headState)
                startState(frame.headState)
            } else {
                emit("\(label): while true {")
                indentLevel += 1
            }
            frame.paramVars = paramVars
            frame.hasFuelRegion = chargesFuel
            frames.append(frame)
            for (t, variable) in zip(params, paramVars) {
                push(temporary(t, read(variable)))
            }
            // Every iteration is charged, which is what bounds a guest that loops without calling.
            openFuelRegion()
            return
        case .if(let blockType):
            if !flattens { try checkNesting() }
            guard isReachable else { return enterDeadFrame(.ifThen) }
            let (params, results) = blockSignature(blockType)
            let condition = pop()
            let arguments = pop(params.count)
            let resultVars = try declareResultVariables(results)
            let label = fresh("B")
            var frame = Frame(kind: .ifThen, label: label, params: params, results: results, resultVars: resultVars, height: stack.count)
            if flattens {
                let thenState = newState()
                frame.elseState = newState()
                frame.endState = newState()
                emit("if \(self.condition(condition)) { s = \(thenState); continue D }")
                go(to: frame.elseState)
                startState(thenState)
            } else {
                emit("\(label): if \(self.condition(condition)) {")
                indentLevel += 1
            }
            frame.ifParams = arguments
            frame.hasFuelRegion = chargesFuel
            frames.append(frame)
            arguments.forEach { push($0) }
            openFuelRegion()
            return
        case .else:
            var frame = frames.removeLast()
            guard frame.isLive else {
                frames.append(frame)
                return
            }
            if frame.reachable { assignFallthroughResults(of: frame) }
            frame.thenFellThrough = frame.reachable
            if frame.hasFuelRegion { closeFuelRegion() }
            if flattens {
                if frame.reachable { go(to: frame.endState) }
                startState(frame.elseState)
            } else {
                indentLevel -= 1
                emit("} else {")
                indentLevel += 1
            }
            stack.removeLast(stack.count - frame.height)
            frame.ifParams.forEach { push($0) }
            frame.kind = .ifElse
            frame.reachable = true
            frames.append(frame)
            if frame.hasFuelRegion { openFuelRegion() }
            return
        case .end:
            try endFrame()
            return
        default:
            break
        }
        guard isReachable else { return }
        try visitStraightLine(instruction)
    }

    private mutating func endFrame() throws(UnsupportedFeature) {
        let frame = frames.removeLast()
        guard frame.isLive else { return }
        if frame.hasFuelRegion || frame.kind == .function { closeFuelRegion() }
        let reachableAfter: Bool
        switch frame.kind {
        case .function:
            if frame.reachable { emitReturn(pop(peek: frame.results.count)) }
            return
        case .block:
            if frame.reachable { assignFallthroughResults(of: frame) }
            if flattens {
                if frame.reachable { go(to: frame.endState) }
                startState(frame.endState)
            } else {
                indentLevel -= 1
                emit("}")
            }
            reachableAfter = frame.reachable || frame.branchedTo
        case .loop:
            if frame.reachable {
                assignFallthroughResults(of: frame)
                if flattens { go(to: frame.endState) } else { emit("break \(frame.label)") }
            }
            if flattens {
                startState(frame.endState)
            } else {
                indentLevel -= 1
                emit("}")
            }
            reachableAfter = frame.reachable
        case .ifThen:
            if frame.reachable { assignFallthroughResults(of: frame) }
            if flattens {
                if frame.reachable { go(to: frame.endState) }
                // Without an `else`, the parameters are the results on the false path.
                startState(frame.elseState)
                for (variable, value) in zip(frame.resultVars, frame.ifParams) {
                    assign(variable, read(value))
                }
                go(to: frame.endState)
                startState(frame.endState)
            } else {
                indentLevel -= 1
                if frame.results.isEmpty {
                    emit("}")
                } else {
                    emit("} else {")
                    indentLevel += 1
                    for (variable, value) in zip(frame.resultVars, frame.ifParams) {
                        assign(variable, read(value))
                    }
                    indentLevel -= 1
                    emit("}")
                }
            }
            reachableAfter = true
        case .ifElse:
            if frame.reachable { assignFallthroughResults(of: frame) }
            if flattens {
                if frame.reachable { go(to: frame.endState) }
                startState(frame.endState)
            } else {
                indentLevel -= 1
                emit("}")
            }
            reachableAfter = frame.thenFellThrough || frame.reachable || frame.branchedTo
        }
        stack.removeLast(stack.count - frame.height)
        if reachableAfter {
            for (t, variable) in zip(frame.results, frame.resultVars) {
                push(Operand(name: variable, type: t))
            }
        } else {
            markUnreachable()
        }
    }

    private mutating func visitStraightLine(_ instruction: Instruction) throws(UnsupportedFeature) {
        switch instruction {
        case .unreachable:
            emit("throw AOTOps.unreachable()")
            markUnreachable()
        case .nop:
            break
        case .br(let depth):
            emitBranch(to: frames.count - 1 - Int(depth))
            markUnreachable()
        case .brIf(let depth):
            let condition = pop()
            emit("if \(self.condition(condition)) {")
            indentLevel += 1
            emitBranch(to: frames.count - 1 - Int(depth))
            indentLevel -= 1
            emit("}")
        case .brTable(let targets):
            let index = pop()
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
                emitBranch(to: frames.count - 1 - Int(depth))
                indentLevel -= 1
            }
            emit("default:")
            indentLevel += 1
            emitBranch(to: frames.count - 1 - Int(targets.defaultIndex))
            indentLevel -= 1
            emit("}")
            markUnreachable()
        case .return:
            emitReturn(pop(peek: type.results.count))
            markUnreachable()
        case .call(let index):
            isLeaf = false
            let calleeType = info.functionType(index)
            for t in calleeType.parameters + calleeType.results { try Self.checkSupported(t) }
            let arguments = pop(calleeType.parameters.count)
            if compiled.contains(index) {
                emitCall("f\(index)", arguments: arguments, results: calleeType.results, throughFrame: false)
            } else {
                emitCall(
                    "c.call(\(index), frameHeaderSize: \(Self.frameHeaderSize(calleeType)))", arguments: arguments,
                    results: calleeType.results, throughFrame: true)
            }
        case .callIndirect(let typeIndex, let tableIndex):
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
        case .drop:
            _ = pop()
        case .select, .typedSelect:
            let condition = pop()
            let b = pop()
            let a = pop()
            push(temporary(a.type, "\(self.condition(condition)) ? \(read(a)) : \(read(b))"))
        case .localGet(let index):
            push(temporary(localTypes[Int(index)], read("l\(index)")))
        case .localSet(let index):
            let value = pop()
            assign("l\(index)", read(value))
        case .localTee(let index):
            let value = pop()
            assign("l\(index)", read(value))
            push(value)
        case .globalGet(let index):
            let t = info.globalTypes[Int(index)].valueType
            try Self.checkSupported(t)
            // A `v128` global's storage is a `V128Storage`, two words at the address the table
            // holds; see `AOTContext.global(_:)`.
            push(temporary(t, Self.readSlots(globalPointer(index), 0, t)))
        case .globalSet(let index):
            let t = info.globalTypes[Int(index)].valueType
            try Self.checkSupported(t)
            let value = pop()
            let pointer = globalPointer(index)
            for line in Self.writeSlots(pointer, 0, t, read(value)) { emit(line) }
        case .load(let load, let memarg):
            try emitLoad(load, memarg: memarg)
        case .store(let store, let memarg):
            try emitStore(store, memarg: memarg)
        case .memorySize(let memoryIndex):
            try requireMemory(memoryIndex)
            push(temporary(.i32, "c.memorySize()"))
        case .memoryGrow(let memoryIndex):
            isLeaf = false
            try requireMemory(memoryIndex)
            let delta = pop()
            push(temporary(.i32, "c.memoryGrow(\(read(delta)))", throwing: true))
            refreshMemory()
        case .memoryFill(let memoryIndex):
            try requireMemory(memoryIndex)
            let (destination, value, count) = (stack[stack.count - 3], stack[stack.count - 2], stack[stack.count - 1])
            _ = pop(3)
            emit("try c.memoryFill(destination: \(read(destination)), value: \(read(value)), count: \(read(count)))")
        case .memoryCopy(let destinationMemory, let sourceMemory):
            try requireMemory(destinationMemory)
            try requireMemory(sourceMemory)
            let (destination, source, count) = (stack[stack.count - 3], stack[stack.count - 2], stack[stack.count - 1])
            _ = pop(3)
            emit("try c.memoryCopy(destination: \(read(destination)), source: \(read(source)), count: \(read(count)))")
        case .memoryInit(let dataIndex):
            try requireMemory(0)
            let (destination, source, count) = (stack[stack.count - 3], stack[stack.count - 2], stack[stack.count - 1])
            _ = pop(3)
            emit("try c.memoryInit(segment: \(dataIndex), destination: \(read(destination)), source: \(read(source)), count: \(read(count)))")
        case .dataDrop(let dataIndex):
            emit("c.dataDrop(segment: \(dataIndex))")
        case .tableGet(let table):
            try requireTable32(table)
            let element = pop()
            push(temporary(.ref(info.tables[Int(table)].elementType), "c.tableGet(\(table), \(read(element)))", throwing: true))
        case .tableSet(let table):
            try requireTable32(table)
            let value = pop()
            let element = pop()
            emit("try c.tableSet(\(table), \(read(element)), \(read(value)))")
        case .tableSize(let table):
            try requireTable32(table)
            push(temporary(.i32, "c.tableSize(\(table))"))
        case .tableGrow(let table):
            try requireTable32(table)
            let delta = pop()
            let value = pop()
            push(temporary(.i32, "c.tableGrow(\(table), \(read(value)), \(read(delta)))", throwing: true))
        case .tableFill(let table):
            try requireTable32(table)
            let (destination, value, count) = (stack[stack.count - 3], stack[stack.count - 2], stack[stack.count - 1])
            _ = pop(3)
            emit("try c.tableFill(\(table), destination: \(read(destination)), value: \(read(value)), count: \(read(count)))")
        case .tableCopy(let destinationTable, let sourceTable):
            try requireTable32(destinationTable)
            try requireTable32(sourceTable)
            let (destination, source, count) = (stack[stack.count - 3], stack[stack.count - 2], stack[stack.count - 1])
            _ = pop(3)
            emit(
                "try c.tableCopy(destinationTable: \(destinationTable), sourceTable: \(sourceTable), destination: \(read(destination)), source: \(read(source)), count: \(read(count)))"
            )
        case .tableInit(let elementIndex, let table):
            try requireTable32(table)
            let (destination, source, count) = (stack[stack.count - 3], stack[stack.count - 2], stack[stack.count - 1])
            _ = pop(3)
            emit("try c.tableInit(\(table), segment: \(elementIndex), destination: \(read(destination)), source: \(read(source)), count: \(read(count)))")
        case .elemDrop(let elementIndex):
            emit("c.elemDrop(segment: \(elementIndex))")
        case .i32Const(let value):
            push(temporary(.i32, "0x\(String(UInt32(bitPattern: value), radix: 16))"))
        case .i64Const(let value):
            push(temporary(.i64, "0x\(String(UInt64(bitPattern: value), radix: 16))"))
        case .f32Const(let value):
            push(temporary(.f32, "Float(bitPattern: 0x\(String(value.bitPattern, radix: 16)))"))
        case .f64Const(let value):
            push(temporary(.f64, "Double(bitPattern: 0x\(String(value.bitPattern, radix: 16)))"))
        case .refNull(let heapType):
            if heapType == .abstract(.exnRef) { throw UnsupportedFeature("exnref values") }
            push(temporary(.ref(ReferenceType(isNullable: true, heapType: heapType)), Self.nullReference))
        case .refIsNull:
            let value = pop()
            push(temporary(.i32, "AOTOps.bool(\(read(value)) & \(Self.nullReference) != 0)"))
        case .refFunc(let index):
            push(temporary(.ref(.funcRef), "c.refFunc(\(index))"))
        case .i32Eqz:
            let a = pop()
            push(temporary(.i32, "AOTOps.bool(\(read(a)) == 0)"))
        case .i64Eqz:
            let a = pop()
            push(temporary(.i32, "AOTOps.bool(\(read(a)) == 0)"))
        case .cmp(let cmp):
            let b = pop()
            let a = pop()
            push(temporary(.i32, "AOTOps.bool(\(Self.comparison(cmp, read(a), read(b))))"))
        case .unary(let unary):
            let a = pop()
            let (t, expression) = Self.unary(unary, read(a))
            push(temporary(t, expression))
        case .binary(let binary):
            let b = pop()
            let a = pop()
            let (t, expression, throwing) = Self.binary(binary, read(a), read(b))
            push(temporary(t, expression, throwing: throwing))
        case .conversion(let conversion):
            let a = pop()
            let (t, expression, throwing) = Self.conversion(conversion, read(a))
            push(temporary(t, expression, throwing: throwing))
        case .v128Const(let value):
            emitVectorConst(value)
        case .simd(let simd):
            try emitSimd(simd)
        case .simdLane(let instruction, let lane):
            try emitSimdLane(instruction, lane: lane)
        case .simdMemLane(let instruction, let memarg, let lane):
            try emitSimdMemLane(instruction, memarg: memarg, lane: lane)
        case .i8x16Shuffle(let lanes):
            try emitShuffle(lanes)
        default:
            throw UnsupportedFeature("instruction \(instruction)")
        }
    }

    private mutating func emitLoad(_ load: Instruction.Load, memarg: MemArg) throws(UnsupportedFeature) {
        let (t, storage, convert): (ValueType, String, (String) -> String)
        switch load {
        case .i32Load: (t, storage, convert) = (.i32, "UInt32", { $0 })
        case .i64Load: (t, storage, convert) = (.i64, "UInt64", { $0 })
        case .f32Load: (t, storage, convert) = (.f32, "UInt32", { "Float(bitPattern: \($0))" })
        case .f64Load: (t, storage, convert) = (.f64, "UInt64", { "Double(bitPattern: \($0))" })
        case .i32Load8S: (t, storage, convert) = (.i32, "Int8", { "UInt32(bitPattern: Int32(\($0)))" })
        case .i32Load8U: (t, storage, convert) = (.i32, "UInt8", { "UInt32(\($0))" })
        case .i32Load16S: (t, storage, convert) = (.i32, "Int16", { "UInt32(bitPattern: Int32(\($0)))" })
        case .i32Load16U: (t, storage, convert) = (.i32, "UInt16", { "UInt32(\($0))" })
        case .i64Load8S: (t, storage, convert) = (.i64, "Int8", { "UInt64(bitPattern: Int64(\($0)))" })
        case .i64Load8U: (t, storage, convert) = (.i64, "UInt8", { "UInt64(\($0))" })
        case .i64Load16S: (t, storage, convert) = (.i64, "Int16", { "UInt64(bitPattern: Int64(\($0)))" })
        case .i64Load16U: (t, storage, convert) = (.i64, "UInt16", { "UInt64(\($0))" })
        case .i64Load32S: (t, storage, convert) = (.i64, "Int32", { "UInt64(bitPattern: Int64(\($0)))" })
        case .i64Load32U: (t, storage, convert) = (.i64, "UInt32", { "UInt64(\($0))" })
        default: return try emitVectorLoad(load, memarg: memarg)
        }
        let address = pop()
        let m = try memory()
        let access = "\(read(address)), offset: \(memarg.offset), as: \(storage).self"
        if isGuarded(offset: memarg.offset, width: Self.byteCount(of: storage)) {
            push(temporary(t, convert("\(m).loadGuarded(\(access))")))
        } else {
            needsMemorySize = true
            push(temporary(t, convert("\(m).load(\(access))"), throwing: true))
        }
    }

    /// The bytes an access of `storage` touches.
    private static func byteCount(of storage: String) -> UInt64 {
        switch storage {
        case "UInt8", "Int8": return 1
        case "UInt16", "Int16": return 2
        case "UInt32", "Int32": return 4
        default: return 8
        }
    }

    /// Whether an access still checks `m.size`, which decides whether `m` has to be re-read
    /// after a call; see `patchDeclarations`.
    var needsMemorySize = false

    /// Whether an access at a static `offset` of `width` bytes can be left to the guard pages.
    ///
    /// The guard region beyond the 4 GiB an `i32` address reaches is what makes a guarded access
    /// safe, so an access that a large static offset could push past it keeps its software check.
    func isGuarded(offset: UInt64, width: UInt64) -> Bool {
        guardsMemory && offset &+ width <= AOTGuardedMemory.offsetLimit
    }

    private mutating func emitStore(_ store: Instruction.Store, memarg: MemArg) throws(UnsupportedFeature) {
        let convert: (String) -> String
        let width: UInt64
        switch store {
        case .i32Store: (convert, width) = ({ $0 }, 4)
        case .i64Store: (convert, width) = ({ $0 }, 8)
        case .f32Store: (convert, width) = ({ "\($0).bitPattern" }, 4)
        case .f64Store: (convert, width) = ({ "\($0).bitPattern" }, 8)
        case .i32Store8, .i64Store8: (convert, width) = ({ "UInt8(truncatingIfNeeded: \($0))" }, 1)
        case .i32Store16, .i64Store16: (convert, width) = ({ "UInt16(truncatingIfNeeded: \($0))" }, 2)
        case .i64Store32: (convert, width) = ({ "UInt32(truncatingIfNeeded: \($0))" }, 4)
        default: return try emitVectorStore(store, memarg: memarg)
        }
        let value = pop()
        let address = pop()
        let m = try memory()
        let access = "\(read(address)), offset: \(memarg.offset), \(convert(read(value)))"
        if isGuarded(offset: memarg.offset, width: width) {
            emit("\(m).storeGuarded(\(access))")
        } else {
            needsMemorySize = true
            emit("try \(m).store(\(access))")
        }
    }

    // MARK: - Numeric instructions

    private static func comparison(_ cmp: Instruction.Cmp, _ a: String, _ b: String) -> String {
        func signed32(_ op: String) -> String { "Int32(bitPattern: \(a)) \(op) Int32(bitPattern: \(b))" }
        func signed64(_ op: String) -> String { "Int64(bitPattern: \(a)) \(op) Int64(bitPattern: \(b))" }
        switch cmp {
        case .i32Eq, .i64Eq, .f32Eq, .f64Eq: return "\(a) == \(b)"
        case .i32Ne, .i64Ne, .f32Ne, .f64Ne: return "\(a) != \(b)"
        case .i32LtS: return signed32("<")
        case .i32GtS: return signed32(">")
        case .i32LeS: return signed32("<=")
        case .i32GeS: return signed32(">=")
        case .i64LtS: return signed64("<")
        case .i64GtS: return signed64(">")
        case .i64LeS: return signed64("<=")
        case .i64GeS: return signed64(">=")
        case .i32LtU, .i64LtU, .f32Lt, .f64Lt: return "\(a) < \(b)"
        case .i32GtU, .i64GtU, .f32Gt, .f64Gt: return "\(a) > \(b)"
        case .i32LeU, .i64LeU, .f32Le, .f64Le: return "\(a) <= \(b)"
        case .i32GeU, .i64GeU, .f32Ge, .f64Ge: return "\(a) >= \(b)"
        }
    }

    private static func unary(_ unary: Instruction.Unary, _ a: String) -> (ValueType, String) {
        switch unary {
        case .i32Clz: return (.i32, "UInt32(\(a).leadingZeroBitCount)")
        case .i32Ctz: return (.i32, "UInt32(\(a).trailingZeroBitCount)")
        case .i32Popcnt: return (.i32, "UInt32(\(a).nonzeroBitCount)")
        case .i64Clz: return (.i64, "UInt64(\(a).leadingZeroBitCount)")
        case .i64Ctz: return (.i64, "UInt64(\(a).trailingZeroBitCount)")
        case .i64Popcnt: return (.i64, "UInt64(\(a).nonzeroBitCount)")
        case .f32Abs: return (.f32, "Swift.abs(\(a))")
        case .f32Neg: return (.f32, "-\(a)")
        case .f32Ceil: return (.f32, "AOTOps.f32Ceil(\(a))")
        case .f32Floor: return (.f32, "AOTOps.f32Floor(\(a))")
        case .f32Trunc: return (.f32, "AOTOps.f32Trunc(\(a))")
        case .f32Nearest: return (.f32, "AOTOps.f32Nearest(\(a))")
        case .f32Sqrt: return (.f32, "AOTOps.f32Sqrt(\(a))")
        case .f64Abs: return (.f64, "Swift.abs(\(a))")
        case .f64Neg: return (.f64, "-\(a)")
        case .f64Ceil: return (.f64, "AOTOps.f64Ceil(\(a))")
        case .f64Floor: return (.f64, "AOTOps.f64Floor(\(a))")
        case .f64Trunc: return (.f64, "AOTOps.f64Trunc(\(a))")
        case .f64Nearest: return (.f64, "AOTOps.f64Nearest(\(a))")
        case .f64Sqrt: return (.f64, "AOTOps.f64Sqrt(\(a))")
        case .i32Extend8S: return (.i32, "UInt32(bitPattern: Int32(Int8(truncatingIfNeeded: \(a))))")
        case .i32Extend16S: return (.i32, "UInt32(bitPattern: Int32(Int16(truncatingIfNeeded: \(a))))")
        case .i64Extend8S: return (.i64, "UInt64(bitPattern: Int64(Int8(truncatingIfNeeded: \(a))))")
        case .i64Extend16S: return (.i64, "UInt64(bitPattern: Int64(Int16(truncatingIfNeeded: \(a))))")
        case .i64Extend32S: return (.i64, "UInt64(bitPattern: Int64(Int32(truncatingIfNeeded: \(a))))")
        }
    }

    private static func binary(_ binary: Instruction.Binary, _ a: String, _ b: String) -> (ValueType, String, Bool) {
        switch binary {
        case .i32Add: return (.i32, "\(a) &+ \(b)", false)
        case .i32Sub: return (.i32, "\(a) &- \(b)", false)
        case .i32Mul: return (.i32, "\(a) &* \(b)", false)
        case .i32DivS: return (.i32, "AOTOps.i32DivS(\(a), \(b))", true)
        case .i32DivU: return (.i32, "AOTOps.i32DivU(\(a), \(b))", true)
        case .i32RemS: return (.i32, "AOTOps.i32RemS(\(a), \(b))", true)
        case .i32RemU: return (.i32, "AOTOps.i32RemU(\(a), \(b))", true)
        case .i32And: return (.i32, "\(a) & \(b)", false)
        case .i32Or: return (.i32, "\(a) | \(b)", false)
        case .i32Xor: return (.i32, "\(a) ^ \(b)", false)
        case .i32Shl: return (.i32, "AOTOps.i32Shl(\(a), \(b))", false)
        case .i32ShrS: return (.i32, "AOTOps.i32ShrS(\(a), \(b))", false)
        case .i32ShrU: return (.i32, "AOTOps.i32ShrU(\(a), \(b))", false)
        case .i32Rotl: return (.i32, "AOTOps.i32Rotl(\(a), \(b))", false)
        case .i32Rotr: return (.i32, "AOTOps.i32Rotr(\(a), \(b))", false)
        case .i64Add: return (.i64, "\(a) &+ \(b)", false)
        case .i64Sub: return (.i64, "\(a) &- \(b)", false)
        case .i64Mul: return (.i64, "\(a) &* \(b)", false)
        case .i64DivS: return (.i64, "AOTOps.i64DivS(\(a), \(b))", true)
        case .i64DivU: return (.i64, "AOTOps.i64DivU(\(a), \(b))", true)
        case .i64RemS: return (.i64, "AOTOps.i64RemS(\(a), \(b))", true)
        case .i64RemU: return (.i64, "AOTOps.i64RemU(\(a), \(b))", true)
        case .i64And: return (.i64, "\(a) & \(b)", false)
        case .i64Or: return (.i64, "\(a) | \(b)", false)
        case .i64Xor: return (.i64, "\(a) ^ \(b)", false)
        case .i64Shl: return (.i64, "AOTOps.i64Shl(\(a), \(b))", false)
        case .i64ShrS: return (.i64, "AOTOps.i64ShrS(\(a), \(b))", false)
        case .i64ShrU: return (.i64, "AOTOps.i64ShrU(\(a), \(b))", false)
        case .i64Rotl: return (.i64, "AOTOps.i64Rotl(\(a), \(b))", false)
        case .i64Rotr: return (.i64, "AOTOps.i64Rotr(\(a), \(b))", false)
        case .f32Add: return (.f32, "\(a) + \(b)", false)
        case .f32Sub: return (.f32, "\(a) - \(b)", false)
        case .f32Mul: return (.f32, "\(a) * \(b)", false)
        case .f32Div: return (.f32, "\(a) / \(b)", false)
        case .f32Min: return (.f32, "AOTOps.f32Min(\(a), \(b))", false)
        case .f32Max: return (.f32, "AOTOps.f32Max(\(a), \(b))", false)
        case .f32Copysign: return (.f32, "AOTOps.f32CopySign(\(a), \(b))", false)
        case .f64Add: return (.f64, "\(a) + \(b)", false)
        case .f64Sub: return (.f64, "\(a) - \(b)", false)
        case .f64Mul: return (.f64, "\(a) * \(b)", false)
        case .f64Div: return (.f64, "\(a) / \(b)", false)
        case .f64Min: return (.f64, "AOTOps.f64Min(\(a), \(b))", false)
        case .f64Max: return (.f64, "AOTOps.f64Max(\(a), \(b))", false)
        case .f64Copysign: return (.f64, "AOTOps.f64CopySign(\(a), \(b))", false)
        }
    }

    private static func conversion(_ conversion: Instruction.Conversion, _ a: String) -> (ValueType, String, Bool) {
        switch conversion {
        case .i32WrapI64: return (.i32, "UInt32(truncatingIfNeeded: \(a))", false)
        case .i32TruncF32S: return (.i32, "AOTOps.i32TruncF32S(\(a))", true)
        case .i32TruncF32U: return (.i32, "AOTOps.i32TruncF32U(\(a))", true)
        case .i32TruncF64S: return (.i32, "AOTOps.i32TruncF64S(\(a))", true)
        case .i32TruncF64U: return (.i32, "AOTOps.i32TruncF64U(\(a))", true)
        case .i64ExtendI32S: return (.i64, "UInt64(bitPattern: Int64(Int32(bitPattern: \(a))))", false)
        case .i64ExtendI32U: return (.i64, "UInt64(\(a))", false)
        case .i64TruncF32S: return (.i64, "AOTOps.i64TruncF32S(\(a))", true)
        case .i64TruncF32U: return (.i64, "AOTOps.i64TruncF32U(\(a))", true)
        case .i64TruncF64S: return (.i64, "AOTOps.i64TruncF64S(\(a))", true)
        case .i64TruncF64U: return (.i64, "AOTOps.i64TruncF64U(\(a))", true)
        case .f32ConvertI32S: return (.f32, "AOTOps.f32ConvertI32S(\(a))", false)
        case .f32ConvertI32U: return (.f32, "AOTOps.f32ConvertI32U(\(a))", false)
        case .f32ConvertI64S: return (.f32, "AOTOps.f32ConvertI64S(\(a))", false)
        case .f32ConvertI64U: return (.f32, "AOTOps.f32ConvertI64U(\(a))", false)
        case .f32DemoteF64: return (.f32, "Float(\(a))", false)
        case .f64ConvertI32S: return (.f64, "AOTOps.f64ConvertI32S(\(a))", false)
        case .f64ConvertI32U: return (.f64, "AOTOps.f64ConvertI32U(\(a))", false)
        case .f64ConvertI64S: return (.f64, "AOTOps.f64ConvertI64S(\(a))", false)
        case .f64ConvertI64U: return (.f64, "AOTOps.f64ConvertI64U(\(a))", false)
        case .f64PromoteF32: return (.f64, "Double(\(a))", false)
        case .i32ReinterpretF32: return (.i32, "\(a).bitPattern", false)
        case .i64ReinterpretF64: return (.i64, "\(a).bitPattern", false)
        case .f32ReinterpretI32: return (.f32, "Float(bitPattern: \(a))", false)
        case .f64ReinterpretI64: return (.f64, "Double(bitPattern: \(a))", false)
        case .i32TruncSatF32S: return (.i32, "AOTOps.i32TruncSatF32S(\(a))", false)
        case .i32TruncSatF32U: return (.i32, "AOTOps.i32TruncSatF32U(\(a))", false)
        case .i32TruncSatF64S: return (.i32, "AOTOps.i32TruncSatF64S(\(a))", false)
        case .i32TruncSatF64U: return (.i32, "AOTOps.i32TruncSatF64U(\(a))", false)
        case .i64TruncSatF32S: return (.i64, "AOTOps.i64TruncSatF32S(\(a))", false)
        case .i64TruncSatF32U: return (.i64, "AOTOps.i64TruncSatF32U(\(a))", false)
        case .i64TruncSatF64S: return (.i64, "AOTOps.i64TruncSatF64S(\(a))", false)
        case .i64TruncSatF64U: return (.i64, "AOTOps.i64TruncSatF64U(\(a))", false)
        }
    }
}
