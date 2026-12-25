#if (os(macOS) || os(iOS) || os(Linux) || os(Android)) && !$Embedded

    @preconcurrency import _CWasmKit
    import WasmParser

    #if os(macOS) || os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        import Darwin
    #elseif canImport(Musl)
        import Musl
    #elseif canImport(Glibc)
        import Glibc
    #elseif canImport(Android)
        import Android
    #endif

    struct MprotectLinearMemory {
        static func wasm32ReservationSize(offsetGuardSize: Int) -> Int {
            let pageSize = Int(getpagesize())
            let guardSize = max(0, offsetGuardSize)
            let alignedGuardSize = (guardSize + pageSize - 1) / pageSize * pageSize
            return (1 << 32) + alignedGuardSize
        }

        private var vm: SystemVirtualMemory
        private(set) var committedSize: Int
        /// The data segments that are written into the memory as it is accessed, if any.
        var lazyData: LazyDataImage?

        var baseAddress: UnsafeMutableRawPointer { vm.base }
        var reservationSize: Int { vm.reservationBytes }

        init(committedSize: Int, reservationSize: Int) throws {
            precondition(committedSize >= 0)
            precondition(reservationSize > 0)

            #if arch(x86_64) || arch(arm64)
                guard let vm = SystemVirtualMemory(reservationBytes: reservationSize, commitBytes: committedSize) else {
                    throw Trap(.initialMemorySizeExceedsLimit(byteSize: committedSize))
                }
                self.vm = vm
                self.committedSize = committedSize
            #else
                throw Trap(.initialMemorySizeExceedsLimit(byteSize: committedSize))
            #endif
        }

        mutating func grow(to newCommittedSize: Int) throws {
            precondition(newCommittedSize >= committedSize)
            guard newCommittedSize <= reservationSize else {
                throw Trap(.memoryOutOfBounds)
            }
            let delta = newCommittedSize - committedSize
            guard delta > 0 else { return }

            guard vm.commit(offset: committedSize, byteCount: delta) else {
                throw Trap(.memoryOutOfBounds)
            }
            committedSize = newCommittedSize
        }

        func makeBufferPointer() -> UnsafeBufferPointer<UInt8> {
            UnsafeBufferPointer(start: vm.base.assumingMemoryBound(to: UInt8.self), count: committedSize)
        }

        func deallocate() {
            // Before the range can be mapped again by something else.
            lazyData?.unregister()
            vm.deallocate()
        }
    }

    /// The active data segments of a module, written into a linear memory a
    /// chunk at a time when the chunk is first accessed. See `wasmkit_lazy_data_t`.
    final class LazyDataImage {
        /// The size of a chunk: `1 << chunkShift` bytes. A chunk costs a signal
        /// and a `mprotect` beyond the page faults that writing it takes anyway,
        /// about as much as four of those, so it is several pages.
        static let chunkShift = 16
        /// The smallest range that is initialized lazily, in bytes. Below it
        /// there is too little to save for the signals to pay.
        static let minimumByteCount = 1 << 20

        private let region: UnsafeMutablePointer<wasmkit_lazy_data_t>
        private let segments: UnsafeMutableBufferPointer<wasmkit_lazy_data_segment_t>
        private let present: UnsafeMutableBufferPointer<UInt64>
        /// What keeps the bytes that `segments` points at alive.
        private let source: [DataSegment]
        private var isRegistered: Bool

        /// Makes `start..<end` of the memory at `base`, a range of whole chunks,
        /// inaccessible and fills it with `segments` as it is accessed.
        ///
        /// - Parameter segments: sorted by offset, not overlapping, not empty, all within the range.
        /// - Returns: nil if the range cannot be handled that way. The memory is then unchanged.
        init?(
            base: UnsafeMutableRawPointer, start: Int, end: Int,
            segments: [(offset: Int, bytes: ByteSlice)], source: [DataSegment]
        ) {
            let chunkSize = 1 << Self.chunkShift
            precondition(start % chunkSize == 0 && end % chunkSize == 0 && start < end)
            guard chunkSize % Int(getpagesize()) == 0 else { return nil }
            let chunkCount = (end - start) >> Self.chunkShift
            self.segments = .allocate(capacity: segments.count)
            for (index, segment) in segments.enumerated() {
                let bytes = segment.bytes.withUnsafeBufferPointer { $0.baseAddress }
                self.segments.initializeElement(
                    at: index,
                    to: wasmkit_lazy_data_segment_t(offset: UInt64(segment.offset), length: UInt64(segment.bytes.count), bytes: bytes))
            }
            self.present = .allocate(capacity: (chunkCount + 63) / 64)
            self.present.initialize(repeating: 0)
            self.source = source
            self.region = .allocate(capacity: 1)
            self.region.initialize(
                to: wasmkit_lazy_data_t(
                    base: base.assumingMemoryBound(to: UInt8.self), start: UInt64(start), end: UInt64(end),
                    segments: UnsafePointer(self.segments.baseAddress.unsafelyUnwrapped), segment_count: segments.count,
                    present: self.present.baseAddress.unsafelyUnwrapped, absent_count: chunkCount,
                    chunk_shift: UInt32(Self.chunkShift)))
            self.isRegistered = wasmkit_lazy_data_register(region)
            if !isRegistered { return nil }
        }

        /// Writes the contents of every chunk that overlaps `count` bytes at
        /// `offset` and has none yet, so that what does not take the signal,
        /// the kernel in a system call, can access them.
        @inline(__always)
        func makePresent(offset: Int, count: Int) {
            // Read without the lock: once nothing is absent, nothing changes.
            guard region.pointee.absent_count > 0 else { return }
            guard wasmkit_lazy_data_materialize(region, UInt64(offset), UInt64(count)) else {
                fatalError("Failed to make a lazily initialized range of a memory accessible")
            }
        }

        func unregister() {
            guard isRegistered else { return }
            isRegistered = false
            wasmkit_lazy_data_unregister(region)
        }

        deinit {
            unregister()
            region.deallocate()
            segments.deallocate()
            present.deallocate()
        }
    }

#endif
