import WasmTypes

extension GuestPointee {
    static func readFromGuest<M: GuestMemory>(_ pointer: inout UnsafeGuestRawPointer, in memory: M) -> Self? {
        pointer = pointer.alignedUp(toMultipleOf: Self.alignInGuest)
        let value = readFromGuest(pointer, in: memory)
        pointer = pointer.advanced(by: sizeInGuest)
        return value
    }

    static func writeToGuest<M: GuestMemory>(at pointer: inout UnsafeGuestRawPointer, in memory: M, value: Self) -> Bool {
        pointer = pointer.alignedUp(toMultipleOf: Self.alignInGuest)
        let written = writeToGuest(at: pointer, in: memory, value: value)
        pointer = pointer.advanced(by: sizeInGuest)
        return written
    }
}

extension Optional {
    /// The wrapped value, or `EFAULT` if a guest access came back out of bounds.
    ///
    /// Most calls fail the same way when a range is bad, but this is a choice made at each
    /// access: a call that can do something else (a short transfer, say) matches on the
    /// optional instead.
    func orEFAULT() throws -> Wrapped {
        guard let value = self else { throw WASIAbi.Errno.EFAULT }
        return value
    }
}

extension Bool {
    /// Throws `EFAULT` if a guest write came back out of bounds.
    func orEFAULT() throws {
        guard self else { throw WASIAbi.Errno.EFAULT }
    }
}

extension UnsafeGuestRawPointer {
    /// Throws `EFAULT` unless the `count` bytes at this pointer lie inside `memory`.
    ///
    /// This is for a call that must have no effect when a result pointer is bad. An access
    /// still reports its own failure, so skipping this cannot stop the host process.
    func checkBounds<M: GuestMemory>(count: UInt64, in memory: M) throws {
        guard isAccessible(count: Int(clamping: count), in: memory) else { throw WASIAbi.Errno.EFAULT }
    }
}

extension UnsafeGuestPointer {
    /// Throws `EFAULT` unless the pointee lies inside `memory`.
    func checkBounds<M: GuestMemory>(in memory: M) throws {
        guard isAccessible(in: memory) else { throw WASIAbi.Errno.EFAULT }
    }
}

extension UnsafeGuestBufferPointer {
    /// Throws `EFAULT` unless every element of the buffer lies inside `memory`.
    func checkBounds<M: GuestMemory>(in memory: M) throws {
        guard isAccessible(in: memory) else { throw WASIAbi.Errno.EFAULT }
    }
}
