import _CWasmKit

/// Storage allocation that reports failure instead of aborting the process.
///
/// Swift's `UnsafeMutableRawPointer.allocate` and `Array(repeating:count:)`
/// both reach `swift_slowAlloc`, which crashes the process when the allocator
/// returns null; the standard library has no failable form. A module chooses
/// its own memory and table sizes, so `(module (table 0xffffffff funcref))`
/// could take an embedder down with an allocation failure it had no way to
/// catch.
///
/// These go through the C allocator, which every target this package supports
/// provides. There is deliberately no fallback path: a fallback would be the
/// aborting allocation this type exists to avoid, on whichever platform the
/// conditions failed to name -- which is exactly what happened on Windows.
enum FailableAllocation {
    /// Allocates zero-filled storage, or returns `nil` if the host cannot.
    ///
    /// The storage is not written, so a large allocation costs no physical
    /// memory until it is used.
    static func allocateZeroed(byteCount: Int) -> UnsafeMutableRawPointer? {
        // Request at least one byte, so the result is always a pointer that
        // ``deallocate(_:)`` can release.
        wasmkit_calloc(max(byteCount, 1), 1)
    }

    /// Releases storage from ``allocateZeroed(byteCount:)``.
    static func deallocate(_ pointer: UnsafeMutableRawPointer?) {
        wasmkit_free(pointer)
    }
}
