/// A cursor into the bytes of a WebAssembly binary.
@usableFromInline
struct ByteStream {
    /// The offset of the next byte from the start of `bytes`, whose own indices need not start at zero.
    @usableFromInline var currentIndex: Int
    @usableFromInline let bytes: ArraySlice<UInt8>

    @inlinable
    init(_ bytes: ArraySlice<UInt8>) {
        self.currentIndex = 0
        self.bytes = bytes
    }

    /// Consumes and returns the next byte in the stream, or throws if the stream has ended.
    @inlinable
    mutating func consumeAny() throws(WasmParserError) -> UInt8 {
        guard let byte = peek() else {
            throw WasmParserError(kind: .parserUnexpectedEnd(expected: nil), offset: currentIndex)
        }
        currentIndex += 1
        return byte
    }

    /// Consumes and returns the next `count` bytes in the stream, or throws if fewer than `count` bytes remain.
    @inlinable
    mutating func consume(count: Int) throws(WasmParserError) -> ArraySlice<UInt8> {
        guard count > 0 else { return [] }
        let lowerIndex = bytes.startIndex + currentIndex
        guard count <= bytes.endIndex - lowerIndex else {
            throw WasmParserError(kind: .parserUnexpectedEnd(expected: nil), offset: currentIndex)
        }
        currentIndex += count
        return bytes[lowerIndex..<lowerIndex + count]
    }

    /// Returns the next byte in the stream without consuming it, or `nil` if the stream has ended.
    @inlinable
    func peek() -> UInt8? {
        let index = bytes.startIndex + currentIndex
        return index < bytes.endIndex ? bytes[index] : nil
    }

    /// Returns `true` if the stream has reached its end, or `false` otherwise.
    @usableFromInline
    func hasReachedEnd() -> Bool {
        peek() == nil
    }
}
