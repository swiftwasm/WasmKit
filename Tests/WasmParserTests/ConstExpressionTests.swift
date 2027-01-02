import Testing
import WasmTypes

@testable import WasmParser

@Suite struct ConstExpressionTests {
    private static func parse(section id: UInt8, _ content: [UInt8]) throws -> ParsingPayload? {
        let size = TestSupport.unsignedLEB128(content.count)
        var parser = Parser(bytes: [0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, id] + size + content)
        _ = try parser.parseNext()
        return try parser.parseNext()
    }

    /// The offset of an active data segment, which is parsed from `expression`.
    private static func offset(_ expression: [UInt8]) throws -> [Instruction]? {
        guard case .dataSection(let segments)? = try parse(section: 11, [1, 0] + expression + [1, 0xAA]),
            case .active(let segment)? = segments.first
        else { return nil }
        #expect(segment.withUnsafeInitializerBytes { Array($0) } == [0xAA])
        return Array(segment.offset)
    }

    @Test func constantExpressions() throws {
        #expect(try Self.offset([0x41, 0x05, 0x0B]) == [.i32Const(value: 5)])
        #expect(try Self.offset([0x41, 0x7F, 0x0B]) == [.i32Const(value: -1)])
        #expect(try Self.offset([0x41, 0x80, 0x80, 0xC0, 0x00, 0x0B]) == [.i32Const(value: 1 << 20)])
        #expect(try Self.offset([0x41, 0x80, 0x80, 0x80, 0x80, 0x78, 0x0B]) == [.i32Const(value: .min)])
        // The same integer in more bytes than it needs.
        #expect(try Self.offset([0x41, 0x85, 0x80, 0x80, 0x80, 0x00, 0x0B]) == [.i32Const(value: 5)])
        #expect(try Self.offset([0x23, 0x01, 0x0B]) == [.globalGet(globalIndex: 1)])
        #expect(
            try Self.offset([0x41, 0x05, 0x41, 0x06, 0x6A, 0x0B])
                == [.i32Const(value: 5), .i32Const(value: 6), .binary(.i32Add)])
    }

    @Test func constantExpressionEndsAtTheFirstEnd() throws {
        #expect(try Self.offset([0x0B]) == [])
        #expect(try Self.offset([0x02, 0x40, 0x0B]) == [.block(blockType: .empty)])
    }

    @Test func constantExpressionIsACollectionOfItsInstructions() {
        let instructions: [Instruction] = [.i32Const(value: 5), .i32Const(value: 6), .binary(.i32Add)]
        for count in 0...instructions.count {
            let expected = Array(instructions[..<count])
            let expression = ConstExpression(expected)
            #expect(expression.count == count)
            #expect(expression.isEmpty == expected.isEmpty)
            #expect(expression.first == expected.first)
            #expect(expression.last == expected.last)
            #expect(expression.indices.map { expression[$0] } == expected)
            #expect(Array(expression) == expected)
            var appended = ConstExpression()
            for instruction in expected { appended.append(instruction) }
            #expect(appended == expression)
            #expect(expression != ConstExpression(expected + [.drop]))
        }
    }

    @Test func malformedConstantExpressionsAreRejected() {
        for expression in [[0x41], [0x41, 0x80], [0x41, 0x80, 0x80, 0x80, 0x80, 0x80, 0x00, 0x0B]] as [[UInt8]] {
            #expect(throws: WasmParserError.self) { try Self.parse(section: 11, [1, 0] + expression) }
        }
        #expect(throws: WasmParserError.self) { try Self.parse(section: 11, [1, 0, 0x41, 0x05]) }
    }
}
