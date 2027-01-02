import Testing
import WasmTypes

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
        #expect(try Self.bodies([0x02, 0x06] + body + next).map { try $0.locals() } == [[.i32, .i64], []])
        for size in 0..<5 as Range<UInt8> {
            #expect(throws: WasmParserError.self) { try Self.bodies([0x02, size] + body.dropLast() + next) }
        }
    }

    private static func locals(_ groups: [UInt8]) throws -> [ValueType] {
        let body = groups + [0x0B]
        return try bodies([1] + TestSupport.unsignedLEB128(body.count) + body)[0].locals()
    }

    @Test func locals() throws {
        #expect(try Self.locals([0]) == [])
        #expect(try Self.locals([3, 2, 0x7F, 0, 0x7E, 1, 0x7C]) == [.i32, .i32, .f64])
    }

    @Test func numberOfLocalsIsLimited() throws {
        let limit = Int(ParsingLimits.default.maxFunctionLocals)
        let largestCount: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0x0F]
        #expect(try Self.locals([1] + TestSupport.unsignedLEB128(limit - 1) + [0x7F]).count == limit - 1)
        #expect(throws: WasmParserError.self) { try Self.locals([1] + TestSupport.unsignedLEB128(limit) + [0x7F]) }
        #expect(throws: WasmParserError.self) { try Self.locals([2, 1, 0x7F] + TestSupport.unsignedLEB128(limit - 1) + [0x7E]) }
        #expect(throws: WasmParserError.self) { try Self.locals([2] + largestCount + [0x7F] + largestCount + [0x7F]) }
    }

    /// A malformed group after too many locals is what gets reported.
    @Test func malformedLocalsAreReportedBeforeTheLimit() {
        let limit = TestSupport.unsignedLEB128(Int(ParsingLimits.default.maxFunctionLocals))
        func message(_ groups: [UInt8]) -> String {
            do { _ = try Self.locals(groups) } catch { return "\(error)" }
            return ""
        }
        let tooMany = message([1] + limit + [0x7F])
        let malformed = message([2] + limit + [0x7F, 1, 0x01])
        #expect(tooMany.contains("locals"))
        #expect(!malformed.isEmpty && !malformed.contains("locals"))
    }

    @Test func functionBodiesEqualByTheirBytes() throws {
        func code(_ body: [UInt8]) throws -> Code {
            try Self.bodies([1, UInt8(body.count)] + body)[0]
        }
        let body: [UInt8] = [1, 2, 0x7F, 0x0B]
        #expect(try code(body) == code(body))
        #expect(try code(body) != code([1, 2, 0x7E, 0x0B]))
        #expect(try code(body) != code([1, 2, 0x7F, 0x01, 0x0B]))
        let parsed = try code([3, 2, 0x7F, 5, 0x7B, 1, 0x7B, 0x41, 0, 0x0B])
        #expect(parsed.localCount == 8)
        #expect(parsed.v128LocalCount == 6)
        #expect(Array(parsed.expression) == [0x41, 0, 0x0B])
    }
}
