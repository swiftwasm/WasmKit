/// A contiguous run of bytes of a WebAssembly binary: the bytes of a function
/// body, a data segment or a custom section, or a whole module.
///
/// Like `ArraySlice`, a slice shares its storage with the bytes it was cut from,
/// and its indices are those of that storage: the expression of a function
/// parsed from a whole module starts at its offset in the module.
///
/// The storage is either an array or memory handed over by the caller of
/// ``init(takingOwnershipOf:deallocate:)``, such as a mapped file. An `ArraySlice`
/// could only refer to the former.
@usableFromInline
package struct ByteSlice: @unchecked Sendable {
    /// `nil` for a slice of no bytes made without any storage, such as `[]`.
    @usableFromInline let storage: ByteStorage?
    /// The address of the byte at index 0, which need not be in the slice.
    @usableFromInline let base: UnsafePointer<UInt8>?
    @usableFromInline package let startIndex: Int
    @usableFromInline package let endIndex: Int

    @inlinable
    init(storage: ByteStorage?, base: UnsafePointer<UInt8>?, startIndex: Int, endIndex: Int) {
        self.storage = storage
        self.base = base
        self.startIndex = startIndex
        self.endIndex = endIndex
    }

    /// Creates an empty slice.
    @inlinable
    package init() {
        self.init(storage: nil, base: nil, startIndex: 0, endIndex: 0)
    }

    /// Creates a slice of the bytes of an array, with the indices of the array.
    @usableFromInline
    package init(_ bytes: ArraySlice<UInt8>) {
        guard !bytes.isEmpty else {
            self.init(storage: nil, base: nil, startIndex: bytes.startIndex, endIndex: bytes.endIndex)
            return
        }
        let storage = ByteStorage(array: bytes)
        self.init(storage: storage, base: storage.base, startIndex: bytes.startIndex, endIndex: bytes.endIndex)
    }

    /// Creates a slice of the bytes of an array, indexed from zero.
    package init(_ bytes: [UInt8]) {
        self.init(bytes[...])
    }

    /// Creates a slice of all bytes of `memory`, indexed from zero. Calls
    /// `deallocate` with `memory` once no slice of it is left.
    package init(takingOwnershipOf memory: UnsafeRawBufferPointer, deallocate: @escaping @Sendable (UnsafeRawBufferPointer) -> Void) {
        let storage = ByteStorage(memory: memory, deallocate: deallocate)
        self.init(storage: storage, base: storage.base, startIndex: 0, endIndex: memory.count)
    }

    /// Calls `body` with the bytes of the slice.
    @inlinable
    package func withUnsafeBufferPointer<R, E: Error>(_ body: (UnsafeBufferPointer<UInt8>) throws(E) -> R) throws(E) -> R {
        let bytes = UnsafeBufferPointer(start: base.map { $0 + startIndex }, count: count)
        return try withExtendedLifetime(storage) { () throws(E) -> R in try body(bytes) }
    }

    /// Calls `body` with the bytes of the slice.
    @inlinable
    package func withUnsafeBytes<R, E: Error>(_ body: (UnsafeRawBufferPointer) throws(E) -> R) throws(E) -> R {
        let bytes = UnsafeRawBufferPointer(start: base.map { $0 + startIndex }, count: count)
        return try withExtendedLifetime(storage) { () throws(E) -> R in try body(bytes) }
    }
}

extension ByteSlice: RandomAccessCollection {
    @usableFromInline package typealias Index = Int
    @usableFromInline package typealias Indices = Range<Int>
    @usableFromInline package typealias SubSequence = ByteSlice

    @inlinable package var count: Int { endIndex - startIndex }
    @inlinable package var isEmpty: Bool { endIndex == startIndex }
    @inlinable package var indices: Range<Int> { startIndex..<endIndex }
    @inlinable package func index(after i: Int) -> Int { i + 1 }
    @inlinable package func index(before i: Int) -> Int { i - 1 }

    @inlinable
    package subscript(position: Int) -> UInt8 {
        precondition(position >= startIndex && position < endIndex, "ByteSlice index out of range")
        return base.unsafelyUnwrapped[position]
    }

    @inlinable
    package subscript(bounds: Range<Int>) -> ByteSlice {
        precondition(bounds.lowerBound >= startIndex && bounds.upperBound <= endIndex, "ByteSlice range out of range")
        return ByteSlice(storage: storage, base: base, startIndex: bounds.lowerBound, endIndex: bounds.upperBound)
    }

    /// Iterates over the bytes of a slice.
    @usableFromInline
    package struct Iterator: IteratorProtocol {
        @usableFromInline let slice: ByteSlice
        @usableFromInline var position: Int

        @inlinable
        init(slice: ByteSlice, position: Int) {
            self.slice = slice
            self.position = position
        }

        @inlinable
        package mutating func next() -> UInt8? {
            guard position < slice.endIndex else { return nil }
            defer { position += 1 }
            return slice.base.unsafelyUnwrapped[position]
        }
    }

    @inlinable
    package func makeIterator() -> Iterator {
        Iterator(slice: self, position: startIndex)
    }

    /// Copies the bytes at once, for `Array.append(contentsOf:)` and `Array.init(_:)`.
    @inlinable
    package func _copyContents(initializing buffer: UnsafeMutableBufferPointer<UInt8>) -> (Iterator, Int) {
        let copied = Swift.min(count, buffer.count)
        if copied > 0 {
            buffer.baseAddress.unsafelyUnwrapped.initialize(from: base.unsafelyUnwrapped + startIndex, count: copied)
        }
        return (Iterator(slice: self, position: startIndex + copied), copied)
    }

    @inlinable
    package func withContiguousStorageIfAvailable<R>(_ body: (UnsafeBufferPointer<UInt8>) throws -> R) rethrows -> R? {
        let bytes = UnsafeBufferPointer(start: base.map { $0 + startIndex }, count: count)
        return try withExtendedLifetime(storage) { try body(bytes) }
    }
}

extension ByteSlice: Equatable {
    @usableFromInline package static func == (lhs: ByteSlice, rhs: ByteSlice) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return lhs.withUnsafeBytes { lhs in rhs.withUnsafeBytes { rhs in lhs.elementsEqual(rhs) } }
    }
}

/// The bytes a `ByteSlice` refers to, kept alive while any slice of them is.
@usableFromInline
final class ByteStorage: Sendable {
    private enum Owner: Sendable {
        case array(ArraySlice<UInt8>)
        case memory(count: Int, deallocate: @Sendable (UnsafeRawBufferPointer) -> Void)
    }

    /// The address of the byte at index 0.
    nonisolated(unsafe) let base: UnsafePointer<UInt8>?
    private let owner: Owner

    init(array: ArraySlice<UInt8>) {
        // The elements of an array of bytes are always in its own contiguous
        // buffer, which stays where it is while this storage holds the array
        // and never changes it.
        self.base = array.withUnsafeBufferPointer { $0.baseAddress.map { $0 - array.startIndex } }
        self.owner = .array(array)
    }

    init(memory: UnsafeRawBufferPointer, deallocate: @escaping @Sendable (UnsafeRawBufferPointer) -> Void) {
        self.base = memory.bindMemory(to: UInt8.self).baseAddress
        self.owner = .memory(count: memory.count, deallocate: deallocate)
    }

    deinit {
        if case .memory(let count, let deallocate) = owner {
            deallocate(UnsafeRawBufferPointer(start: base, count: count))
        }
    }
}
