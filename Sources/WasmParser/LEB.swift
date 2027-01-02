public enum LEBError: Swift.Error, Equatable {
    case overflow
    case integerRepresentationTooLong
    case insufficientBytes
}

/// Decodes an unsigned integer. Only the case of a single byte, by far the most common,
/// is inlined.
@inline(__always)
@inlinable
func decodeLEB128<IntType>(
    stream: inout ByteStream
) throws(WasmParserError) -> IntType where IntType: FixedWidthInteger, IntType: UnsignedInteger {
    let firstByte = try stream.consumeAny()
    if _fastPath(firstByte & 0b1000_0000 == 0) {
        return IntType(truncatingIfNeeded: firstByte)
    }
    return try decodeLEB128Rest(stream: &stream, firstByte: firstByte)
}

@inline(never)
@inlinable
func decodeLEB128Rest<IntType>(
    stream: inout ByteStream, firstByte: UInt8
) throws(WasmParserError) -> IntType where IntType: FixedWidthInteger, IntType: UnsignedInteger {
    var result: IntType = IntType(firstByte & 0b0111_1111)
    var shift: UInt = 7

    while true {
        let byte = try stream.consumeAny()
        let slice = IntType(byte & 0b0111_1111)
        let nextShift = shift + 7
        if nextShift >= IntType.bitWidth, (byte >> (UInt(IntType.bitWidth) - shift)) != 0 {
            throw .leb(LEBError.integerRepresentationTooLong, offset: stream.currentIndex)
        }
        result |= slice << shift
        shift = nextShift

        guard byte & 0b1000_0000 != 0 else { break }
    }

    return result
}

/// Decodes a signed integer. Only the case of a single byte is inlined.
@inline(__always)
@inlinable
func decodeLEB128<IntType>(
    stream: inout ByteStream, bitWidth: Int = IntType.bitWidth
) throws(WasmParserError) -> IntType where IntType: FixedWidthInteger, IntType: RawSignedInteger {
    let firstByte = try stream.consumeAny()
    if _fastPath(firstByte & 0b1000_0000 == 0) {
        // Bit 6 is the sign.
        return IntType(truncatingIfNeeded: Int8(bitPattern: firstByte << 1) >> 1)
    }
    return try decodeLEB128Rest(stream: &stream, firstByte: firstByte, bitWidth: bitWidth)
}

@inline(never)
@inlinable
func decodeLEB128Rest<IntType>(
    stream: inout ByteStream, firstByte: UInt8, bitWidth: Int
) throws(WasmParserError) -> IntType where IntType: FixedWidthInteger, IntType: RawSignedInteger {
    var result = IntType.Unsigned(firstByte & 0b0111_1111)

    var shift: IntType = 7

    var byte: UInt8
    repeat {
        byte = try stream.consumeAny()

        let slice = IntType.Unsigned(byte & 0b0111_1111)
        result |= slice << shift

        // When we don't have enough bit width
        if shift > (bitWidth - 7) {
            let remainingBitWidth = bitWidth - Int(shift)
            let continuationBit = (byte & 0b1000_0000) != 0
            // When a next byte is expected
            if continuationBit {
                throw .leb(LEBError.integerRepresentationTooLong, offset: stream.currentIndex)
            }

            let signAndDiscardingBits = Int8(bitPattern: byte << 1) >> remainingBitWidth
            // When meaningful bits are discarded
            if signAndDiscardingBits != 0 && signAndDiscardingBits != -1 {
                throw .leb(LEBError.overflow, offset: stream.currentIndex)
            }
            return IntType(bitPattern: result)
        }

        shift += 7
    } while byte & 0b1000_0000 != 0

    // Sign flag is second high-order bit
    if byte & 0b0100_0000 != 0 {
        // Sign extend
        result |= IntType.Unsigned(bitPattern: ~0) << shift
    }

    return IntType(bitPattern: result)
}

/// Decodes an unsigned LEB128 integer from the start of `bytes`, ignoring the bytes after it.
package func decodeLEB128<IntType>(
    bytes: ByteSlice
) throws(WasmParserError) -> IntType where IntType: FixedWidthInteger, IntType: UnsignedInteger {
    var stream = ByteStream(bytes)
    return try decodeLEB128(stream: &stream)
}
