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
// given that has the shape of a precompiled one -- a later build of the same guest, above all,
// whose libraries did not change. The stripped module, whose bodies cannot be recognised, lists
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
    /// The slots of the link table holding the values of its holes, in their order.
    let links: Range<Int>
    /// The functions it calls directly as Swift functions: pairs of a hole number and the
    /// `index` of the precompiled callee. It only runs where each of those holes designates a
    /// function running that callee.
    let directCalls: [UInt32]
    let entry: AOTEntry

    @_spi(AOT)
    public init(
        index: UInt32, shape: UInt64, size: Int, linkage: UInt64, links: Range<Int>, directCalls: [UInt32],
        entry: @escaping AOTEntry
    ) {
        self.index = index
        self.shape = shape
        self.size = size
        self.linkage = linkage
        self.links = links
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

/// The precompiled functions a module runs, and the values of their link tables.
struct PrecompiledModuleCode: Sendable {
    struct Match: Sendable {
        /// The index of the function in the module.
        let function: UInt32
        let entry: AOTEntry
        /// The `PrecompiledFunction.index` of the code it runs.
        let nativeID: UInt32
    }

    let matches: [Match]
    /// The link table's values; a slot in `globalSlots` holds a global index here and the
    /// address of that global's storage in an instance.
    let links: [UInt64]
    let globalSlots: [Int]
    let chargesFuel: Bool
    let requiresGuardedMemory: Bool

    // Generic rather than taking `any PrecompiledCode.Type`: Embedded Swift has no existential
    // metatypes.
    init<Code: PrecompiledCode>(_ code: Code.Type, module: Module) throws(WasmKitError) {
        chargesFuel = code.chargesFuel
        requiresGuardedMemory = code.requiresGuardedMemory
        let descriptors = code.functions
        var byIndex: [UInt32: Int] = [:]
        for (i, descriptor) in descriptors.enumerated() { byIndex[descriptor.index] = i }

        // The precompiled functions each function of the module could run, with its hole values.
        var candidates: [UInt32: [Int]] = [:]
        var holes: [UInt32: [AOTHole]] = [:]
        func admits(_ descriptor: Int, _ functionHoles: [AOTHole]) -> Bool {
            let expected = descriptors[descriptor]
            return functionHoles.count == expected.links.count
                && module.aotLinkage(of: functionHoles, guardsMemory: code.requiresGuardedMemory) == expected.linkage
        }
        let marker = module.customSections.first { $0.name == aotMarkerSectionName }
        if let marker {
            // A stripped module: its bodies are placeholders, and the marker says which
            // precompiled function each one is.
            let listing = try StrippedModuleListing(marker.bytes)
            guard listing.identity == code.identity else {
                throw WasmKitError("the module was stripped by `wasmkit aot` for other precompiled code than \(code)")
            }
            for (function, functionHoles) in listing.functions {
                guard let descriptor = byIndex[function], admits(descriptor, functionHoles) else {
                    throw WasmKitError("the stripped module does not match its precompiled code \(code)")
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
                        relocatesData: code.relocatesData),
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
                        return target.contains { descriptors[$0].index == calls[pair + 1] }
                    }
                }
                if viable.count != list.count {
                    candidates[function] = viable.isEmpty ? nil : viable
                    changed = true
                }
            }
            if !changed { break }
        }

        // Then give each function the first candidate still free, in order: a linker keeps the
        // order of the functions it links, so identical bodies tend to pair up with the baseline's
        // in the same order. When none is free, functions whose holes are equal can share code,
        // since their link-table values are the same. Where a callee ended up running other code than a direct call
        // expects, the caller gives its code up and tries another, until nothing changes.
        var assigned: [UInt32: Int] = [:]
        var owners: [Int: [UInt32]] = [:]
        var refused: Set<[Int]> = []
        let order = candidates.keys.sorted()
        while true {
            for function in order where assigned[function] == nil {
                let open = candidates[function]!.filter { !refused.contains([Int(function), $0]) }
                // A free candidate first: sharing one that is taken would leave the free one,
                // which a direct call may be expecting this function to run, unused.
                let chosen =
                    open.first { owners[$0] == nil }
                    ?? open.first { holes[owners[$0]![0]]! == holes[function]! }
                if let chosen {
                    assigned[function] = chosen
                    owners[chosen, default: []].append(function)
                }
            }
            var dropped: [UInt32] = []
            for (function, descriptor) in assigned {
                let calls = descriptors[descriptor].directCalls
                for pair in stride(from: 0, to: calls.count - 1, by: 2) {
                    let target = assigned[callee(of: function, calls[pair])].map { descriptors[$0].index }
                    if target != calls[pair + 1] {
                        dropped.append(function)
                        break
                    }
                }
            }
            if dropped.isEmpty { break }
            if marker != nil {
                // The placeholder bodies of a stripped module cannot run.
                throw WasmKitError("the stripped module does not match its precompiled code \(code)")
            }
            for function in dropped {
                let descriptor = assigned.removeValue(forKey: function)!
                refused.insert([Int(function), descriptor])
                owners[descriptor]!.removeAll { $0 == function }
                if owners[descriptor]!.isEmpty { owners[descriptor] = nil }
            }
        }
        var links = [UInt64](repeating: 0, count: descriptors.map(\.links.upperBound).max() ?? 0)
        var globalSlots: Set<Int> = []
        var matches: [Match] = []
        for (function, index) in assigned.sorted(by: { $0.key < $1.key }) {
            let descriptor = descriptors[index]
            for (number, hole) in holes[function]!.enumerated() {
                let slot = descriptor.links.lowerBound + number
                links[slot] = hole.value
                if hole.kind == .global { globalSlots.insert(slot) }
            }
            matches.append(Match(function: function, entry: descriptor.entry, nativeID: descriptor.index))
        }
        self.matches = matches
        self.links = links
        self.globalSlots = globalSlots.sorted()
    }
}

extension Module {
    /// The functions that run precompiled native code, by their index (imports included).
    @_spi(AOT)
    public var precompiledFunctions: [UInt32] {
        precompiled?.matches.map(\.function) ?? []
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
