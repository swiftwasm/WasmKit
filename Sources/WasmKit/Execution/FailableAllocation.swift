#if os(macOS) || os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
    import Darwin
#elseif canImport(Musl)
    import Musl
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Android)
    import Android
#endif

/// Storage allocation that reports failure instead of aborting the process.
///
/// `UnsafeMutableBufferPointer.allocate` and `Array(repeating:count:)` trap when
/// the host cannot satisfy the request, and both are reached with a size the
/// *guest* chooses -- a module may declare any memory or table size the
/// validator permits. Without a failable path, `(module (table 0xffffffff funcref))`
/// takes the host process down, which is not something an embedder can catch.
enum FailableAllocation {
    /// Allocates zero-initialized storage, or returns `nil` if the host cannot.
    static func allocateZeroed(byteCount: Int) -> UnsafeMutableRawPointer? {
        // Always request at least one byte, so the result is a pointer that
        // ``deallocate(_:)`` can release even for an empty memory.
        let byteCount = max(byteCount, 1)
        #if canImport(Darwin) || canImport(Musl) || canImport(Glibc) || canImport(Android)
            return calloc(byteCount, 1)
        #else
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: MemoryLayout<UInt64>.alignment)
            buffer.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)
            return buffer
        #endif
    }
}

extension FailableAllocation {
    /// Releases storage obtained from ``allocateZeroed(byteCount:)``.
    static func deallocate(_ pointer: UnsafeMutableRawPointer?) {
        guard let pointer else { return }
        #if canImport(Darwin) || canImport(Musl) || canImport(Glibc) || canImport(Android)
            free(pointer)
        #else
            pointer.deallocate()
        #endif
    }
}
