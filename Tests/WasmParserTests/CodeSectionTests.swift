import Testing

@testable import WasmParser

@Suite struct CodeSectionTests {
    private static func bodies(_ section: [UInt8]) throws -> [Code] {
        let size = TestSupport.unsignedLEB128(section.count)
        var parser = Parser(bytes: [0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x0A] + size + section)
        while let payload = try parser.parseNext() {
            if case .codeSection(let codes) = payload { return codes }
        }
        return []
    }

    /// The size of a body covers its locals, so a body that ends within them is malformed, even
    /// if the bytes that follow could be read as the rest of the section.
    @Test func localsPastTheEndOfTheBodyAreRejected() throws {
        // A body of two locals, `i32` and `i64`, and `end`
        let body: [UInt8] = [0x02, 0x01, 0x7F, 0x01, 0x7E, 0x0B]
        let next: [UInt8] = [0x02, 0x00, 0x0B]
        #expect(try Self.bodies([0x02, 0x06] + body + next).map(\.locals) == [[.i32, .i64], []])
        for size in 0..<5 as Range<UInt8> {
            #expect(throws: WasmParserError.self) { try Self.bodies([0x02, size] + body.dropLast() + next) }
        }
    }
}
