import Foundation

/// A utility for generating Core Wasm instruction related code based on the `Instructions.json` file.
enum WasmGen {

    static func pascalCase(camelCase: String) -> String {
        camelCase.prefix(1).uppercased() + camelCase.dropFirst()
    }

    struct Instruction: Decodable {
        let feature: String
        let name: Name
        let opcode: [UInt8]
        let immediates: [Immediate]
        let category: String?
        /// The log2 alignment a `MemArg` immediate's `align` defaults to in the text format,
        /// given in `Instructions.json` as the third element of that immediate.
        let naturalAlignment: Int?

        var visitMethodName: String {
            if let explicitCategory = category {
                return "visit" + WasmGen.pascalCase(camelCase: explicitCategory)
            } else {
                return "visit" + WasmGen.pascalCase(camelCase: name.enumCase)
            }
        }

        enum Name: Decodable {
            struct WithEnumCase: Decodable {
                let enumCase: String
            }
            /// The instruction name in the Wasm text format.
            case textual(String)
            /// The instruction name in Swift enum case.
            case withEnumCase(WithEnumCase)

            var text: String? {
                switch self {
                case let .textual(text): return text
                case .withEnumCase: return nil
                }
            }

            var enumCase: String {
                switch self {
                case .textual(let name):
                    // e.g. i32.load -> i32Load, br_table -> brTable
                    let components = name.split(separator: ".").flatMap {
                        $0.split(separator: "_")
                    }
                    return components.first! + components.dropFirst().map(\.capitalized).joined()
                case let .withEnumCase(name): return name.enumCase
                }
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let withEnumCase = try? container.decode(WithEnumCase.self) {
                    self = .withEnumCase(withEnumCase)
                } else {
                    self = .textual(try container.decode(String.self))
                }
            }
        }

        struct Immediate: Comparable, Hashable {
            let label: String
            let type: String

            static func < (lhs: Immediate, rhs: Immediate) -> Bool {
                guard lhs.label != rhs.label else {
                    return lhs.type < rhs.type
                }
                return lhs.label < rhs.label
            }
        }

        init(from decoder: Decoder) throws {
            var container = try decoder.unkeyedContainer()
            func decodeHexArray() throws -> [UInt8] {
                let hexStrings = try container.decode([String].self)
                return hexStrings.map { UInt8($0.dropFirst(2), radix: 16)! }
            }
            feature = try container.decode(String.self)
            name = try container.decode(Name.self)
            opcode = try decodeHexArray()
            let rawImmediates = try container.decode([RawImmediate].self)
            immediates = rawImmediates.map { Immediate(label: $0.label, type: $0.type) }
            naturalAlignment = rawImmediates.lazy.compactMap(\.naturalAlignment).first
            category = try? container.decode(String.self)
        }

        /// `[label, type]`, or `[label, "MemArg", naturalAlignment]` for a memory access.
        private struct RawImmediate: Decodable {
            let label: String
            let type: String
            let naturalAlignment: Int?

            init(from decoder: Decoder) throws {
                var container = try decoder.unkeyedContainer()
                label = try container.decode(String.self)
                type = try container.decode(String.self)
                if type == "MemArg" {
                    naturalAlignment = try container.decode(Int.self)
                } else {
                    naturalAlignment = nil
                }
                guard container.isAtEnd else {
                    throw DecodingError.dataCorruptedError(
                        in: container, debugDescription: "Unexpected element in immediate \(label)")
                }
            }
        }
    }

    typealias InstructionSet = [Instruction]

    static func generateVisitorProtocol(_ instructions: InstructionSet) -> String {
        var code = """
            /// A visitor for WebAssembly instructions.
            ///
            /// The visitor pattern is used while parsing WebAssembly expressions to allow for easy extensibility.
            public protocol InstructionVisitor: ~Copyable {
                /// The error type thrown by visitor methods.
                associatedtype VisitorError: Error

                /// Current offset in visitor's instruction stream.
                var binaryOffset: Int { get set }

            """

        for instruction in instructions.categorized {
            code += "\n"
            code += "    /// Visiting \(instruction.description) instruction.\n"
            code += "    mutating func \(instruction.visitMethodName)("
            code += instruction.associatedValues.map { i in
                "\(i.argumentName ?? "_"): \(i.type)"
            }.joined(separator: ", ")
            code += ") throws(VisitorError)"
        }

        code += """

                /// Returns: `true` if the parser should silently proceed parsing.
                mutating func visitUnknown(_ opcode: [UInt8]) throws(VisitorError) -> Bool
            }
            """

        code += """


            extension InstructionVisitor where Self: ~Copyable {
                /// Visits an instruction.
                ///
                /// Inlinable so that each concrete visitor gets its own specialized copy:
                /// the generic one returns the visitor's error type indirectly from every
                /// case, which allocates and probes a stack slot per case on each call.
                @inlinable
                @inline(never)
                public mutating func visit(_ instruction: Instruction) throws(VisitorError) {
                    switch instruction {

            """

        for instruction in instructions.categorized {
            if instruction.associatedValues.isEmpty {
                code += "        case .\(instruction.enumCaseName): return try \(instruction.visitMethodName)()\n"
            } else {
                code += "        case let .\(instruction.enumCaseName)("
                code += instruction.associatedValues.map(\.parameterName).joined(separator: ", ")
                code += "): return try \(instruction.visitMethodName)("
                code += instruction.associatedValues.map {
                    if let label = $0.argumentName {
                        return "\(label): \(label)"
                    } else {
                        return $0.parameterName
                    }
                }.joined(separator: ", ")
                code += ")\n"
            }
        }

        code += "        }\n"
        code += "    }\n"
        code += "}\n"

        code += """

            // MARK: - Placeholder implementations
            extension InstructionVisitor where Self: ~Copyable {

            """
        for instruction in instructions.categorized {
            code += "    public mutating func \(instruction.visitMethodName)("
            code += instruction.associatedValues.map { i in
                if i.argumentName == i.parameterName {
                    return "\(i.parameterName): \(i.type)"
                } else {
                    return "\(i.argumentName ?? "_") \(i.parameterName): \(i.type)"
                }
            }.joined(separator: ", ")
            code += ") throws(VisitorError) {}\n"
        }
        code += """
            public mutating func visitUnknown(_ opcode: [UInt8]) throws(VisitorError) -> Bool { false }
        }

        """

        return code
    }

    static func generateInstructionEnum(_ instructions: InstructionSet) -> String {
        var code = """
            import WasmTypes

            public enum Instruction: Equatable, Sendable {

            """

        let categorized = instructions.categorized

        for instruction in categorized {
            guard let categoryTypeName = instruction.categoryTypeName else { continue }
            code += "    public enum \(categoryTypeName): Equatable, Sendable {\n"
            for sourceInstruction in instruction.sourceInstructions {
                code += "        case \(sourceInstruction.name.enumCase)\n"
            }
            code += "    }\n"
        }

        for instruction in categorized {
            code += "    case `\(instruction.enumCaseName)`"
            let associatedValues = instruction.associatedValues
            if !associatedValues.isEmpty {
                code +=
                    "("
                    + associatedValues.map {
                        if let label = $0.argumentName {
                            return "\(label): \($0.type)"
                        } else {
                            return $0.type
                        }
                    }.joined(separator: ", ") + ")"
            }
            code += "\n"
        }

        code += "}"

        return code
    }

    /// `naturalAlignment` for each instruction category whose members access memory.
    static func generateNaturalAlignments(_ instructions: InstructionSet) -> String {
        var code = ""
        for category in instructions.categorized {
            guard let categoryTypeName = category.categoryTypeName,
                category.sourceInstructions.contains(where: { $0.naturalAlignment != nil })
            else { continue }
            code += """

                extension Instruction.\(categoryTypeName) {
                    /// The alignment to the storage size of the memory access
                    /// in log2 form.
                    @_alwaysEmitIntoClient
                    public var naturalAlignment: Int {
                        switch self {

                """
            for instruction in category.sourceInstructions {
                code += "        case .\(instruction.name.enumCase): return \(instruction.naturalAlignment!)\n"
            }
            code += """
                        }
                    }
                }

                """
        }
        return code
    }

    static func buildInstructionInstanceFromContext(_ instruction: CategorizedInstruction) -> String {
        var code = ""
        if instruction.associatedValues.isEmpty {
            code += ".\(instruction.enumCaseName)"
        } else {
            code += ".\(instruction.enumCaseName)("
            code += instruction.associatedValues.map { i in
                if let label = i.argumentName {
                    return "\(label): \(label)"
                } else {
                    return i.parameterName
                }
            }.joined(separator: ", ")
            code += ")"
        }
        return code
    }

    static func generateAnyInstructionVisitor(_ instructions: InstructionSet) -> String {
        var code = """
            /// A visitor that visits all instructions by a single visit method.
            public protocol AnyInstructionVisitor: InstructionVisitor {
                /// Visiting any instruction.
                mutating func visit(_ instruction: Instruction) throws(VisitorError)
            }

            extension AnyInstructionVisitor {

            """

        for instruction in instructions.categorized {
            code += "    public mutating func \(instruction.visitMethodName)("
            code += instruction.associatedValues.map { i in
                if i.argumentName == i.parameterName {
                    return "\(i.parameterName): \(i.type)"
                } else {
                    return "\(i.argumentName ?? "_") \(i.parameterName): \(i.type)"
                }
            }.joined(separator: ", ")
            code += ") throws(VisitorError) { "
            code += "return try self.visit(" + buildInstructionInstanceFromContext(instruction) + ")"
            code += " }\n"
        }

        code += "}"

        return code
    }

    static func generateTracingVisitor(_ instructions: InstructionSet) -> String {
        var code = """
            /// A visitor that traces the instructions visited.
            public struct InstructionTracingVisitor<V: InstructionVisitor>: InstructionVisitor {
                public typealias VisitorError = V.VisitorError

                /// A closure that is invoked with the visited instruction.
                public let trace: (Instruction) -> Void
                /// The visitor to forward the instructions to.
                public var visitor: V

                /// Creates a new tracing visitor.
                ///
                /// - Parameters:
                ///   - trace: A closure that is invoked with the visited instruction.
                ///   - visitor: The visitor to forward the instructions to.
                public init(trace: @escaping (Instruction) -> Void, visitor: V) {
                    self.trace = trace
                    self.visitor = visitor
                }

            """

        for instruction in instructions.categorized {
            code += "    public mutating func \(instruction.visitMethodName)("
            code += instruction.associatedValues.map { i in
                if i.argumentName == i.parameterName {
                    return "\(i.parameterName): \(i.type)"
                } else {
                    return "\(i.argumentName ?? "_") \(i.parameterName): \(i.type)"
                }
            }.joined(separator: ", ")
            code += ") throws(VisitorError) {\n"
            code += "       trace("
            code += buildInstructionInstanceFromContext(instruction)
            code += ")\n"
            code += "       return try visitor.\(instruction.visitMethodName)("
            code += instruction.associatedValues.map { i in
                if let label = i.argumentName {
                    "\(label): \(i.parameterName)"
                } else {
                    i.parameterName
                }
            }.joined(separator: ", ")
            code += ")\n"
            code += "    }\n"
        }

        code += "}"

        return code
    }

    static func generateTextInstructionParser(_ instructions: InstructionSet) -> String {
        var code = """
            import WasmParser
            import WasmTypes

            /// Parses a text instruction, consuming immediate tokens as necessary.
            /// - Parameters:
            ///   - keyword: The keyword of the instruction.
            ///   - expressionParser: The expression parser.
            /// - Returns: A closure that invokes the corresponding visitor method. Nil if the keyword is not recognized.
            ///
            /// Note: The returned closure does not consume any tokens.
            func parseTextInstruction<V: InstructionVisitor>(
                keyword: String,
                expressionParser: inout ExpressionParser<V>,
                wat: inout Wat
            ) throws(WatParserError) -> ((inout V) throws(V.VisitorError) -> Void)? {
                switch keyword {

            """

        for instruction in instructions {
            guard let name = instruction.name.text else {
                continue
            }
            code += "    case \"\(name)\":"
            if instruction.category == nil, let naturalAlignment = instruction.naturalAlignment {
                // Only the memarg's default alignment differs between these instructions.
                assert(instruction.immediates.map(\.type) == ["MemArg"], "\(name) has immediates besides its memarg")
                code += "\n"
                code += "        let \(instruction.immediates[0].label) = try expressionParser.memArg("
                code += "naturalAlignment: \(naturalAlignment), wat: &wat)\n"
                code += "        "
            } else if !instruction.immediates.isEmpty {
                code += "\n"
                code += "        let ("
                code += instruction.immediates.map(\.label).joined(separator: ", ")
                code += ") = try expressionParser.\(instruction.visitMethodName)("
                if instruction.category != nil {
                    code += ".\(instruction.name.enumCase), "
                }
                code += "wat: &wat"
                code += ")\n"
                code += "        "
            } else {
                code += " "
            }
            code += "return { visitor throws(V.VisitorError) in return try visitor.\(instruction.visitMethodName)("
            var arguments: [(label: String?, value: String)] = []
            if instruction.category != nil {
                arguments.append((label: nil, value: ".\(instruction.name.enumCase)"))
            }
            for immediate in instruction.immediates {
                arguments.append((label: immediate.label, value: immediate.label))
            }
            code += arguments.map { i in
                if let label = i.label {
                    return "\(label): \(i.value)"
                } else {
                    return i.value
                }
            }.joined(separator: ", ")
            code += ") }\n"
        }
        code += "    default: return nil\n"
        code += "    }\n"
        code += "}\n"

        /*
         // Generate placeholder implementations
         code += """

         extension ExpressionParser {

         """
         for instruction in instructions {
         guard !instruction.immediates.isEmpty else {
         continue
         }
         code += "    mutating func \(instruction.name.visitMethod)() throws -> "
         if instruction.immediates.count == 1 {
         code += instruction.immediates[0].type
         } else {
         code += "(" + instruction.immediates.map { i in
         "\(i.label): \(i.type)"
         }.joined(separator: ", ") + ")"
         }
         code += " {\n"
         code += "        try notImplemented()\n"
         code += "    }\n"
         }
         code += "}\n"
         */
        return code
    }

    static func generateTextInstructionPrinter(_ instructions: InstructionSet) -> String {
        var code = """
            import WasmParser
            import WasmTypes

            /// An instruction printer that is responsible for printing mnemonics and immediates
            /// in Wasm text format.
            ///
            /// Instructions without a name in the text format have no default and must be
            /// implemented by the conforming type.
            protocol TextInstructionPrinter: InstructionVisitor {
                /// Prints an instruction: its mnemonic, then the tokens of its immediates.
                mutating func printInstruction(_ mnemonic: String, _ immediates: [String]) throws(VisitorError)

                // MARK: - Immediates printing

            """

        // A category is printed by default only when every instruction in it has a text name.
        let printable = instructions.categorized.filter { category in
            category.sourceInstructions.allSatisfy { $0.name.text != nil }
        }

        func immediatesParameters(_ immediates: [Instruction.Immediate]) -> [String] {
            var parameters = immediates.map { "\($0.label): \($0.type)" }
            if immediates.contains(where: { $0.type == "MemArg" }) {
                parameters.append("naturalAlignment: Int")
            }
            return parameters
        }

        var immediateTypes: Set<[Instruction.Immediate]> = []
        for category in printable where !category.immediates.isEmpty {
            immediateTypes.insert(category.immediates)
        }
        let immediateTypesArray = immediateTypes.sorted(by: {
            if $0.count != $1.count {
                return $0.count < $1.count
            }
            for (lhs, rhs) in zip($0, $1) where lhs != rhs {
                return lhs < rhs
            }
            return false
        })
        for immediates in immediateTypesArray {
            code += "    func immediates("
            code += immediatesParameters(immediates).joined(separator: ", ")
            code += ") throws(VisitorError) -> [String]\n"
        }

        code += """
            }

            // TextInstructionPrinter implements the InstructionVisitor protocol to print each instruction.
            extension TextInstructionPrinter {
                /// Prints an instruction that has no immediates.
                mutating func printInstruction(_ mnemonic: String) throws(VisitorError) {
                    try printInstruction(mnemonic, [])
                }

            """

        for instruction in printable {
            code += "    mutating func \(instruction.visitMethodName)("
            code += instruction.associatedValues.map { i in
                if i.argumentName == i.parameterName {
                    return "\(i.parameterName): \(i.type)"
                } else {
                    return "\(i.argumentName ?? "_") \(i.parameterName): \(i.type)"
                }
            }.joined(separator: ", ")
            code += ") throws(VisitorError) {"

            let mnemonic: String
            if let category = instruction.explicitCategory {
                code += "\n"
                code += "        let mnemonic: String\n"
                code += "        switch \(category) {\n"
                for sourceInstruction in instruction.sourceInstructions {
                    code += "        case .\(sourceInstruction.name.enumCase): mnemonic = \"\(sourceInstruction.name.text!)\"\n"
                }
                code += "        }\n"
                code += "        "
                mnemonic = "mnemonic"
            } else {
                code += " "
                mnemonic = "\"\(instruction.sourceInstructions[0].name.text!)\""
            }

            var arguments = [mnemonic]
            if !instruction.immediates.isEmpty {
                var immediateArguments = instruction.immediates.map { "\($0.label): \($0.label)" }
                if instruction.immediates.contains(where: { $0.type == "MemArg" }) {
                    if let category = instruction.explicitCategory {
                        immediateArguments.append("naturalAlignment: \(category).naturalAlignment")
                    } else {
                        immediateArguments.append("naturalAlignment: \(instruction.sourceInstructions[0].naturalAlignment!)")
                    }
                }
                arguments.append("immediates(" + immediateArguments.joined(separator: ", ") + ")")
            }
            code += "try printInstruction(\(arguments.joined(separator: ", ")))"
            code += instruction.explicitCategory == nil ? " }\n" : "\n    }\n"
        }

        code += "}\n"

        return code
    }

    static func generateBinaryInstructionEncoder(_ instructions: InstructionSet) -> String {
        var code = """
            import WasmParser
            import WasmTypes

            /// An instruction encoder that is responsible for encoding opcodes and immediates
            /// in Wasm binary format.
            protocol BinaryInstructionEncoder: InstructionVisitor {
                /// Encodes an instruction opcode.
                mutating func encodeInstruction(_ opcode: [UInt8]) throws(VisitorError)

                // MARK: - Immediates encoding

            """

        var immediateTypes: Set<[Instruction.Immediate]> = []
        for instruction in instructions {
            guard !instruction.immediates.isEmpty else { continue }
            immediateTypes.insert(instruction.immediates)
        }
        let immediateTypesArray = immediateTypes.sorted(by: {
            if $0.count != $1.count {
                return $0.count < $1.count
            }
            for (lhs, rhs) in zip($0, $1) {
                if lhs.label != rhs.label {
                    return lhs.label < rhs.label
                }
                if lhs.type != rhs.type {
                    return lhs.type < rhs.type
                }
            }
            return false
        })
        for immediates in immediateTypesArray {
            code += "    mutating func encodeImmediates("
            code += immediates.map { i in
                "\(i.label): \(i.type)"
            }.joined(separator: ", ")
            code += ") throws(VisitorError)\n"
        }

        code += """
            }

            // BinaryInstructionEncoder implements the InstructionVisitor protocol to call the corresponding encode method.
            extension BinaryInstructionEncoder {

            """

        for instruction in instructions.categorized {
            code += "    mutating func \(instruction.visitMethodName)("
            code += instruction.associatedValues.map { i in
                if i.argumentName == i.parameterName {
                    return "\(i.parameterName): \(i.type)"
                } else {
                    return "\(i.argumentName ?? "_") \(i.parameterName): \(i.type)"
                }
            }.joined(separator: ", ")
            code += ") throws(VisitorError) {"

            var encodeInstrCall: String
            if let category = instruction.explicitCategory {
                code += "\n"
                code += "        let opcode: [UInt8]\n"
                code += "        switch \(category) {\n"
                for sourceInstruction in instruction.sourceInstructions {
                    code += "        case .\(sourceInstruction.name.enumCase): opcode = ["
                    code += sourceInstruction.opcode.map { String(format: "0x%02X", $0) }.joined(separator: ", ")
                    code += "]\n"
                }
                code += "        }\n"
                encodeInstrCall = "try encodeInstruction(opcode)"
            } else {
                let instruction = instruction.sourceInstructions[0]
                encodeInstrCall = "try encodeInstruction(["
                encodeInstrCall += instruction.opcode.map { String(format: "0x%02X", $0) }.joined(separator: ", ")
                encodeInstrCall += "])"
            }

            if instruction.immediates.isEmpty, instruction.explicitCategory == nil {
                code += " \(encodeInstrCall) "
            } else {
                code += "\n"
                code += "        \(encodeInstrCall)\n"
                if !instruction.immediates.isEmpty {
                    code += "        try encodeImmediates("
                    code += instruction.immediates.map { "\($0.label): \($0.label)" }.joined(separator: ", ")
                    code += ")\n"
                }
                code += "    "
            }

            code += "}\n"
        }

        code += "}\n"

        return code
    }

    static func generateBinaryInstructionDecoder(_ instructions: InstructionSet) -> String {
        struct Trie {
            var children: [UInt8: Trie] = [:]
            /// An instruction corresponding to this terminal trie node
            let instruction: Instruction?

            init(instruction: Instruction? = nil) {
                self.instruction = instruction
            }

            mutating func insert<S: Collection>(_ opcode: S, instruction: Instruction) where S.Element == UInt8 {
                guard let first = opcode.first else { return }
                let isTermination = opcode.count == 1
                if isTermination {
                    assert(children[first] == nil)
                    children[first] = Trie(instruction: instruction)
                } else {
                    children[first, default: Trie(instruction: nil)].insert(opcode.dropFirst(), instruction: instruction)
                }
            }
        }

        var root = Trie()
        for instruction in instructions {
            root.insert(instruction.opcode, instruction: instruction)
        }
        var code = """
        import WasmTypes

        @usableFromInline
        protocol BinaryInstructionDecoder {
            /// Current offset in the decoded Wasm binary.
            var offset: Int { get }

            /// Claim the next byte to be decoded
            @inlinable mutating func claimNextByte() throws(WasmParserError) -> UInt8

            /// Claim the opcode that follows a prefix byte, which is encoded as a `u32` in LEB128.
            @inlinable mutating func claimPrefixedOpcode() throws(WasmParserError) -> UInt32

            /// Throw an error due to unknown opcode.
            func throwUnknown(_ opcode: [UInt8]) throws(WasmParserError) -> Never

            /// Throw an error due to an unknown opcode after a prefix byte.
            func throwUnknown(prefix: UInt8, opcode: UInt32) throws(WasmParserError) -> Never

        """
        for instruction in instructions.categorized {
            guard !instruction.immediates.isEmpty else { continue }
            code += "    /// Decode \(instruction.description) immediates\n"
            code += "    @inlinable mutating func \(instruction.visitMethodName)("
            if let categoryType = instruction.categoryTypeName {
                code += "_: Instruction.\(categoryType)"
            }
            code += ") throws(WasmParserError) -> "
            if instruction.immediates.count == 1 {
                code += "\(instruction.immediates[0].type)"
            } else {
                code += "(" + instruction.immediates.map { "\($0.label): \($0.type)" }.joined(separator: ", ") + ")"
            }
            code += "\n"
        }
        code += """
        }

        """

        // Generate parseBinaryInstruction — pure parsing, returns Instruction enum
        code += """

        @inlinable
        func parseBinaryInstruction(
            decoder: inout some BinaryInstructionDecoder
        ) throws(WasmParserError) -> Instruction {
        """

        /// Whether the instruction is visited rather than returned.
        var visitsInstruction = false

        func renderVisit(_ instruction: Instruction, indent: String) {
            if !instruction.immediates.isEmpty {
                let labels = instruction.immediates.map(\.label).joined(separator: ", ")
                let types = instruction.immediates.map(\.type).joined(separator: ", ")
                let category = instruction.category == nil ? "" : ".\(instruction.name.enumCase)"
                code += "\(indent)    let (\(labels)): (\(types))\n"
                code += "\(indent)    do { (\(labels)) = try decoder.\(instruction.visitMethodName)(\(category)) } catch { throw makeError(error) }\n"
            }
            var arguments: [String] = []
            if instruction.category != nil {
                arguments.append(".\(instruction.name.enumCase)")
            }
            arguments += instruction.immediates.map { "\($0.label): \($0.label)" }
            code += "\(indent)    try visitor.\(instruction.visitMethodName)(\(arguments.joined(separator: ", ")))\n"
            code += "\(indent)    return \(instruction.name.enumCase == "end")\n"
        }

        func renderInstruction(_ instruction: Instruction, indent: String) {
            if visitsInstruction { return renderVisit(instruction, indent: indent) }
            let categorized = instructions.categorized.first(where: {
                $0.visitMethodName == instruction.visitMethodName
            })!

            if !instruction.immediates.isEmpty {
                code += "\(indent)    let ("
                code += instruction.immediates.map(\.label).joined(separator: ", ")
                code += ") = try decoder.\(instruction.visitMethodName)("
                if instruction.category != nil {
                    code += ".\(instruction.name.enumCase)"
                }
                code += ")\n"
            }

            // Build the Instruction enum value
            code += "\(indent)    return "
            if categorized.associatedValues.isEmpty {
                code += ".\(categorized.enumCaseName)\n"
            } else {
                code += ".\(categorized.enumCaseName)("
                var arguments: [(label: String?, value: String)] = []
                if instruction.category != nil {
                    arguments.append((label: nil, value: ".\(instruction.name.enumCase)"))
                }
                for immediate in instruction.immediates {
                    arguments.append((label: immediate.label, value: immediate.label))
                }
                code += arguments.map { i in
                    if let label = i.label {
                        return "\(label): \(i.value)"
                    } else {
                        return i.value
                    }
                }.joined(separator: ", ")
                code += ")\n"
            }
        }

        func opcodeByteName(_ depth: Int) -> String { "opcode\(depth)" }

        func renderClaim(_ name: String, type: String, _ method: String) -> String {
            guard visitsInstruction else { return "let \(name) = try decoder.\(method)()" }
            return "let \(name): \(type); do { \(name) = try decoder.\(method)() } catch { throw makeError(error) }"
        }

        func renderUnknown(_ arguments: String) -> String {
            let statement = "try decoder.throwUnknown(\(arguments))"
            return visitsInstruction ? "do { \(statement) } catch { throw makeError(error) }" : statement
        }

        /// Renders a switch over the raw bytes of `root`. `unknown` is the statement that
        /// rejects a byte with no instruction at `depth`.
        func renderParseSwitchCase(_ root: Trie, depth: Int, unknown: (Int) -> String) {
            let indent = String(repeating: " ", count: (depth + 1) * 4)
            let opcodeByte = opcodeByteName(depth)
            code += """

            \(indent)\(renderClaim(opcodeByte, type: "UInt8", "claimNextByte"))
            \(indent)switch \(opcodeByte) {

            """
            for (opcode, trie) in root.children.sorted(by: { $0.key < $1.key }) {
                code += "\(indent)case \(String(format: "0x%02X", opcode)):\n"
                if let instruction = trie.instruction {
                    renderInstruction(instruction, indent: indent)
                } else if depth == 0 {
                    renderPrefixedSwitchCase(trie, depth: depth + 1)
                } else {
                    renderParseSwitchCase(trie, depth: depth + 1, unknown: unknown)
                }
            }
            code += "\(indent)default:\n"
            code += "\(indent)    \(unknown(depth))\n"
            code += "\(indent)}\n"
        }

        /// Renders the switch after a prefix byte, whose opcode is a `u32` in LEB128.
        ///
        /// The opcode table spells each opcode in its shortest encoding. The binary format also
        /// allows longer ones, so the switch decodes the integer instead of matching its bytes.
        /// Bytes after the integer, such as the reserved zero of `atomic.fence`, stay raw bytes.
        func renderPrefixedSwitchCase(_ root: Trie, depth: Int) {
            func collect(_ trie: Trie, path: [UInt8], into results: inout [(bytes: [UInt8], instruction: Instruction)]) {
                for (byte, child) in trie.children {
                    if let instruction = child.instruction {
                        results.append((path + [byte], instruction))
                    } else {
                        collect(child, path: path + [byte], into: &results)
                    }
                }
            }
            var entries: [(bytes: [UInt8], instruction: Instruction)] = []
            collect(root, path: [], into: &entries)

            var terminals: [UInt32: Instruction] = [:]
            var trailing: [UInt32: Trie] = [:]
            for (bytes, instruction) in entries {
                guard let end = bytes.firstIndex(where: { $0 & 0x80 == 0 }) else {
                    fatalError("Unterminated LEB128 opcode for \(instruction.name)")
                }
                var value: UInt32 = 0
                for (index, byte) in bytes[...end].enumerated() {
                    value |= UInt32(byte & 0x7F) << (7 * index)
                }
                let encodedLength = max(1, (32 - value.leadingZeroBitCount + 6) / 7)
                assert(encodedLength == end + 1, "Opcode of \(instruction.name) is not in its shortest LEB128 encoding")
                let rest = bytes[(end + 1)...]
                if rest.isEmpty {
                    assert(terminals[value] == nil && trailing[value] == nil)
                    terminals[value] = instruction
                } else {
                    assert(terminals[value] == nil)
                    trailing[value, default: Trie()].insert(rest, instruction: instruction)
                }
            }

            let indent = String(repeating: " ", count: (depth + 1) * 4)
            let opcodeName = opcodeByteName(depth)
            let unknown = renderUnknown("prefix: \(opcodeByteName(depth - 1)), opcode: \(opcodeName)")
            code += """

            \(indent)\(renderClaim(opcodeName, type: "UInt32", "claimPrefixedOpcode"))
            \(indent)switch \(opcodeName) {

            """
            for value in Set(terminals.keys).union(trailing.keys).sorted() {
                code += "\(indent)case \(String(format: "0x%02X", value)):\n"
                if let instruction = terminals[value] {
                    renderInstruction(instruction, indent: indent)
                } else if let trie = trailing[value] {
                    renderParseSwitchCase(trie, depth: depth + 1, unknown: { _ in unknown })
                }
            }
            code += "\(indent)default:\n"
            code += "\(indent)    \(unknown)\n"
            code += "\(indent)}\n"
        }

        func renderBody() {
            renderParseSwitchCase(root, depth: 0) { depth in
                renderUnknown("[" + (0...depth).map { opcodeByteName($0) }.joined(separator: ", ") + "]")
            }
            code += "}\n"
        }
        renderBody()

        // Generate visitBinaryInstruction — the same parsing, visiting the instruction right away
        code += """

        /// Decodes the next instruction and passes it to `visitor` without building an
        /// ``Instruction`` in between. Returns whether the instruction is an `end`.
        @inlinable
        func visitBinaryInstruction<V: InstructionVisitor & ~Copyable>(
            decoder: inout some BinaryInstructionDecoder, visitor: inout V,
            makeError: (WasmParserError) -> V.VisitorError
        ) throws(V.VisitorError) -> Bool {
        """
        visitsInstruction = true
        renderBody()

        // Generate dispatchInstruction — pure dispatch to visitor
        code += """

        @inlinable
        func dispatchInstruction<V: InstructionVisitor & ~Copyable>(
            _ instruction: Instruction, to visitor: inout V
        ) throws(V.VisitorError) {
            try visitor.visit(instruction)
        }

        """

        return code
    }

    static func formatInstructionSet(_ instructions: InstructionSet) -> String {
        var json = ""
        json += "[\n"

        struct ColumnInfo {
            var header: String
            var maxWidth: Int = 0
            var value: (Instruction) -> String
        }

        var columns: [ColumnInfo] = [
            ColumnInfo(header: "Feature", value: { "\"" + $0.feature + "\"" }),
            ColumnInfo(
                header: "Name",
                value: {
                    switch $0.name {
                    case .textual(let name): return "\"" + name + "\""
                    case .withEnumCase(let name): return "{\"enumCase\": \"\(name.enumCase)\"}"
                    }
                }),
            ColumnInfo(header: "Opcode", value: {
                "[" + $0.opcode.map { "\"" + String(format: "0x%02X", $0) + "\"" }.joined(separator: ", ") + "]"
            }),
            ColumnInfo(
                header: "Immediates",
                value: { i in
                    return "["
                        + i.immediates.map { immediate in
                            if immediate.type == "MemArg", let alignment = i.naturalAlignment {
                                return "[\"\(immediate.label)\", \"\(immediate.type)\", \(alignment)]"
                            }
                            return "[\"\(immediate.label)\", \"\(immediate.type)\"]"
                        }.joined(separator: ", ") + "]"
                }),
            ColumnInfo(
                header: "Category",
                value: { i in
                    if let category = i.category {
                        return "\"" + category + "\""
                    } else {
                        return "null"
                    }
                }),
        ]
        for instruction in instructions {
            for columnIndex in columns.indices {
                var column = columns[columnIndex]
                let value = column.value(instruction)
                column.maxWidth = max(column.maxWidth, value.count)
                columns[columnIndex] = column
            }
        }

        for (index, instruction) in instructions.enumerated() {
            json += "  ["
            for (columnIndex, column) in columns.enumerated() {
                let value = column.value(instruction)
                json += value.padding(toLength: column.maxWidth, withPad: " ", startingAt: 0)
                if columnIndex != columns.count - 1 {
                    json += ", "
                }
            }

            if index == instructions.count - 1 {
                json += "]\n"
            } else {
                json += "],\n"
            }
        }
        json += "]"
        return json
    }

    static func main(args: [String]) throws {
        let sourceRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: sourceRoot.appending(path: "Utilities/Instructions.json"))
        let instructions = try JSONDecoder().decode(InstructionSet.self, from: data)

        if args.count > 1, args[1] == "format" {
            print(formatInstructionSet(instructions))
            return
        }

        let header = """
            // swift-format-ignore-file
            //// Automatically generated by Utilities/Sources/WasmGen.swift
            //// DO NOT EDIT DIRECTLY


            """

        let projectSources = ["Sources"]


        let generatedFiles = [
            GeneratedFile(
                projectSources + ["WasmParser", "InstructionVisitor.swift"],
                header + generateInstructionEnum(instructions)
                    + "\n\n"
                    + generateAnyInstructionVisitor(instructions)
                    + "\n\n"
                    + generateVisitorProtocol(instructions)
                    + "\n"
                    + generateNaturalAlignments(instructions)
            ),
            GeneratedFile(
                projectSources + ["WasmParser", "BinaryInstructionDecoder.swift"],
                header + generateBinaryInstructionDecoder(instructions)
            ),
            GeneratedFile(
                projectSources + ["WAT", "ParseTextInstruction.swift"],
                header + generateTextInstructionParser(instructions)
            ),
            GeneratedFile(
                projectSources + ["WAT", "BinaryEncoding", "BinaryInstructionEncoder.swift"],
                header + generateBinaryInstructionEncoder(instructions)
            ),
            GeneratedFile(
                projectSources + ["WAT", "Printer", "TextInstructionPrinter.swift"],
                header + generateTextInstructionPrinter(instructions)
            ),
        ]

        for file in generatedFiles {
            try file.writeIfChanged(sourceRoot: sourceRoot)
        }
    }
}

extension WasmGen {
    struct CategorizedInstruction {
        let enumCaseName: String
        let visitMethodName: String
        let description: String
        let immediates: [Instruction.Immediate]
        let explicitCategory: String?
        var sourceInstructions: [Instruction] = []

        private var categoryValue: (argumentName: String?, parameterName: String, type: String)? {
            guard let explicitCategory = explicitCategory else {
                return nil
            }
            return (argumentName: nil, parameterName: explicitCategory, type: WasmGen.pascalCase(camelCase: explicitCategory))
        }

        var categoryTypeName: String? {
            categoryValue?.type
        }

        var associatedValues: [(argumentName: String?, parameterName: String, type: String)] {
            var results: [(argumentName: String?, parameterName: String, type: String)] = []
            if var categoryValue = categoryValue {
                categoryValue.type = "Instruction.\(categoryValue.type)"
                results.append(categoryValue)
            }
            results += immediates.map { ($0.label, $0.label, $0.type) }
            return results
        }
    }
}

extension WasmGen.InstructionSet {
    var categorized: [WasmGen.CategorizedInstruction] {
        var categoryOrder: [String] = []
        var categories: [String: WasmGen.CategorizedInstruction] = [:]

        for instruction in self {
            let category = instruction.category ?? instruction.name.enumCase
            var categorized: WasmGen.CategorizedInstruction
            if let existing = categories[category] {
                categorized = existing
                assert(categorized.immediates == instruction.immediates, "Inconsistent immediates for instruction \(instruction.name.text ?? instruction.name.enumCase) in category \(category)")
            } else {
                let enumCaseName: String
                let description: String
                if let explicitCategory = instruction.category {
                    enumCaseName = explicitCategory
                    description = "`\(explicitCategory)` category"
                } else {
                    enumCaseName = instruction.name.enumCase
                    description = "`\(instruction.name.text ?? instruction.name.enumCase)`"
                }
                categorized = WasmGen.CategorizedInstruction(
                    enumCaseName: enumCaseName,
                    visitMethodName: instruction.visitMethodName, description: description,
                    immediates: instruction.immediates,
                    explicitCategory: instruction.category
                )
                categoryOrder.append(category)
            }
            categorized.sourceInstructions.append(instruction)
            categories[category] = categorized
        }

        return categoryOrder.map { categories[$0]! }
    }
}
