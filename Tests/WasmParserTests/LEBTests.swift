import Testing

@testable import WasmParser

@Suite struct LEBTest {
    @Test func unsigned() throws {
        #expect(try UInt8(LEB: [0x00]) == 0)
        #expect(try UInt8(LEB: [0x01]) == 1)
        #expect(try UInt8(LEB: [0x7f]) == 127)
        #expect(try UInt8(LEB: [0x80, 0x01]) == 128)
        #expect(try UInt8(LEB: [0xFF, 0x01]) == 255)

        #expect(try UInt16(LEB: [0x00]) == 0)
        #expect(try UInt16(LEB: [0x7f]) == 127)
        #expect(try UInt16(LEB: [0x80, 0x01]) == 128)
        #expect(try UInt16(LEB: [0xff, 0xff, 0x3]) == 0xffff)

        #expect(try UInt32(LEB: [0x00]) == 0)
        #expect(try UInt32(LEB: [0x7f]) == 127)
        #expect(try UInt32(LEB: [0x80, 0x01]) == 128)
        #expect(try UInt32(LEB: [0xe5, 0x8e, 0x26]) == 624485)

        #expect(try UInt64(LEB: [0x00]) == 0)
        #expect(try UInt64(LEB: [0x7f]) == 127)
        #expect(try UInt64(LEB: [0x80, 0x01]) == 128)
        #expect(try UInt64(LEB: [0xe5, 0x8e, 0x26]) == 624485)
        #expect(try UInt32(LEB: [0x04, 0xFF]) == 4)
        #expect(throws: (any Error).self) { try UInt8(LEB: []) }
        #expect(throws: (any Error).self) { try UInt8(LEB: [0x80]) }
        #expect(throws: (any Error).self) { try UInt8(LEB: [0x80, 0x02]) }
        #expect(throws: (any Error).self) { try UInt16(LEB: [0x80, 0x80, 0x04]) }
        #expect(throws: (any Error).self) { try UInt32(LEB: [0x80, 0x80, 0x80, 0x80, 0x16]) }
        #expect(throws: (any Error).self) { try UInt64(LEB: [0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02]) }
    }

    @Test func signed() throws {
        #expect(try Int8(LEB: [0x00]) == 0)
        #expect(try Int8(LEB: [0x01]) == 1)
        #expect(try Int8(LEB: [0x7f]) == -1)
        #expect(try Int8(LEB: [0xff, 0x00]) == 127)
        #expect(try Int8(LEB: [0x81, 0x7f]) == -127)
        #expect(try Int8(LEB: [0x80, 0x7f]) == -128)

        #expect(try Int16(LEB: [0x00]) == 0)
        #expect(try Int16(LEB: [0x01]) == 1)
        #expect(try Int16(LEB: [0x7f]) == -1)
        #expect(try Int16(LEB: [0xff, 0x00]) == 127)
        #expect(try Int16(LEB: [0x81, 0x7f]) == -127)
        #expect(try Int16(LEB: [0x80, 0x7f]) == -128)
        #expect(try Int16(LEB: [0x81, 1]) == 129)
        #expect(try Int16(LEB: [0xff, 0x7e]) == -129)
        // The largest and smallest integers of one byte
        #expect(try Int32(LEB: [0x3f]) == 63)
        #expect(try Int32(LEB: [0x40]) == -64)
        #expect(try Int64(LEB: [0x3f]) == 63)
        #expect(try Int64(LEB: [0x40]) == -64)
        #expect(throws: (any Error).self) { try Int32(LEB: [0x80, 0x80, 0x80, 0x80, 0x70]) }
        #expect(throws: (any Error).self) { try Int8(LEB: []) }
        #expect(throws: (any Error).self) { try Int8(LEB: [0x80]) }
    }

    @Test func signed33() throws {
        func decode(_ bytes: [UInt8]) throws -> Int64 {
            var stream = ByteStream(ByteSlice(bytes))
            return try stream.parseVarSigned33()
        }
        #expect(try decode([0x3f]) == 63)
        #expect(try decode([0x40]) == -64)
        #expect(try decode([0xff, 0xff, 0xff, 0xff, 0x0f]) == 0xffff_ffff)
        #expect(throws: (any Error).self) { try decode([0x80]) }
    }
}

extension FixedWidthInteger where Self: UnsignedInteger {
    fileprivate init(LEB bytes: [UInt8]) throws {
        self = try decodeLEB128(bytes: ByteSlice(bytes))
    }
}

extension FixedWidthInteger where Self: RawSignedInteger {
    fileprivate init(LEB bytes: [UInt8]) throws {
        var stream = ByteStream(ByteSlice(bytes))
        self = try decodeLEB128(stream: &stream)
    }
}
