// Ahead-of-time compiled functions
//
// `wasmkit aot` turns the bodies of some (or all) functions of a module into Swift source that the
// application compiles and links like any other code, which is how a platform that forbids
// generating machine code at run time can still run hot guest code natively. It writes two files:
// the module with those bodies replaced by a trapping placeholder (the "stripped" module), and a
// Swift type conforming to `PrecompiledCode` that carries the native bodies. The two are paired by
// a hash of the stripped bytes, checked by `parseWasm(bytes:features:precompiled:)`.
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
/// ``parseWasm(bytes:features:precompiled:)`` together with the stripped module it was
/// generated from.
public protocol PrecompiledCode {
    /// The hash of the exact stripped module bytes the code was generated from.
    static var moduleHash: UInt64 { get }
    /// Whether the code charges fuel. Code generated without fuel accounting cannot run in an
    /// engine that meters fuel, and the other way around.
    static var chargesFuel: Bool { get }
    /// Whether the code leaves the bounds of its memory accesses to the guard pages of the
    /// engine's linear-memory reservation. Such code only runs in an engine that provides them;
    /// see ``AOTGuardedMemory``.
    static var requiresGuardedMemory: Bool { get }
    /// The native bodies, one per precompiled function.
    static var functions: [PrecompiledFunction] { get }
}

extension PrecompiledCode {
    /// Checking every access in software, which is what code generated without
    /// `--guarded-memory` does and what any engine can run.
    public static var requiresGuardedMemory: Bool { false }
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
    let index: UInt32
    let entry: AOTEntry

    /// Creates the native body of the function at `index` in the module's function index space
    /// (imported functions included).
    @_spi(AOT)
    public init(index: UInt32, entry: @escaping AOTEntry) {
        self.index = index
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
    case v1
}

/// The precompiled bodies of a module, keyed by function index.
struct PrecompiledModuleCode: Sendable {
    let entries: [UInt32: AOTEntry]
    let chargesFuel: Bool
    let requiresGuardedMemory: Bool

    // Generic rather than taking `any PrecompiledCode.Type`: Embedded Swift has no existential
    // metatypes.
    init<Code: PrecompiledCode>(_ code: Code.Type) {
        var entries: [UInt32: AOTEntry] = [:]
        for function in code.functions {
            entries[function.index] = function.entry
        }
        self.entries = entries
        self.chargesFuel = code.chargesFuel
        self.requiresGuardedMemory = code.requiresGuardedMemory
    }
}

/// The name of the custom section `wasmkit aot` adds to a stripped module.
let aotMarkerSectionName = "wasmkit.aot"

/// Hashes the bytes of a stripped module.
///
/// Not cryptographic: the hash catches a precompiled type paired with a module it was not
/// generated from, which would otherwise make the native code misread the instance.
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
