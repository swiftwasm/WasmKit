#if FileSystem
    #if canImport(Darwin)
        import Darwin
    #elseif canImport(Glibc)
        import Glibc
    #elseif canImport(Musl)
        import Musl
    #elseif canImport(Android)
        import Android
    #endif
#endif

/// A contiguous run of bytes of a WebAssembly binary: the bytes of a function
/// body, a data segment or a custom section, or a whole module.
///
/// Like `ArraySlice`, a slice shares its storage with the bytes it was cut from,
/// and its indices are those of that storage: the expression of a function
/// parsed from a whole module starts at its offset in the module.
///
/// The storage is either an array or, with ``init(mappingFileAt:)``, a file
/// mapped into memory, so that a module of tens of megabytes is not copied.
public struct ByteSlice: @unchecked Sendable {
    /// `nil` for a slice of no bytes made without any storage, such as `[]`.
    @usableFromInline let storage: ByteStorage?
    /// The address of the byte at index 0, which need not be in the slice.
    @usableFromInline let base: UnsafePointer<UInt8>?
    public let startIndex: Int
    public let endIndex: Int

    @inlinable
    init(storage: ByteStorage?, base: UnsafePointer<UInt8>?, startIndex: Int, endIndex: Int) {
        self.storage = storage
        self.base = base
        self.startIndex = startIndex
        self.endIndex = endIndex
    }

    /// Creates an empty slice.
    @inlinable
    public init() {
        self.init(storage: nil, base: nil, startIndex: 0, endIndex: 0)
    }

    /// Creates a slice of the bytes of an array, with the indices of the array.
    public init(_ bytes: ArraySlice<UInt8>) {
        guard !bytes.isEmpty else {
            self.init(storage: nil, base: nil, startIndex: bytes.startIndex, endIndex: bytes.endIndex)
            return
        }
        let storage = ByteStorage(array: bytes)
        self.init(storage: storage, base: storage.base, startIndex: bytes.startIndex, endIndex: bytes.endIndex)
    }

    /// Creates a slice of the bytes of an array, indexed from zero.
    public init(_ bytes: [UInt8]) {
        self.init(bytes[...])
    }

    #if FileSystem && !os(Windows) && !os(WASI)
        /// Maps the file at `path` into memory, read-only, and creates a slice of
        /// its bytes, indexed from zero.
        ///
        /// Parsing a module from a mapped file reads it without copying it, and
        /// function bodies and data segments keep referring to the mapping. The
        /// file must therefore not change while any slice of it is alive: writing
        /// to it changes what is parsed, and truncating it makes the process
        /// crash on the next read. Replace the file with a new one instead.
        public init(mappingFileAt path: String) throws(WasmParserError) {
            let fd = try FileIO.openForReading(path: path)
            defer { FileIO.closeFile(fd) }
            let storage = try ByteStorage(mapping: fd, path: path)
            self.init(storage: storage, base: storage.base, startIndex: 0, endIndex: storage.count)
        }
    #endif

    /// Calls `body` with the bytes of the slice.
    @inlinable
    public func withUnsafeBufferPointer<R, E: Error>(_ body: (UnsafeBufferPointer<UInt8>) throws(E) -> R) throws(E) -> R {
        let bytes = UnsafeBufferPointer(start: base.map { $0 + startIndex }, count: count)
        return try withExtendedLifetime(storage) { () throws(E) -> R in try body(bytes) }
    }

    /// Calls `body` with the bytes of the slice.
    @inlinable
    public func withUnsafeBytes<R, E: Error>(_ body: (UnsafeRawBufferPointer) throws(E) -> R) throws(E) -> R {
        let bytes = UnsafeRawBufferPointer(start: base.map { $0 + startIndex }, count: count)
        return try withExtendedLifetime(storage) { () throws(E) -> R in try body(bytes) }
    }
}

extension ByteSlice: RandomAccessCollection {
    public typealias Index = Int
    public typealias Indices = Range<Int>
    public typealias SubSequence = ByteSlice

    @inlinable public var count: Int { endIndex - startIndex }
    @inlinable public var isEmpty: Bool { endIndex == startIndex }
    @inlinable public var indices: Range<Int> { startIndex..<endIndex }
    @inlinable public func index(after i: Int) -> Int { i + 1 }
    @inlinable public func index(before i: Int) -> Int { i - 1 }

    @inlinable
    public subscript(position: Int) -> UInt8 {
        precondition(position >= startIndex && position < endIndex, "ByteSlice index out of range")
        return base.unsafelyUnwrapped[position]
    }

    @inlinable
    public subscript(bounds: Range<Int>) -> ByteSlice {
        precondition(bounds.lowerBound >= startIndex && bounds.upperBound <= endIndex, "ByteSlice range out of range")
        return ByteSlice(storage: storage, base: base, startIndex: bounds.lowerBound, endIndex: bounds.upperBound)
    }

    /// Iterates over the bytes of a slice.
    public struct Iterator: IteratorProtocol {
        @usableFromInline let slice: ByteSlice
        @usableFromInline var position: Int

        @inlinable
        init(slice: ByteSlice, position: Int) {
            self.slice = slice
            self.position = position
        }

        @inlinable
        public mutating func next() -> UInt8? {
            guard position < slice.endIndex else { return nil }
            defer { position += 1 }
            return slice.base.unsafelyUnwrapped[position]
        }
    }

    @inlinable
    public func makeIterator() -> Iterator {
        Iterator(slice: self, position: startIndex)
    }

    /// Copies the bytes at once, for `Array.append(contentsOf:)` and `Array.init(_:)`.
    @inlinable
    public func _copyContents(initializing buffer: UnsafeMutableBufferPointer<UInt8>) -> (Iterator, Int) {
        let copied = Swift.min(count, buffer.count)
        if copied > 0 {
            buffer.baseAddress.unsafelyUnwrapped.initialize(from: base.unsafelyUnwrapped + startIndex, count: copied)
        }
        return (Iterator(slice: self, position: startIndex + copied), copied)
    }

    @inlinable
    public func withContiguousStorageIfAvailable<R>(_ body: (UnsafeBufferPointer<UInt8>) throws -> R) rethrows -> R? {
        let bytes = UnsafeBufferPointer(start: base.map { $0 + startIndex }, count: count)
        return try withExtendedLifetime(storage) { try body(bytes) }
    }
}

extension ByteSlice: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: UInt8...) {
        if elements.isEmpty {
            self.init()
        } else {
            self.init(elements)
        }
    }
}

extension ByteSlice: Hashable {
    public static func == (lhs: ByteSlice, rhs: ByteSlice) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return lhs.withUnsafeBytes { lhs in rhs.withUnsafeBytes { rhs in lhs.elementsEqual(rhs) } }
    }

    public func hash(into hasher: inout Hasher) {
        withUnsafeBytes { hasher.combine(bytes: $0) }
    }
}

extension ByteSlice: CustomStringConvertible {
    public var description: String { Array(self).description }
}

/// The bytes a `ByteSlice` refers to, kept alive while any slice of them is.
@usableFromInline
final class ByteStorage: @unchecked Sendable {
    /// The address of the byte at index 0.
    @usableFromInline let base: UnsafePointer<UInt8>?
    let count: Int
    /// The array the bytes are in, for storage made from one.
    private let array: ArraySlice<UInt8>?
    /// The length of the mapping the bytes are in, for storage made from a file.
    private let mappedLength: Int

    init(array: ArraySlice<UInt8>) {
        // The elements of an array of bytes are always in its own contiguous
        // buffer, which stays where it is while this storage holds the array
        // and never changes it.
        self.base = array.withUnsafeBufferPointer { $0.baseAddress.map { $0 - array.startIndex } }
        self.count = array.endIndex
        self.array = array
        self.mappedLength = 0
    }

    #if FileSystem && !os(Windows) && !os(WASI)
        init(mapping fd: CInt, path: String) throws(WasmParserError) {
            var info = stat()
            guard fstat(fd, &info) == 0 else {
                throw WasmParserError("failed to read the size of \(path)", offset: 0)
            }
            let count = Int(info.st_size)
            self.count = count
            self.array = nil
            self.mappedLength = count
            guard count > 0 else {
                self.base = nil
                return
            }
            #if os(Linux) || os(Android)
                // Map the pages of the file up front instead of taking a fault for each.
                let flags = MAP_PRIVATE | MAP_POPULATE
            #else
                let flags = MAP_PRIVATE
            #endif
            let address = mmap(nil, count, PROT_READ, flags, fd, 0)
            guard let address, address != MAP_FAILED else {
                throw WasmParserError("failed to map \(path) into memory", offset: 0)
            }
            self.base = UnsafePointer(address.assumingMemoryBound(to: UInt8.self))
        }
    #endif

    deinit {
        #if FileSystem && !os(Windows) && !os(WASI)
            if mappedLength > 0, let base {
                munmap(UnsafeMutableRawPointer(mutating: base), mappedLength)
            }
        #endif
    }
}
