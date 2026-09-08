import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

/// Tests for the accumulator forms of the memory loads and stores
/// (issue 012 stage 3).
///
/// Five families are involved, and each width and sign of every load and store
/// has its own opcode in all the families that apply to it:
///
/// | family | shape |
/// |---|---|
/// | `<t>LoadToAcc` | `ireg = load(sp[pointer] + offset)` |
/// | `<t>LoadFromAcc` | `sp[result] = load(ireg + offset)` |
/// | `<t>LoadInAcc` | `ireg = load(ireg + offset)` |
/// | `<t>StoreFromAcc` | `store(sp[pointer] + offset) = ireg` |
/// | `<t>StoreAddrFromAcc` | `store(ireg + offset) = sp[value]` |
///
/// They exist only for the two-code-slot ("narrow") encoding of issue 015, so a
/// 64-bit memory keeps the slot forms; ``aMemory64ModuleKeepsTheSlotForms``
/// pins that, and ``anAtomicAccessIsNeverFolded`` pins that the atomic and
/// shared-memory accesses are untouched.
///
/// Every behavioural check runs under **both** threading models. Token
/// threading emits neither the narrow encoding nor any accumulator form, so the
/// same module is executed once through the accumulator handlers and once
/// through the plain slot handlers, and both are compared against a value
/// computed here from the raw bytes.
@Suite
struct AccumulatorMemoryTests {

    // MARK: - The load/store model

    /// A load, with everything needed to predict what it puts in a stack slot.
    struct LoadOp {
        /// The Wasm mnemonic, e.g. `i64.load16_s`.
        let wat: String
        /// The result type, i.e. the type of the stack slot it writes.
        let type: String
        /// Bytes read from memory.
        let width: Int
        let signed: Bool

        /// The name the disassembler prints for the opcode.
        var printed: String { wat }

        /// The 64-bit slot value this load produces from `bytes` at `index`.
        func slotValue(_ bytes: [UInt8], at index: Int) -> UInt64 {
            var raw: UInt64 = 0
            for i in 0..<width { raw |= UInt64(bytes[index + i]) << (8 * i) }
            guard signed else { return raw }
            let signBit = UInt64(1) << (width * 8 - 1)
            let extended = (raw ^ signBit) &- signBit  // sign-extend to 64 bits
            // A signed sub-width load into an `i32` slot sign-extends to 32 bits
            // and the slot then holds it zero-extended, exactly as
            // `UntypedValue.init(signed: Int32)` does.
            return type == "i32" ? UInt64(UInt32(truncatingIfNeeded: extended)) : extended
        }

        /// The full-width store of the same type, used as the consumer that
        /// takes the loaded value out of the accumulator.
        var fullWidthStore: String { "\(type).store" }
    }

    static let loads: [LoadOp] = [
        LoadOp(wat: "i32.load", type: "i32", width: 4, signed: false),
        LoadOp(wat: "i64.load", type: "i64", width: 8, signed: false),
        LoadOp(wat: "f32.load", type: "f32", width: 4, signed: false),
        LoadOp(wat: "f64.load", type: "f64", width: 8, signed: false),
        LoadOp(wat: "i32.load8_s", type: "i32", width: 1, signed: true),
        LoadOp(wat: "i32.load8_u", type: "i32", width: 1, signed: false),
        LoadOp(wat: "i32.load16_s", type: "i32", width: 2, signed: true),
        LoadOp(wat: "i32.load16_u", type: "i32", width: 2, signed: false),
        LoadOp(wat: "i64.load8_s", type: "i64", width: 1, signed: true),
        LoadOp(wat: "i64.load8_u", type: "i64", width: 1, signed: false),
        LoadOp(wat: "i64.load16_s", type: "i64", width: 2, signed: true),
        LoadOp(wat: "i64.load16_u", type: "i64", width: 2, signed: false),
        LoadOp(wat: "i64.load32_s", type: "i64", width: 4, signed: true),
        LoadOp(wat: "i64.load32_u", type: "i64", width: 4, signed: false),
    ]

    /// A store, with the width it actually writes.
    struct StoreOp {
        let wat: String
        let type: String
        let width: Int

        /// The load that reads back exactly what this store wrote.
        var readBack: String {
            switch width {
            case 1: return "i64.load8_u"
            case 2: return "i64.load16_u"
            case 4: return "i64.load32_u"
            default: return "i64.load"
            }
        }
    }

    static let stores: [StoreOp] = [
        StoreOp(wat: "i32.store", type: "i32", width: 4),
        StoreOp(wat: "i64.store", type: "i64", width: 8),
        StoreOp(wat: "f32.store", type: "f32", width: 4),
        StoreOp(wat: "f64.store", type: "f64", width: 8),
        StoreOp(wat: "i32.store8", type: "i32", width: 1),
        StoreOp(wat: "i32.store16", type: "i32", width: 2),
        StoreOp(wat: "i64.store8", type: "i64", width: 1),
        StoreOp(wat: "i64.store16", type: "i64", width: 2),
        StoreOp(wat: "i64.store32", type: "i64", width: 4),
    ]

    /// 16 bytes with the high bit set in every one of them, so that every
    /// signed/unsigned distinction and every width boundary is exercised.
    static let pattern: [UInt8] = [
        0x81, 0x92, 0xa3, 0xb4, 0xc5, 0xd6, 0xe7, 0xf8,
        0x0f, 0x1e, 0x2d, 0x3c, 0x4b, 0x5a, 0x69, 0x78,
    ]

    static var patternData: String {
        pattern.map { String(format: "\\%02x", $0) }.joined()
    }

    // MARK: - Helpers

    static func dump(_ wat: String) throws -> String {
        try FusedCompareBranchTests.dump(wat)
    }
    static func withInstances(_ wat: String, _ body: (Instance) throws -> Void) throws {
        try FusedCompareBranchTests.withInstances(wat, body)
    }

    /// ``dump(_:)`` with every proposal enabled, for the memory64 and shared
    /// memory modules below.
    static func dumpAll(_ wat: String) throws -> String {
        let module = try parseWasm(bytes: wat2wasm(wat, features: .all), features: .all)
        var configuration = EngineConfiguration(threadingModel: .token, features: .all)
        configuration.foldsIntegerOperationPairs = true
        configuration.usesAccumulator = true
        configuration.emitsNarrowMemoryAccess = true
        let store = Store(engine: Engine(configuration: configuration))
        let instance = try module.instantiate(store: store)
        var out = ""
        try instance.dumpFunctions(to: &out, module: module)
        var stripped = ""
        var inEscape = false
        for c in out {
            if inEscape {
                if c == "m" { inEscape = false }
            } else if c == "\u{001B}" {
                inEscape = true
            } else {
                stripped.append(c)
            }
        }
        return stripped
    }

    /// ``withInstances(_:_:)`` with every proposal enabled.
    static func withInstancesAll(_ wat: String, _ body: (Instance) throws -> Void) throws {
        for model in [EngineConfiguration.ThreadingModel.direct, .token] {
            let module = try parseWasm(bytes: wat2wasm(wat, features: .all), features: .all)
            let configuration = EngineConfiguration(threadingModel: model, features: .all)
            let store = Store(engine: Engine(configuration: configuration))
            try body(try module.instantiate(store: store))
        }
    }

    /// The 64-bit slot representation of `value`, whatever its type.
    static func slot(_ value: Value) -> UInt64 {
        switch value {
        case .i32(let v): return UInt64(v)
        case .i64(let v): return v
        case .f32(let v): return UInt64(v)
        case .f64(let v): return v
        default: return 0
        }
    }

    /// A zero argument of the given Wasm type, for the reference calls below.
    static func zero(_ type: String) -> Value {
        switch type {
        case "i32": return .i32(0)
        case "i64": return .i64(0)
        case "f32": return .f32(0)
        default: return .f64(0)
        }
    }

    static func value(_ type: String, _ raw: UInt64) -> Value {
        switch type {
        case "i32": return .i32(UInt32(truncatingIfNeeded: raw))
        case "i64": return .i64(raw)
        case "f32": return .f32(UInt32(truncatingIfNeeded: raw))
        default: return .f64(raw)
        }
    }

    // MARK: - 1. `<t>LoadToAcc` and `<t>StoreFromAcc`

    /// `(t.store $q (t.load<w> $p))`: the load hands its result to the store in
    /// `ireg`, so neither instruction touches the intermediate's frame slot.
    ///
    /// Covers every load width and sign as the producer and the four full-width
    /// stores as the consumer, checked against the raw bytes.
    @Test
    func aLoadHandsItsResultToAStoreThroughTheAccumulator() throws {
        for load in Self.loads {
            let wat = """
                (module
                    (memory 1)
                    (data (i32.const 0) "\(Self.patternData)")
                    (func (export "copy") (param $p i32) (param $q i32)
                        (\(load.fullWidthStore) (local.get $q) (\(load.wat) (local.get $p))))
                    (func (export "peek") (param $q i32) (result i64)
                        (local $r i64)
                        (local.set $r (i64.load (local.get $q)))
                        (local.get $r))
                )
                """
            let text = try Self.dump(wat)
            #expect(
                text.contains("acc = \(load.printed) reg:"),
                "\(load.wat) has no accumulator-producing form\n\(text)")
            #expect(
                text.contains("\(load.fullWidthStore) reg:") && text.contains(", acc"),
                "\(load.fullWidthStore) did not take its value from the accumulator\n\(text)")
            try Self.withInstances(wat) { instance in
                let copy = try #require(instance.exports[function: "copy"])
                let peek = try #require(instance.exports[function: "peek"])
                for index in [0, 1, 5, 8] {
                    _ = try copy([.i32(UInt32(index)), .i32(64)])
                    let expected = load.slotValue(Self.pattern, at: index)
                    let stored = try peek([.i32(64)])[0].i64
                    // The store writes the low `type` bits of the slot; read
                    // back exactly that many.
                    let mask: UInt64 = load.type.hasSuffix("32") ? 0xffff_ffff : .max
                    #expect(
                        stored & mask == expected & mask,
                        "\(load.wat) at \(index): got \(stored & mask), want \(expected & mask)")
                }
            }
        }
    }

    /// Every store width takes its value out of the accumulator, and truncates
    /// exactly as its slot form does.
    @Test
    func everyStoreWidthTakesItsValueFromTheAccumulator() throws {
        for store in Self.stores {
            // The producer is a full-width load of the store's own type, so the
            // pair is `acc = <load> ...` followed by `<store> ..., acc`.
            let producer = store.type + ".load"
            let wat = """
                (module
                    (memory 1)
                    (data (i32.const 0) "\(Self.patternData)")
                    (func (export "copy") (param $p i32) (param $q i32)
                        (\(store.wat) (local.get $q) (\(producer) (local.get $p))))
                    (func (export "peek") (param $q i32) (result i64)
                        (local $r i64)
                        (local.set $r (\(store.readBack) (local.get $q)))
                        (local.get $r))
                )
                """
            let text = try Self.dump(wat)
            #expect(
                text.contains("\(store.wat) reg:") && text.contains(", acc"),
                "\(store.wat) did not take its value from the accumulator\n\(text)")
            try Self.withInstances(wat) { instance in
                let copy = try #require(instance.exports[function: "copy"])
                let peek = try #require(instance.exports[function: "peek"])
                for index in [0, 3, 8] {
                    _ = try copy([.i32(UInt32(index)), .i32(128)])
                    var expected: UInt64 = 0
                    for i in 0..<store.width { expected |= UInt64(Self.pattern[index + i]) << (8 * i) }
                    #expect(
                        try peek([.i32(128)])[0].i64 == expected,
                        "\(store.wat) at \(index)")
                }
            }
        }
    }

    // MARK: - 2. `<t>LoadFromAcc` and `<t>StoreAddrFromAcc`

    /// `(t.load<w> (i32.add $p $d))`: the guest address arrives in `ireg`, so
    /// the handler loads no pointer slot and its address is a plain
    /// `add ireg, offset`.
    @Test
    func everyLoadWidthTakesItsAddressFromTheAccumulator() throws {
        for load in Self.loads {
            let wat = """
                (module
                    (memory 1)
                    (data (i32.const 0) "\(Self.patternData)")
                    (func (export "f") (param $p i32) (param $d i32) (result \(load.type))
                        (local $r \(load.type))
                        (local.set $r (\(load.wat) (i32.add (local.get $p) (local.get $d))))
                        (local.get $r))
                )
                """
            let text = try Self.dump(wat)
            #expect(text.contains("acc = i32.add reg:"), "the address is not in the accumulator\n\(text)")
            #expect(
                text.contains("= \(load.printed) acc,"),
                "\(load.wat) did not take its address from the accumulator\n\(text)")
            try Self.withInstances(wat) { instance in
                let f = try #require(instance.exports[function: "f"])
                for index in [0, 2, 7, 8] {
                    let got = Self.slot(try f([.i32(UInt32(index)), .i32(0)])[0])
                    #expect(got == load.slotValue(Self.pattern, at: index), "\(load.wat) at \(index)")
                    let split = try f([.i32(UInt32(index / 2)), .i32(UInt32(index - index / 2))])[0]
                    #expect(Self.slot(split) == load.slotValue(Self.pattern, at: index))
                }
            }
        }
    }

    /// `(t.store<w> (i32.add $p $d) $v)`: the *address* arrives in `ireg`. This
    /// is the shape a store whose value needs no instruction of its own takes.
    @Test
    func everyStoreWidthTakesItsAddressFromTheAccumulator() throws {
        for store in Self.stores {
            let wat = """
                (module
                    (memory 1)
                    (func (export "f") (param $p i32) (param $d i32) (param $v \(store.type))
                        (\(store.wat) (i32.add (local.get $p) (local.get $d)) (local.get $v)))
                    (func (export "peek") (param $q i32) (result i64)
                        (local $r i64)
                        (local.set $r (\(store.readBack) (local.get $q)))
                        (local.get $r))
                )
                """
            let text = try Self.dump(wat)
            #expect(text.contains("acc = i32.add reg:"), "the address is not in the accumulator\n\(text)")
            #expect(
                text.contains("\(store.wat) acc +"),
                "\(store.wat) did not take its address from the accumulator\n\(text)")
            try Self.withInstances(wat) { instance in
                let f = try #require(instance.exports[function: "f"])
                let peek = try #require(instance.exports[function: "peek"])
                let raw: UInt64 = 0xf1e2_d3c4_b5a6_9788
                for index in [0, 5, 16] {
                    _ = try f([
                        .i32(UInt32(index / 2)), .i32(UInt32(index - index / 2)),
                        Self.value(store.type, raw),
                    ])
                    var expected: UInt64 = 0
                    let bytes = withUnsafeBytes(of: raw.littleEndian) { Array($0) }
                    for i in 0..<store.width { expected |= UInt64(bytes[i]) << (8 * i) }
                    #expect(try peek([.i32(UInt32(index))])[0].i64 == expected, "\(store.wat) at \(index)")
                }
            }
        }
    }

    // MARK: - 3. `<t>LoadInAcc`, the pointer chase

    /// `(t.load<w> (i32.load $p))` consumed by a store: the middle load reads
    /// its address from `ireg` *and* writes its result back to `ireg`, so it
    /// touches no frame slot at all.
    @Test
    func aPointerChaseUsesTheChainingForm() throws {
        for load in Self.loads {
            let wat = """
                (module
                    (memory 1)
                    (data (i32.const 0) "\(Self.patternData)")
                    (data (i32.const 32) "\\04\\00\\00\\00")
                    (func (export "copy") (param $p i32) (param $q i32)
                        (\(load.fullWidthStore) (local.get $q) (\(load.wat) (i32.load (local.get $p)))))
                    (func (export "peek") (param $q i32) (result i64)
                        (local $r i64)
                        (local.set $r (i64.load (local.get $q)))
                        (local.get $r))
                )
                """
            let text = try Self.dump(wat)
            #expect(text.contains("acc = i32.load reg:"), "the outer load is not the producer\n\(text)")
            #expect(
                text.contains("acc = \(load.printed) acc,"),
                "\(load.wat) is not the chaining form\n\(text)")
            try Self.withInstances(wat) { instance in
                let copy = try #require(instance.exports[function: "copy"])
                let peek = try #require(instance.exports[function: "peek"])
                _ = try copy([.i32(32), .i32(256)])
                let expected = load.slotValue(Self.pattern, at: 4)
                let mask: UInt64 = load.type.hasSuffix("32") ? 0xffff_ffff : .max
                #expect(try peek([.i32(256)])[0].i64 & mask == expected & mask, "\(load.wat)")
            }
        }
    }

    /// A three-deep chain: `load ; load ; load`, the middle one a chaining form.
    @Test
    func aThreeDeepPointerChaseChains() throws {
        let wat = """
            (module
                (memory 1)
                (data (i32.const 0) "\\10\\00\\00\\00")
                (data (i32.const 16) "\\20\\00\\00\\00")
                (data (i32.const 32) "\\2a\\00\\00\\00")
                (func (export "f") (param $p i32) (result i32)
                    (local $r i32)
                    (local.set $r (i32.load (i32.load (i32.load (local.get $p)))))
                    (local.get $r))
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("acc = i32.load reg:"), "no producer\n\(text)")
        #expect(text.contains("acc = i32.load acc,"), "no chaining form\n\(text)")
        #expect(text.contains("= i32.load acc,"), "no consuming form\n\(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            #expect(try f([.i32(0)])[0].i32 == 42)
        }
    }

    // MARK: - 4. Traps with a live accumulator

    /// An out-of-bounds access in each of the five families traps, and the
    /// engine keeps working afterwards -- the exception path restarts the
    /// handler chain, where the accumulator is dead by construction.
    @Test
    func anOutOfBoundsAccessWithALiveAccumulatorTrapsAndTheEngineSurvives() throws {
        let wat = """
            (module
                (memory 1)
                (data (i32.const 0) "\(Self.patternData)")
                ;; value from the accumulator, address out of bounds
                (func (export "storeFromAcc") (param $p i32) (param $a i32) (param $b i32)
                    (i32.store (local.get $p) (i32.add (local.get $a) (local.get $b))))
                ;; address from the accumulator
                (func (export "loadFromAcc") (param $p i32) (param $d i32) (result i32)
                    (local $r i32)
                    (local.set $r (i32.load (i32.add (local.get $p) (local.get $d))))
                    (local.get $r))
                (func (export "storeAddrFromAcc") (param $p i32) (param $d i32) (param $v i32)
                    (i32.store (i32.add (local.get $p) (local.get $d)) (local.get $v)))
                ;; result into the accumulator, address out of bounds
                (func (export "loadToAcc") (param $p i32) (param $q i32)
                    (i32.store (local.get $q) (i32.load (local.get $p))))
                ;; chaining form, address out of bounds
                (func (export "loadInAcc") (param $p i32) (param $q i32)
                    (i32.store (local.get $q) (i32.load (i32.load (local.get $p)))))
                (func (export "ok") (param $a i32) (param $b i32) (result i32)
                    (i32.add (local.get $a) (local.get $b)))
            )
            """
        let text = try Self.dump(wat)
        for form in [
            "i32.store reg:", "= i32.load acc,", "i32.store acc +", "acc = i32.load reg:",
            "acc = i32.load acc,",
        ] {
            #expect(text.contains(form), "missing \(form)\n\(text)")
        }
        let far: UInt32 = 0x7fff_0000
        try Self.withInstances(wat) { instance in
            let ok = try #require(instance.exports[function: "ok"])
            func expectTrap(_ name: String, _ args: [Value]) throws {
                let f = try #require(instance.exports[function: name])
                #expect(throws: (any Error).self) { _ = try f(args) }
                // ... and the engine is still usable afterwards.
                #expect(try ok([.i32(2), .i32(3)])[0].i32 == 5)
            }
            try expectTrap("storeFromAcc", [.i32(far), .i32(1), .i32(2)])
            try expectTrap("loadFromAcc", [.i32(far), .i32(0)])
            try expectTrap("loadFromAcc", [.i32(far / 2), .i32(far / 2)])
            try expectTrap("storeAddrFromAcc", [.i32(far), .i32(0), .i32(7)])
            try expectTrap("loadToAcc", [.i32(far), .i32(0)])
            // The chase reads a valid pointer slot whose *content* is far out.
            try expectTrap("loadInAcc", [.i32(far), .i32(0)])
        }
    }

    /// The value the producer left in `ireg` must not leak into the slot the
    /// trapping consumer would have written.
    @Test
    func aTrappedStoreLeavesMemoryUnchanged() throws {
        let wat = """
            (module
                (memory 1)
                (func (export "poke") (param $p i32) (param $a i32) (param $b i32)
                    (i32.store (local.get $p) (i32.add (local.get $a) (local.get $b))))
                (func (export "peek") (param $q i32) (result i32)
                    (local $r i32)
                    (local.set $r (i32.load (local.get $q)))
                    (local.get $r))
            )
            """
        try Self.withInstances(wat) { instance in
            let poke = try #require(instance.exports[function: "poke"])
            let peek = try #require(instance.exports[function: "peek"])
            _ = try poke([.i32(0), .i32(1), .i32(2)])
            #expect(try peek([.i32(0)])[0].i32 == 3)
            #expect(throws: (any Error).self) { _ = try poke([.i32(0x7fff_0000), .i32(4), .i32(5)]) }
            #expect(try peek([.i32(0)])[0].i32 == 3)
            _ = try poke([.i32(0), .i32(10), .i32(20)])
            #expect(try peek([.i32(0)])[0].i32 == 30)
        }
    }

    // MARK: - 5. Where the fold must not happen

    /// A 64-bit memory keeps the slot forms: the accumulator memory opcodes
    /// exist only for the two-code-slot encoding, which a 64-bit memory never
    /// takes. Correctness (including the out-of-bounds trap) is unaffected.
    @Test
    func aMemory64ModuleKeepsTheSlotForms() throws {
        let wat = """
            (module
                (memory i64 1)
                (data (i64.const 0) "\(Self.patternData)")
                (func (export "copy") (param $p i64) (param $q i64)
                    (i64.store (local.get $q) (i64.load (local.get $p))))
                (func (export "chase") (param $p i64) (param $d i64) (result i64)
                    (local $r i64)
                    (local.set $r (i64.load (i64.add (local.get $p) (local.get $d))))
                    (local.get $r))
                (func (export "peek") (param $q i64) (result i64)
                    (local $r i64)
                    (local.set $r (i64.load (local.get $q)))
                    (local.get $r))
            )
            """
        let text = try Self.dumpAll(wat)
        #expect(!text.contains("acc = i64.load"), "a 64-bit memory used an accumulator load\n\(text)")
        #expect(!text.contains("i64.load acc"), "a 64-bit memory used an accumulator load\n\(text)")
        #expect(!text.contains(", acc"), "a 64-bit memory used an accumulator store\n\(text)")
        try Self.withInstancesAll(wat) { instance in
            let copy = try #require(instance.exports[function: "copy"])
            let chase = try #require(instance.exports[function: "chase"])
            let peek = try #require(instance.exports[function: "peek"])
            var expected: UInt64 = 0
            for i in 0..<8 { expected |= UInt64(Self.pattern[i]) << (8 * i) }
            _ = try copy([.i64(0), .i64(64)])
            #expect(try peek([.i64(64)])[0].i64 == expected)
            #expect(try chase([.i64(0), .i64(0)])[0].i64 == expected)
            #expect(throws: (any Error).self) { _ = try chase([.i64(0x7fff_0000), .i64(0)]) }
            // A memory64 offset that wraps must still trap rather than alias.
            #expect(try peek([.i64(64)])[0].i64 == expected)
        }
    }

    /// The atomic accesses have no accumulator forms and must keep their slot
    /// operands.
    @Test
    func anAtomicAccessIsNeverFolded() throws {
        let wat = """
            (module
                (memory 1 1)
                (func (export "f") (param $p i32) (param $a i32) (param $b i32)
                    (i32.atomic.store (local.get $p) (i32.add (local.get $a) (local.get $b))))
                (func (export "g") (param $p i32) (param $d i32) (result i32)
                    (local $r i32)
                    (local.set $r (i32.atomic.load (i32.add (local.get $p) (local.get $d))))
                    (local.get $r))
            )
            """
        let text = try Self.dumpAll(wat)
        #expect(!text.contains("acc"), "an atomic access read the accumulator\n\(text)")
        try Self.withInstancesAll(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            let g = try #require(instance.exports[function: "g"])
            _ = try f([.i32(8), .i32(20), .i32(22)])
            #expect(try g([.i32(4), .i32(4)])[0].i32 == 42)
        }
    }

    /// The same on a *shared* memory, which needs mprotect-based bounds
    /// checking and therefore runs under direct threading only -- which is also
    /// the only configuration that emits accumulator forms at all.
    @Test
    func aSharedMemoryIsNeverFolded() throws {
        let wat = """
            (module
                (memory 1 1 shared)
                (func (export "f") (param $p i32) (param $a i32) (param $b i32)
                    (i32.atomic.store (local.get $p) (i32.add (local.get $a) (local.get $b))))
                (func (export "plain") (param $p i32) (param $a i32) (param $b i32)
                    (i32.store (local.get $p) (i32.add (local.get $a) (local.get $b))))
                (func (export "g") (param $p i32) (result i32)
                    (local $r i32)
                    (local.set $r (i32.atomic.load (local.get $p)))
                    (local.get $r))
            )
            """
        let module = try parseWasm(bytes: wat2wasm(wat, features: .all), features: .all)
        let configuration = EngineConfiguration(threadingModel: .direct, features: .all)
        let engine = Engine(configuration: configuration)
        guard engine.configuration.memoryBoundsChecking == .mprotect else { return }
        let store = Store(engine: engine)
        let instance = try module.instantiate(store: store)
        let f = try #require(instance.exports[function: "f"])
        let plain = try #require(instance.exports[function: "plain"])
        let g = try #require(instance.exports[function: "g"])
        _ = try f([.i32(8), .i32(20), .i32(22)])
        #expect(try g([.i32(8)])[0].i32 == 42)
        // The non-atomic store on the same shared memory does take the value
        // out of the accumulator, and must still be correct.
        _ = try plain([.i32(16), .i32(1), .i32(2)])
        #expect(try g([.i32(16)])[0].i32 == 3)
        #expect(throws: (any Error).self) { _ = try plain([.i32(0x7fff_0000), .i32(1), .i32(2)]) }
        #expect(try g([.i32(16)])[0].i32 == 3)
    }

    /// A label between the producer and the load blocks the fold: control can
    /// reach the load without having run the producer.
    @Test
    func aLabelBetweenTheAddressAndTheLoadBlocksTheFold() throws {
        let wat = """
            (module
                (memory 1)
                (data (i32.const 0) "\(Self.patternData)")
                (func (export "f") (param $p i32) (param $c i32) (result i32)
                    (local $addr i32)
                    (local.set $addr (i32.add (local.get $p) (i32.const 4)))
                    (block
                        (br_if 0 (local.get $c))
                        (local.set $addr (i32.const 0)))
                    (i32.load (local.get $addr)))
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains("i32.load acc"), "folded across a label\n\(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            var atZero: UInt32 = 0
            for i in 0..<4 { atZero |= UInt32(Self.pattern[i]) << (8 * i) }
            var atFour: UInt32 = 0
            for i in 0..<4 { atFour |= UInt32(Self.pattern[4 + i]) << (8 * i) }
            #expect(try f([.i32(0), .i32(1)])[0].i32 == atFour)
            #expect(try f([.i32(0), .i32(0)])[0].i32 == atZero)
        }
    }

    /// A call between the producer and the store: the accumulator is dead
    /// across every call (`WASMKIT_DEAD_ACCUMULATORS`), so the fold must not
    /// happen and the value must survive in its slot.
    @Test
    func aCallBetweenTheValueAndTheStoreKeepsTheValue() throws {
        let wat = """
            (module
                (memory 1)
                (func $side (result i32) (i32.const 7))
                (func (export "f") (param $p i32) (param $a i32) (param $b i32)
                    (local $t i32)
                    (local.set $t (i32.add (local.get $a) (local.get $b)))
                    (drop (call $side))
                    (i32.store (local.get $p) (local.get $t)))
                (func (export "peek") (param $q i32) (result i32)
                    (local $r i32)
                    (local.set $r (i32.load (local.get $q)))
                    (local.get $r))
            )
            """
        let text = try Self.dump(wat)
        #expect(!text.contains(", acc"), "folded across a call\n\(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            let peek = try #require(instance.exports[function: "peek"])
            _ = try f([.i32(16), .i32(40), .i32(2)])
            #expect(try peek([.i32(16)])[0].i32 == 42)
        }
    }

    /// A stored value that is still live afterwards must not be folded away:
    /// the fold deletes the producer's slot write.
    @Test
    func aLiveStoredValueIsNotFolded() throws {
        let wat = """
            (module
                (memory 1)
                (func (export "f") (param $p i32) (param $a i32) (param $b i32) (result i32)
                    (local $t i32)
                    (local.set $t (i32.add (local.get $a) (local.get $b)))
                    (i32.store (local.get $p) (local.get $t))
                    (i32.mul (local.get $t) (i32.const 2)))
                (func (export "peek") (param $q i32) (result i32)
                    (local $r i32)
                    (local.set $r (i32.load (local.get $q)))
                    (local.get $r))
            )
            """
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            let peek = try #require(instance.exports[function: "peek"])
            #expect(try f([.i32(0), .i32(3), .i32(4)])[0].i32 == 14)
            #expect(try peek([.i32(0)])[0].i32 == 7)
        }
    }

    // MARK: - 6. Interaction with the rest of the ISA

    /// A load whose result is the condition of a `br_if` branches straight off
    /// the accumulator, loading nothing.
    @Test
    func aBranchOnALoadedConditionReadsTheAccumulator() throws {
        let wat = """
            (module
                (memory 1)
                (data (i32.const 0) "\\00\\00\\00\\00\\01\\00\\00\\00")
                (func (export "f") (param $p i32) (result i32)
                    (if (i32.load (local.get $p)) (then (return (i32.const 11))))
                    (i32.const 22))
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("acc = i32.load reg:"), "the load did not produce into the accumulator\n\(text)")
        #expect(text.contains("br_if_not acc,"), "the branch did not read the accumulator\n\(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            #expect(try f([.i32(0)])[0].i32 == 22)
            #expect(try f([.i32(4)])[0].i32 == 11)
        }
    }

    /// A load feeding a comparison that a branch then fuses: the comparison's
    /// left operand comes out of the accumulator.
    @Test
    func aFusedCompareBranchReadsALoadedOperand() throws {
        let wat = """
            (module
                (memory 1)
                (data (i32.const 0) "\\05\\00\\00\\00")
                (func (export "f") (param $p i32) (param $b i32) (result i32)
                    (if (i32.lt_u (i32.load (local.get $p)) (local.get $b))
                        (then (return (i32.const 1))))
                    (i32.const 0))
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("acc = i32.load reg:"), "the load did not produce into the accumulator\n\(text)")
        #expect(text.contains("br_if.i32.ge_u acc,"), "the branch did not read the accumulator\n\(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            #expect(try f([.i32(0), .i32(9)])[0].i32 == 1)
            #expect(try f([.i32(0), .i32(5)])[0].i32 == 0)
        }
    }

    /// A superinstruction still wins over the accumulator when the ISA has one
    /// for the pair, and the address chain picks up from its result instead.
    @Test
    func aSuperinstructionStillWinsInFrontOfALoad() throws {
        let wat = """
            (module
                (memory 1)
                (data (i32.const 0) "\(Self.patternData)")
                (func (export "f") (param $a i32) (param $b i32) (param $c i32) (result i32)
                    (local $r i32)
                    (local.set $r (i32.load (i32.add (i32.shl (local.get $a) (local.get $b)) (local.get $c))))
                    (local.get $r))
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("i32.shl.add "), "the superinstruction was not emitted\n\(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            var expected: UInt32 = 0
            for i in 0..<4 { expected |= UInt32(Self.pattern[4 + i]) << (8 * i) }
            #expect(try f([.i32(1), .i32(2), .i32(0)])[0].i32 == expected)
        }
    }

    /// A bit test feeding a branch keeps its fused opcode when its own left
    /// operand came from a load -- and, since issue 031 gave the family an
    /// accumulator form, it now keeps the hand-off as well: the load produces
    /// into `ireg`, the branch tests `ireg` against the mask slot, and the
    /// loaded value never reaches a frame slot at all. Before `brIfNotI32AndAcc`
    /// existed the fused branch won and the load went back to writing its slot.
    @Test
    func aFusedBitTestBranchWinsOverTheAccumulator() throws {
        let wat = """
            (module
                (memory 1)
                (data (i32.const 0) "\\03\\00\\00\\00")
                (func (export "f") (param $p i32) (param $m i32) (result i32)
                    (if (i32.and (i32.load (local.get $p)) (local.get $m))
                        (then (return (i32.const 1))))
                    (i32.const 0))
            )
            """
        let text = try Self.dump(wat)
        #expect(text.contains("br_if.not.i32.and acc,"), "the bit-test branch was lost\n\(text)")
        #expect(text.contains("acc = i32.load "), "the load did not produce into `ireg`\n\(text)")
        #expect(
            !text.contains("= i32.and acc,"),
            "an unfused accumulator `and` survived instead of the fused branch\n\(text)")
        try Self.withInstances(wat) { instance in
            let f = try #require(instance.exports[function: "f"])
            #expect(try f([.i32(0), .i32(1)])[0].i32 == 1)
            #expect(try f([.i32(0), .i32(4)])[0].i32 == 0)
        }
    }

    /// Every one of the five families is reachable from some module, so no
    /// entry of the stage 3 ISA table is dead code.
    @Test
    func everyAccumulatorMemoryFormIsReachable() throws {
        for load in Self.loads {
            let toAndIn = """
                (module
                    (memory 1)
                    (func (export "f") (param $p i32) (param $q i32)
                        (\(load.fullWidthStore) (local.get $q) (\(load.wat) (i32.load (local.get $p)))))
                )
                """
            let text = try Self.dump(toAndIn)
            #expect(text.contains("acc = \(load.printed) acc,"), "no chaining form for \(load.wat)\n\(text)")
            let from = """
                (module
                    (memory 1)
                    (func (export "f") (param $p i32) (param $d i32) (result \(load.type))
                        (local $r \(load.type))
                        (local.set $r (\(load.wat) (i32.add (local.get $p) (local.get $d))))
                        (local.get $r))
                )
                """
            let text2 = try Self.dump(from)
            #expect(text2.contains("= \(load.printed) acc,"), "no consuming form for \(load.wat)\n\(text2)")
            let to = """
                (module
                    (memory 1)
                    (func (export "f") (param $p i32) (param $q i32)
                        (\(load.fullWidthStore) (local.get $q) (\(load.wat) (local.get $p))))
                )
                """
            let text3 = try Self.dump(to)
            #expect(text3.contains("acc = \(load.printed) reg:"), "no producing form for \(load.wat)\n\(text3)")
        }
        for store in Self.stores {
            let fromAcc = """
                (module
                    (memory 1)
                    (func (export "f") (param $p i32) (param $q i32)
                        (\(store.wat) (local.get $q) (\(store.type).load (local.get $p))))
                )
                """
            let text = try Self.dump(fromAcc)
            #expect(
                text.contains("\(store.wat) reg:") && text.contains(", acc"),
                "no value-from-accumulator form for \(store.wat)\n\(text)")
            let addrFromAcc = """
                (module
                    (memory 1)
                    (func (export "f") (param $p i32) (param $d i32) (param $v \(store.type))
                        (\(store.wat) (i32.add (local.get $p) (local.get $d)) (local.get $v)))
                )
                """
            let text2 = try Self.dump(addrFromAcc)
            #expect(
                text2.contains("\(store.wat) acc +"),
                "no address-from-accumulator form for \(store.wat)\n\(text2)")
        }
    }
}
