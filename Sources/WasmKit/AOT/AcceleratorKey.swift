import WasmParser
import WasmTypes
import _CWasmKit

/// A value a native body reads from its link record.
enum AcceleratorSlot {
    case callee(FunctionIndex)
    case global(UInt32)
    case type(FunctionType)
    case literal(UInt64)
}

/// The canonical form of a guest function body.
///
/// Two functions with the same canonical form can share one native body. What
/// differs between plugins that were linked from the same libraries is where
/// the linker put things, so module-local indices and address-like constants
/// are replaced with slots. What a slot refers to is checked structurally: the
/// form has the signature of each callee and indirect call, and the type of
/// each global. A guest body that validates in its own module then has the
/// same meaning as the body the accelerator was compiled from.
struct AcceleratorBody {
    var bytes: [UInt8] = []
    var slots: [AcceleratorSlot] = []
    /// The slot used by each instruction that can have one, in order. `nil` is
    /// a constant that is part of the form.
    var uses: [Int?] = []
    /// The `i32.const` instructions that have a slot, by their position among the body's `i32.const`s.
    var addressSites: [Int] = []

    /// Which `i32.const`s are left out of the form.
    private enum AddressRule {
        /// The ones whose value looks like an address.
        case byValue
        /// The ones at these positions.
        case at(Set<Int>)
        /// All, without giving them a slot.
        case all
    }

    /// Whether a constant is left out of the form. Small ones are flags, sizes
    /// and field offsets, and large ones are masks and sentinels. Both matter
    /// to the generated code and don't move. The rest can be an address or a
    /// table index.
    static func isRelocatable(_ value: UInt32) -> Bool { value >= 256 && value < 1 << 28 }

    static func isRelocatable(_ value: UInt64) -> Bool {
        isRelocatable(UInt32(truncatingIfNeeded: value)) || isRelocatable(UInt32(value >> 32))
    }

    private static func key(_ bytes: [UInt8]) -> (UInt64, UInt64) {
        var key: [UInt64] = [0, 0]
        wasmkit_accelerator_key(bytes, bytes.count, &key)
        return (key[0], key[1])
    }

    var key: (UInt64, UInt64) { Self.key(bytes) }

    /// The key of the call adapters for a signature.
    static func signatureKey(_ type: FunctionType) -> (UInt64, UInt64)? {
        var body = AcceleratorBody()
        body.bytes = [0xff]
        guard body.encode(type) else { return nil }
        return body.key
    }

    private mutating func encode(_ type: ValueType) -> Bool {
        switch type {
        case .i32: bytes.append(0x7f)
        case .i64: bytes.append(0x7e)
        case .f32: bytes.append(0x7d)
        case .f64: bytes.append(0x7c)
        default: return false
        }
        return true
    }

    private mutating func encode(_ type: FunctionType) -> Bool {
        guard type.results.count <= 1 else { return false }
        encode(UInt64(type.parameters.count))
        for parameter in type.parameters { guard encode(parameter) else { return false } }
        encode(UInt64(type.results.count))
        for result in type.results { guard encode(result) else { return false } }
        return true
    }

    private mutating func encode(_ value: UInt64) {
        var value = value
        while value >= 0x80 {
            bytes.append(UInt8(truncatingIfNeeded: value) | 0x80)
            value >>= 7
        }
        bytes.append(UInt8(value))
    }

    private mutating func constant(_ opcode: UInt8, _ value: UInt64, relocatable: Bool) {
        bytes.append(opcode)
        if relocatable {
            bytes.append(1)
            uses.append(slots.count)
            slots.append(.literal(value))
        } else {
            bytes.append(0)
            encode(value)
            uses.append(nil)
        }
    }

    /// Finds the form of a function that an accelerator has native code for.
    ///
    /// The address of a function is a table index, and a small one looks like any other small constant. If
    /// the plain form is unknown, the accelerator may still have functions of the same shape, which is the form
    /// without any `i32.const`. `addressSites` gives the constants that were addresses in those. The form records
    /// which constants are left out, and native code reads those from the link record. A match is therefore
    /// always right, whether or not the constant was an address here.
    /// Returns the form with what `lookup` found for its key.
    static func find<Found>(
        _ index: Int, in module: Module, lookup: ((UInt64, UInt64)) -> Found?, addressSites: (_ shape: UInt64) -> [[Int]]
    ) throws -> (body: AcceleratorBody, found: Found)? {
        guard let plain = try describe(index, in: module, leavingOut: .byValue) else { return nil }
        if let found = lookup(plain.key) { return (plain, found) }
        guard let shape = try shape(index, in: module) else { return nil }
        for sites in addressSites(shape) {
            if let body = try describe(index, in: module, leavingOut: .at(Set(sites))), let found = lookup(body.key) {
                return (body, found)
            }
        }
        return nil
    }

    static func shape(_ index: Int, in module: Module) throws -> UInt64? {
        try describe(index, in: module, leavingOut: .all)?.key.0
    }

    /// Returns `nil` for a body that uses something accelerators don't support.
    static func describe(_ index: Int, in module: Module) throws -> AcceleratorBody? {
        try describe(index, in: module, leavingOut: .byValue)
    }

    private static func describe(_ index: Int, in module: Module, leavingOut rule: AddressRule) throws -> AcceleratorBody? {
        let function = module.functions[index]
        let expression = function.code.expression
        var body = AcceleratorBody()
        body.bytes.reserveCapacity(expression.count + 32)
        guard body.encode(function.type) else { return nil }
        body.encode(UInt64(function.code.locals.count))
        for local in function.code.locals { guard body.encode(local) else { return nil } }

        // The interpreter validates a body when it translates it, which native code skips. What the form
        // leaves out but validation depends on is therefore checked here.
        let hasMemory = !module.memoryTypes.isEmpty
        let hasTable = !module.tableTypes.isEmpty
        var constantCount = 0
        var globals: [UInt32: Int] = [:]
        var types: [FunctionType: Int] = [:]
        var parser = ExpressionParser(code: function.code)
        let firstOffset = parser.offset
        while let visit = try parser.parse() {
            let instruction = visit.parsedInstruction
            let binaryOffset = visit.binaryOffset
            switch instruction {
            case .call(let callee):
                guard let type = try? module.resolveFunctionType(callee) else { return nil }
                body.bytes.append(0x10)
                guard body.encode(type) else { return nil }
                body.uses.append(body.slots.count)
                body.slots.append(.callee(callee))
            case .callIndirect(let typeIndex, let table):
                guard table == 0, hasTable, let type = try? module.types.functionType(at: typeIndex) else { return nil }
                let slot = types[type] ?? body.slots.count
                if slot == body.slots.count {
                    types[type] = slot
                    body.slots.append(.type(type))
                }
                body.bytes.append(0x11)
                guard body.encode(type) else { return nil }
                body.encode(UInt64(slot))
                body.uses.append(slot)
            case .globalGet(let global), .globalSet(let global):
                guard let type = module.accelerableGlobalType(global) else { return nil }
                let slot = globals[global] ?? body.slots.count
                if slot == body.slots.count {
                    globals[global] = slot
                    body.slots.append(.global(global))
                }
                if case .globalGet = instruction { body.bytes.append(0x23) } else { body.bytes.append(0x24) }
                body.bytes.append(type.mutability == .variable ? 1 : 0)
                guard body.encode(type.valueType) else { return nil }
                body.encode(UInt64(slot))
                body.uses.append(slot)
            case .i32Const(let value):
                let bits = UInt32(bitPattern: value)
                let isAddress: Bool
                switch rule {
                case .byValue: isAddress = isRelocatable(bits)
                case .at(let sites): isAddress = sites.contains(constantCount)
                case .all:
                    body.bytes.append(0x41)
                    continue
                }
                if isAddress { body.addressSites.append(constantCount) }
                constantCount += 1
                body.constant(0x41, UInt64(bits), relocatable: isAddress)
            case .i64Const(let value):
                let bits = UInt64(bitPattern: value)
                body.constant(0x42, bits, relocatable: isRelocatable(bits))
            case .load(_, let memarg), .store(_, let memarg):
                let alignment: Int
                switch instruction {
                case .load(let load, _): alignment = load.naturalAlignment
                case .store(let store, _): alignment = store.naturalAlignment
                default: return nil
                }
                guard hasMemory, memarg.align <= alignment, memarg.memory == 0, let offset = UInt32(exactly: memarg.offset) else { return nil }
                // The opcode without its immediates. Alignment is only a hint.
                let start = expression.startIndex + binaryOffset - firstOffset
                let opcode = expression[start]
                guard (0x28...0x3e).contains(opcode) else { return nil }
                body.constant(opcode, UInt64(offset), relocatable: isRelocatable(offset))
            case .block(let type), .loop(let type), .if(let type):
                let signature: FunctionType
                switch type {
                case .empty: signature = .init(parameters: [])
                case .type(let result): signature = .init(parameters: [], results: [result])
                case .funcType(let index):
                    guard let resolved = try? module.types.functionType(at: index) else { return nil }
                    signature = resolved
                }
                switch instruction {
                case .block: body.bytes.append(0x02)
                case .loop: body.bytes.append(0x03)
                default: body.bytes.append(0x04)
                }
                guard body.encode(signature) else { return nil }
            default:
                let start = expression.startIndex + binaryOffset - firstOffset
                // The rest goes in as it is, so nothing in it may depend on the module. The emitter cannot be
                // relied on to reject such instructions, as it skips unreachable ones.
                switch expression[start] {
                case 0x00, 0x01, 0x05, 0x0b...0x0f, 0x1a, 0x1b, 0x20...0x22, 0x43...0xc4: break
                case 0x3f, 0x40: guard hasMemory else { return nil }
                case 0xfc:
                    switch expression[start + 1] {
                    case 0...7: break
                    case 10, 11: guard hasMemory else { return nil }
                    default: return nil
                    }
                default: return nil
                }
                let end = expression.startIndex + parser.offset - firstOffset
                // Most instructions are a few bytes, too few for appending a slice to pay off.
                for position in start..<end { body.bytes.append(expression[position]) }
            }
        }
        return body
    }
}

extension Module {
    fileprivate func accelerableGlobalType(_ index: UInt32) -> GlobalType? {
        // Global imports are excluded when a module is considered at all.
        globals.indices.contains(Int(index)) ? globals[Int(index)].type : nil
    }
}
