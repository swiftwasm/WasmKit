// Ahead-of-time compiled functions
//
// `wasmkit aot` turns the bodies of some (or all) functions of a module into Swift source that the
// application compiles and links like any other code, which is how a platform that forbids
// generating machine code at run time can still run hot guest code natively. It writes two files:
// the module with those bodies replaced by a trapping placeholder (the "stripped" module), and a
// Swift type conforming to `PrecompiledCode` that carries the native bodies.
//
// The native code is not tied to the module it was generated from. Each function is identified by
// its shape (see `FunctionShape.swift`), with the values a linker fills in read from a link table,
// so `parseWasm(bytes:features:precompiled:)` runs it for every function of whatever module it is
// given that has the shape of a precompiled one -- a later build of the same guest, or another
// guest linking the same libraries. Each function running native code has a region of the link
// table of its own, which the code receives as a parameter, so one precompiled body serves any
// number of identical functions. The stripped module, whose bodies cannot be recognised, lists
// the functions and their link-table values instead.
//
// At instantiation each precompiled function gets a two-instruction body, `callNative` followed by
// `_return`, instead of being translated for the interpreter. Every path the interpreter uses to
// call a function therefore reaches native code through an ordinary frame, and the native body
// reads its parameters from, and writes its results to, that frame's header (see `AOTFrame`).
// Precompiled functions call each other directly as Swift functions; anything else they call (an
// interpreted or host function, or a function of another instance) runs through `AOTContext`, which
// starts a nested interpreter activation on the same VM stack.

/// Native code for some of a module's functions, produced ahead of time by `wasmkit aot`.
///
/// Types conforming to this protocol are generated; pass one to
/// ``parseWasm(bytes:features:precompiled:)`` together with the stripped module generated with
/// it, or with any build of the module whose functions it should run where they are unchanged.
public protocol PrecompiledCode {
    /// Identifies the code, so that a stripped module is only loaded with the code generated
    /// together with it.
    static var identity: UInt64 { get }
    /// Whether the code charges fuel. Code generated without fuel accounting cannot run in an
    /// engine that meters fuel, and the other way around.
    static var chargesFuel: Bool { get }
    /// Whether the code leaves the bounds of its memory accesses to the guard pages of the
    /// engine's linear-memory reservation. Such code only runs in an engine that provides them;
    /// see ``AOTGuardedMemory``.
    static var requiresGuardedMemory: Bool { get }
    /// Whether the code reads the data addresses a linker fills in from the link table, so that
    /// it still runs where the data moved (see `FunctionShape.swift`).
    static var relocatesData: Bool { get }
    /// The native bodies, one per precompiled function.
    static var functions: [PrecompiledFunction] { get }
}

extension PrecompiledCode {
    /// Checking every access in software, which is what code generated without
    /// `--guarded-memory` does and what any engine can run.
    public static var requiresGuardedMemory: Bool { false }

    /// Reading data addresses from the link table, which is what code generated without
    /// `--fixed-data-addresses` does.
    public static var relocatesData: Bool { true }
}

/// What code generated with `--guarded-memory` needs of the engine it runs in.
///
/// Such code checks no memory access in software: a 32-bit address plus a static offset of at
/// most ``offsetLimit`` bytes always lands inside the engine's 4 GiB reservation, whose pages
/// beyond the memory are unmapped, so an out-of-bounds access faults and the trap guard turns
/// the fault into `memoryOutOfBounds`. An engine that lays its memory out otherwise -- because
/// the platform has no `mprotect`, because a sanitizer is on, or because token threading is
/// configured -- cannot run the code, and loading it there fails instead.
@_spi(AOT)
public enum AOTGuardedMemory {
    /// The largest `offset + size` of an access the generator leaves to the guard region. The
    /// engine reserves at least this much beyond the 4 GiB an `i32` address can reach.
    public static let offsetLimit: UInt64 = 64 * 1024

    /// The reservation guarded code needs beyond an `i32` address' reach.
    static var requiredReservation: Int { (1 << 32) + Int(offsetLimit) }
}

/// The native body of one precompiled function.
public struct PrecompiledFunction: Sendable {
    /// The function's index in the module it was generated from, which also names it among the
    /// others: generated code refers to precompiled functions by it.
    let index: UInt32
    /// The key of the function's shape; see `AOTFunctionShape`.
    let shape: UInt64
    /// The size in bytes of the body's instructions. A linker keeps it when it links a function
    /// again, since it writes what it fills in at a fixed width, so a body of another size is not
    /// worth computing the shape of.
    let size: Int
    /// What the code relies on about the values of its holes; see `Module.aotLinkage`.
    let linkage: UInt64
    /// How many holes the code reads.
    let holes: Int
    /// The functions it calls directly as Swift functions: pairs of a hole number and the
    /// `index` of the precompiled callee. It only runs where each of those holes designates a
    /// function running that callee. The link-table region of the function holds its holes'
    /// values, then the address of each such callee's region, in this order.
    let directCalls: [UInt32]
    let entry: AOTEntry

    @_spi(AOT)
    public init(
        index: UInt32, shape: UInt64, size: Int, linkage: UInt64, holes: Int, directCalls: [UInt32],
        entry: @escaping AOTEntry
    ) {
        self.index = index
        self.shape = shape
        self.size = size
        self.linkage = linkage
        self.holes = holes
        self.directCalls = directCalls
        self.entry = entry
    }
}

/// The entry point of a precompiled function, called by the `callNative` instruction.
///
/// It reads the parameters from the frame, runs the function and writes the results back.
@_spi(AOT)
public typealias AOTEntry = @Sendable (AOTContext, AOTFrame) throws -> Void

/// Pins the generated code to the runtime interface it was generated against: generated code
/// refers to the current case, so code generated for an older interface fails to compile rather
/// than misbehaving at run time.
@_spi(AOT)
public enum AOTABI {
    case v2
}

/// The precompiled functions a module runs, and the values of their link-table regions.
struct PrecompiledModuleCode: Sendable {
    struct Match: Sendable {
        /// The index of the function in the module.
        let function: UInt32
        let entry: AOTEntry
        /// The `PrecompiledFunction.index` of the code it runs.
        let nativeID: UInt32
        /// The values of its holes here.
        let holes: [AOTHole]
        /// The functions whose regions its region points to, in the order of the code's
        /// `directCalls`.
        let callees: [UInt32]
    }

    let matches: [Match]
    let chargesFuel: Bool
    let requiresGuardedMemory: Bool

    // Generic rather than taking `any PrecompiledCode.Type`: Embedded Swift has no existential
    // metatypes.
    init<Code: PrecompiledCode>(_ code: Code.Type, module: Module) throws(WasmKitError) {
        chargesFuel = code.chargesFuel
        requiresGuardedMemory = code.requiresGuardedMemory
        let descriptors = code.functions
        var listing: StrippedModuleListing?
        if let marker = module.customSections.first(where: { $0.name == aotMarkerSectionName }) {
            // A stripped module: its bodies are placeholders, and the marker says which
            // precompiled function each one is.
            listing = try StrippedModuleListing(marker.bytes)
            guard listing?.identity == code.identity else {
                throw WasmKitError("the module was stripped by `wasmkit aot` for other precompiled code than \(code)")
            }
        }
        let assigned = try Self.assign(
            descriptors, in: module, listing: listing, relocatesData: code.relocatesData,
            guardsMemory: code.requiresGuardedMemory)
        matches = assigned.map { function, index, holes in
            let descriptor = descriptors[index]
            let calls = descriptor.directCalls
            let callees = stride(from: 0, to: calls.count - 1, by: 2).map {
                UInt32(truncatingIfNeeded: holes[Int(calls[$0])].value)
            }
            return Match(
                function: function, entry: descriptor.entry, nativeID: descriptor.index, holes: holes,
                callees: callees)
        }
    }

    /// Partitions `descriptors` into classes of interchangeable code: the same shape and
    /// linkage, and direct calls through the same holes to interchangeable code.
    ///
    /// Swift code is full of identical small functions, each compiled on its own. A function may
    /// run any of them, and one calling it directly only needs it to run one equivalent to the
    /// callee its code calls, not that very one.
    static func equivalenceClasses(_ descriptors: [PrecompiledFunction], byIndex: [UInt32: Int]) -> [Int] {
        func renumber<Key: Hashable>(_ keys: [Key]) -> [Int] {
            var numbers: [Key: Int] = [:]
            return keys.map { key in
                if let number = numbers[key] { return number }
                numbers[key] = numbers.count
                return numbers.count - 1
            }
        }
        var classes = renumber(descriptors.map { [$0.shape, $0.linkage, UInt64($0.holes)] })
        while true {
            let refined = renumber(
                descriptors.enumerated().map { i, descriptor in
                    var key = [classes[i]]
                    let calls = descriptor.directCalls
                    for pair in stride(from: 0, to: calls.count - 1, by: 2) {
                        key += [Int(calls[pair]), byIndex[calls[pair + 1]].map { classes[$0] } ?? -1]
                    }
                    return key
                })
            // Refinement only ever splits classes, so an unchanged count means nothing moved.
            if Set(refined).count == Set(classes).count { return refined }
            classes = refined
        }
    }

    /// Which precompiled function, of `descriptors`, each function of `module` runs, with the
    /// values of its holes: from `listing` for a stripped module, by shape otherwise.
    static func assign(
        _ descriptors: [PrecompiledFunction], in module: Module, listing: StrippedModuleListing?,
        relocatesData: Bool, guardsMemory: Bool
    ) throws(WasmKitError) -> [(function: UInt32, descriptor: Int, holes: [AOTHole])] {
            var byIndex: [UInt32: Int] = [:]
            for (i, descriptor) in descriptors.enumerated() { byIndex[descriptor.index] = i }
            let classes = equivalenceClasses(descriptors, byIndex: byIndex)
            /// The class of the code a direct call expects, from its `PrecompiledFunction.index`.
            func expectedClass(_ index: UInt32) -> Int { byIndex[index].map { classes[$0] } ?? -1 }

            // The precompiled functions each function of the module could run, with its hole values.
            var candidates: [UInt32: [Int]] = [:]
            var holes: [UInt32: [AOTHole]] = [:]
            func admits(_ descriptor: Int, _ functionHoles: [AOTHole]) -> Bool {
                let expected = descriptors[descriptor]
                return functionHoles.count == expected.holes
                    && module.aotLinkage(of: functionHoles, guardsMemory: guardsMemory) == expected.linkage
            }
            if let listing {
                // A stripped module: its bodies are placeholders, and the marker says which
                // precompiled function each one is.
                for (function, functionHoles) in listing.functions {
                    guard let descriptor = byIndex[function], admits(descriptor, functionHoles) else {
                        throw WasmKitError("the stripped module does not match its precompiled code")
                    }
                    candidates[function] = [descriptor]
                    holes[function] = functionHoles
                }
            } else {
                var byShape: [UInt64: [Int]] = [:]
                for (i, descriptor) in descriptors.enumerated() { byShape[descriptor.shape, default: []].append(i) }
                let sizes = Set(descriptors.map(\.size))
                let memoryKind = module.aotMemoryKind
                let importCount = UInt32(module.moduleImports.numberOfFunctions)
                for (offset, function) in module.functions.enumerated() where sizes.contains(function.code.expression.count) {
                    // A body that does not parse is left to the translator to reject.
                    guard
                        let shape = try? Module.aotShape(
                            of: function.code, type: function.type, memoryKind: memoryKind,
                            relocatesData: relocatesData),
                        let sameShape = byShape[shape.key]
                    else { continue }
                    let admitted = sameShape.filter { admits($0, shape.holes) }
                    if admitted.isEmpty { continue }
                    candidates[importCount + UInt32(offset)] = admitted
                    holes[importCount + UInt32(offset)] = shape.holes
                }
            }

            // A direct call runs the callee's native code whatever the callee is here, so a function
            // can only run code whose direct callees are what its call holes designate. First drop
            // the candidates for which that cannot hold whatever else runs what.
            func callee(of function: UInt32, _ hole: UInt32) -> UInt32 {
                UInt32(truncatingIfNeeded: holes[function]![Int(hole)].value)
            }
            while true {
                var changed = false
                for (function, list) in candidates {
                    let viable = list.filter { descriptor in
                        let calls = descriptors[descriptor].directCalls
                        return stride(from: 0, to: calls.count - 1, by: 2).allSatisfy { pair in
                            let target = candidates[callee(of: function, calls[pair])] ?? []
                            return target.contains { classes[$0] == expectedClass(calls[pair + 1]) }
                        }
                    }
                    if viable.count != list.count {
                        candidates[function] = viable.isEmpty ? nil : viable
                        changed = true
                    }
                }
                if !changed { break }
            }

            // Then give each function its first remaining candidate. Any number of functions can run
        // the same code, each with its own link-table region, so the only thing that can make a
        // choice wrong is a direct call: where a callee ended up running code that is not
        // equivalent to what a direct call expects, the caller gives that candidate up and tries
        // the next, until nothing changes.
        var assigned: [UInt32: Int] = [:]
        var refused: Set<[Int]> = []
        let order = candidates.keys.sorted()
        while true {
            for function in order where assigned[function] == nil {
                if let chosen = candidates[function]!.first(where: { !refused.contains([Int(function), $0]) }) {
                    assigned[function] = chosen
                }
            }
            var dropped: [UInt32] = []
            for (function, descriptor) in assigned {
                let calls = descriptors[descriptor].directCalls
                for pair in stride(from: 0, to: calls.count - 1, by: 2) {
                    let target = assigned[callee(of: function, calls[pair])].map { classes[$0] }
                    if target != expectedClass(calls[pair + 1]) {
                        dropped.append(function)
                        break
                    }
                }
            }
            if dropped.isEmpty { break }
            if listing != nil {
                // The placeholder bodies of a stripped module cannot run.
                throw WasmKitError("the stripped module does not match its precompiled code")
            }
            for function in dropped {
                refused.insert([Int(function), assigned.removeValue(forKey: function)!])
            }
        }
        return assigned.sorted { $0.key < $1.key }.map { ($0.key, $0.value, holes[$0.key]!) }
    }
}

extension Module {
    /// The functions that run precompiled native code, by their index (imports included).
    @_spi(AOT)
    public var precompiledFunctions: [UInt32] {
        precompiled?.matches.map(\.function) ?? []
    }

    /// Which of `functions` each function of this module would run, as
    /// `parseWasm(bytes:features:precompiled:)` decides for code with these functions: the index
    /// of the function here, and the `PrecompiledFunction.index` it runs. For the generator, which
    /// reports how much of its code other modules can use.
    @_spi(AOT)
    public func aotMatches(
        _ functions: [PrecompiledFunction], relocatesData: Bool, guardsMemory: Bool
    ) -> [(function: UInt32, precompiled: UInt32)] {
        let assigned =
            (try? PrecompiledModuleCode.assign(
                functions, in: self, listing: nil, relocatesData: relocatesData, guardsMemory: guardsMemory)) ?? []
        return assigned.map { ($0.function, functions[$0.descriptor].index) }
    }
}

/// What the `wasmkit.aot` section of a stripped module says: the identity of its precompiled
/// code, and for each function whose body was replaced, its hole values.
///
/// Layout: a format version (2), the identity as 8 little-endian bytes, the number of functions,
/// then for each its index, its number of holes, and each hole as a kind byte and a value; counts,
/// indices and values are unsigned LEB128.
@_spi(AOT)
public struct StrippedModuleListing {
    public static let version: UInt8 = 2

    public var identity: UInt64
    public var functions: [(index: UInt32, holes: [AOTHole])]

    public init(identity: UInt64, functions: [(index: UInt32, holes: [AOTHole])]) {
        self.identity = identity
        self.functions = functions
    }

    init(_ bytes: ArraySlice<UInt8>) throws(WasmKitError) {
        var reader = ListingReader(bytes: bytes)
        guard try reader.byte() == Self.version else {
            throw WasmKitError("the module was stripped by a different version of `wasmkit aot`; generate it again")
        }
        var identity: UInt64 = 0
        for i in 0..<8 { identity |= UInt64(try reader.byte()) << (8 * UInt64(i)) }
        self.identity = identity
        functions = []
        for _ in 0..<(try reader.leb()) {
            let index = UInt32(truncatingIfNeeded: try reader.leb())
            var holes: [AOTHole] = []
            for _ in 0..<(try reader.leb()) {
                guard let kind = AOTHole.Kind(rawValue: try reader.byte()) else {
                    throw WasmKitError("malformed wasmkit.aot section")
                }
                holes.append(AOTHole(kind: kind, value: try reader.leb()))
            }
            functions.append((index, holes))
        }
    }

    /// The section's payload.
    public var bytes: [UInt8] {
        var bytes = [Self.version]
        for i in 0..<8 { bytes.append(UInt8(truncatingIfNeeded: identity >> (8 * UInt64(i)))) }
        func leb(_ value: UInt64) {
            var value = value
            repeat {
                var b = UInt8(value & 0x7f)
                value >>= 7
                if value != 0 { b |= 0x80 }
                bytes.append(b)
            } while value != 0
        }
        leb(UInt64(functions.count))
        for (index, holes) in functions {
            leb(UInt64(index))
            leb(UInt64(holes.count))
            for hole in holes {
                bytes.append(hole.kind.rawValue)
                leb(hole.value)
            }
        }
        return bytes
    }
}

private struct ListingReader {
    let bytes: ArraySlice<UInt8>
    var index: Int

    init(bytes: ArraySlice<UInt8>) {
        self.bytes = bytes
        self.index = bytes.startIndex
    }

    mutating func byte() throws(WasmKitError) -> UInt8 {
        guard index < bytes.endIndex else { throw WasmKitError("malformed wasmkit.aot section") }
        defer { index += 1 }
        return bytes[index]
    }

    mutating func leb() throws(WasmKitError) -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            let b = try byte()
            guard shift < 64 else { throw WasmKitError("malformed wasmkit.aot section") }
            result |= UInt64(b & 0x7f) << shift
            if b & 0x80 == 0 { return result }
            shift += 7
        }
    }
}

/// The name of the custom section `wasmkit aot` adds to a stripped module.
let aotMarkerSectionName = "wasmkit.aot"

/// Hashes a module's bytes; the AOT spec tests key their generated code by it.
@_spi(AOT)
public func wasmKitAOTModuleHash(_ bytes: UnsafeRawBufferPointer) -> UInt64 {
    // FNV-1a's offset basis and prime, applied to whole 64-bit words for speed, then to the tail
    // bytes, then to the length so that trailing zero bytes still change the hash.
    let prime: UInt64 = 0x0000_0100_0000_01b3
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    let wordCount = bytes.count / 8
    for i in 0..<wordCount {
        let word = bytes.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self)
        hash = (hash ^ UInt64(littleEndian: word)) &* prime
    }
    for i in (wordCount * 8)..<bytes.count {
        hash = (hash ^ UInt64(bytes[i])) &* prime
    }
    hash = (hash ^ UInt64(bytes.count)) &* prime
    return hash
}
