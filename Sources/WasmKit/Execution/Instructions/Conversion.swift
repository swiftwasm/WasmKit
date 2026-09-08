/// A trap raised by a trapping float-to-integer conversion (`i32.trunc_f32_s` and
/// friends).
///
/// Like ``MemoryAccessTrap`` this is *returned*, not thrown: a `throw` out of a handler
/// body is a `bl`, which forces a native frame, four callee-saved register copies and a
/// prologue/epilogue onto the handler's fast path. Instead the direct-threaded handler
/// returns the head slot of a trap pseudo-instruction as its "next instruction" and the
/// C trampoline tail-calls it; the token-threaded dispatcher raises it directly. See
/// `.track/issues/015` for the original of this shape and `.track/issues/043` for its
/// application here.
enum ConversionTrap {
    case invalidConversionToInteger
    case integerOverflow

    /// The head slot of the pseudo-instruction that raises this trap, for a
    /// direct-threaded handler to return as its "next instruction".
    @inline(__always)
    var directThreadedHeadSlot: CodeSlot {
        switch self {
        case .invalidConversionToInteger: return Instruction.invalidConversionTrapHeadSlot
        case .integerOverflow: return Instruction.integerOverflowTrapHeadSlot
        }
    }

    /// Raises this trap directly, for the token-threaded dispatcher.
    @inline(never)
    func raise() throws -> Never {
        switch self {
        case .invalidConversionToInteger: throw Trap(.invalidConversionToInteger)
        case .integerOverflow: throw Trap(.integerOverflow)
        }
    }
}

extension Execution {
    @inline(never) func throwInvalidConversionToInteger() throws -> Never {
        throw Trap(.invalidConversionToInteger)
    }
    @inline(never) func throwIntegerOverflow() throws -> Never {
        throw Trap(.integerOverflow)
    }

    /// Raises `Trap(.invalidConversionToInteger)`.
    ///
    /// A pseudo-instruction: the translator never emits it. The `trunc` handlers reach it
    /// by returning its head slot as the next instruction instead of throwing; see
    /// ``ConversionTrap``.
    mutating func invalidConversionTrap(sp: Sp) throws {
        try throwInvalidConversionToInteger()
    }

    /// Raises `Trap(.integerOverflow)`. A pseudo-instruction; see
    /// ``invalidConversionTrap(sp:)``.
    mutating func integerOverflowTrap(sp: Sp) throws {
        try throwIntegerOverflow()
    }
}
