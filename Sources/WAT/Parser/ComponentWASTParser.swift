#if ComponentModel

    import ComponentModel
    import WasmParser
    import WasmTypes

    // MARK: - Component WAST Directive Types

    /// A directive in a Component WAST script.
    /// Mirrors WASTDirective but for Component Model.
    package enum ComponentWASTDirective {
        /// A component definition
        case component(ComponentDirective)

        /// A component definition template
        /// Syntax: (component definition $name? ...body...)
        case componentDefinition(id: String?, component: ComponentDirective)

        /// Instantiate a previously defined component template
        /// Syntax: (component instance $id? $componentRef?)
        case componentInstance(id: String?, componentRef: String?)

        /// Assert that a component is invalid (fails validation)
        /// Example: (assert_invalid (component ...) "error message")
        case assertInvalid(component: ComponentDirective, message: String)

        /// Assert that a component is malformed (fails parsing)
        /// Example: (assert_malformed (component quote "...") "error message")
        case assertMalformed(component: ComponentDirective, message: String)

        /// Assert that a component fails during linking/instantiation
        /// Example: (assert_unlinkable (component ...) "error message")
        case assertUnlinkable(component: ComponentDirective, message: String)

        /// Assert that invoking a function returns expected values
        /// Example: (assert_return (invoke "func" (u32.const 1)) (bool.const true))
        case assertReturn(execute: ComponentWASTExecute, results: [ComponentValue])

        /// Assert that invoking a function traps
        /// Example: (assert_trap (invoke "func") "trap message")
        case assertTrap(execute: ComponentWASTExecute, message: String)

        /// Register a component with a name for later use
        /// Example: (register "name" $id)
        case register(name: String, componentId: String?)

        /// Invoke a component function
        /// Example: (invoke "func" (u32.const 42))
        case invoke(ComponentWASTInvoke)
    }

    /// A component representation in "(component ...)" form in WAST.
    package struct ComponentDirective {
        /// The source of the component
        package let source: ComponentSource
        /// The name of the component specified in $id form
        package let id: String?
        /// The location of the component in the source
        package let location: Location
    }

    /// The source of a component in WAST.
    package enum ComponentSource {
        /// A parsed Component WAT
        case text(ComponentWatParser.ComponentDef)
        /// A text form of Component WAT (quoted strings)
        case quote([UInt8])
        /// A binary form of WebAssembly component
        case binary([UInt8])
    }

    /// Component-level execution in WAST.
    package enum ComponentWASTExecute {
        /// Invoke a component function
        case invoke(ComponentWASTInvoke)
        /// Get a component export value
        case get(component: String?, exportName: String)
        /// Instantiate a component (used in assert_trap to test instantiation failures)
        case component(ComponentDirective)
    }

    /// A component function invocation in WAST.
    package struct ComponentWASTInvoke {
        /// Optional component name (if not specified, use current component)
        package let component: String?
        /// The function name to invoke
        package let name: String
        /// Arguments to pass to the function (reuses ComponentValue from ComponentModel)
        package let args: [ComponentValue]
    }

    // MARK: - ComponentWASTParser

    /// A parser for Component WAST format.
    /// Similar to WASTParser but for Component Model scripts.
    package struct ComponentWASTParser {
        var parser: Parser
        let features: WasmFeatureSet

        package init(_ input: String, features: WasmFeatureSet) {
            self.parser = Parser(input)
            self.features = features
        }

        // MARK: - Main Entry Point

        /// Saved parser state before the current directive, for error recovery
        private var savedParserBeforeDirective: Parser?

        /// Parse the next directive in the Component WAST script.
        package mutating func nextDirective() throws(WatParserError) -> ComponentWASTDirective? {
            guard (try parser.peek(.leftParen)) != nil else { return nil }
            savedParserBeforeDirective = parser  // Save state before consuming opening paren
            try parser.consume()
            guard try ComponentWASTDirective.peek(wastParser: self) else {
                if try peekComponentField() {
                    // Parse inline component, which doesn't include surrounding (component)
                    let location = savedParserBeforeDirective!.lexer.location()
                    let componentParser = ComponentWatParser(features: features)
                    var parserCopy = savedParserBeforeDirective!
                    let componentDef = try componentParser.parse(&parserCopy)
                    parser = parserCopy
                    savedParserBeforeDirective = nil
                    // Note: ComponentWatParser.parse() already consumes the closing )
                    return .component(
                        ComponentDirective(
                            source: .text(componentDef),
                            id: nil,
                            location: location
                        ))
                }
                throw WatParserError("unexpected component wast directive token", location: parser.lexer.location())
            }
            let directive = try ComponentWASTDirective.parse(wastParser: &self)
            savedParserBeforeDirective = nil
            return directive
        }

        /// Skip the current directive after an error.
        /// Call this after catching an error from `nextDirective()`.
        /// This restores to before the directive and skips the entire paren block.
        package mutating func skipCurrentDirective() {
            // Restore to the saved position (before the directive's opening paren)
            if let saved = savedParserBeforeDirective {
                parser = saved
                savedParserBeforeDirective = nil
            }
            // Now skip the entire paren block
            guard (try? parser.peek(.leftParen)) != nil else { return }
            _ = try? parser.consume()  // consume the opening (
            var depth = 1
            while depth > 0 {
                guard let token = try? parser.consume() else { return }
                switch token.kind {
                case .leftParen:
                    depth += 1
                case .rightParen:
                    depth -= 1
                default:
                    break
                }
            }
        }

        // MARK: - Helper Methods

        private func peekComponentField() throws(WatParserError) -> Bool {
            guard let keyword = try parser.peekKeyword() else { return false }
            switch keyword {
            case "core", "type", "func", "import", "export", "instance", "alias", "canon":
                return true
            default:
                return false
            }
        }

        mutating func parens<T>(_ body: (inout ComponentWASTParser) throws(WatParserError) -> T) throws(WatParserError) -> T {
            try parser.expect(.leftParen)
            let result = try body(&self)
            return result
        }

        // MARK: - Component Value Parsing

        mutating func parseConstValues() throws(WatParserError) -> [ComponentValue] {
            var values: [ComponentValue] = []
            while try parser.peek(.leftParen) != nil {
                values.append(try parseConstValue())
            }
            return values
        }

        private mutating func parseConstValue() throws(WatParserError) -> ComponentValue {
            try parser.expect(.leftParen)
            let value = try parseConstValueBody()
            try parser.expect(.rightParen)
            return value
        }

        private mutating func parseOptionalConstValue() throws(WatParserError) -> ComponentValue? {
            guard try parser.peek(.leftParen) != nil else { return nil }
            return try parseConstValue()
        }

        /// Parses a const value without its parentheses, such as `u8.const 1`, the form a `record.const` field holds.
        private mutating func parseConstValueBody() throws(WatParserError) -> ComponentValue {
            let keyword = try parser.expectKeyword()
            switch keyword {
            case "u8.const": return .u8(try parser.expectUnsignedInt(UInt8.self))
            case "u16.const": return .u16(try parser.expectUnsignedInt(UInt16.self))
            case "u32.const": return .u32(try parser.expectUnsignedInt(UInt32.self))
            case "u64.const": return .u64(try parser.expectUnsignedInt(UInt64.self))
            case "s8.const": return .s8(try parser.expectSignedInt(fromBitPattern: Int8.init(bitPattern:)))
            case "s16.const": return .s16(try parser.expectSignedInt(fromBitPattern: Int16.init(bitPattern:)))
            case "s32.const": return .s32(try parser.expectSignedInt(fromBitPattern: Int32.init(bitPattern:)))
            case "s64.const": return .s64(try parser.expectSignedInt(fromBitPattern: Int64.init(bitPattern:)))
            case "bool.const":
                switch try parser.expectKeyword() {
                case "true": return .bool(true)
                case "false": return .bool(false)
                default: throw WatParserError("expected 'true' or 'false'", location: parser.lexer.location())
                }
            case "float32.const", "f32.const":
                if try takeNaNPattern() { return .float32(Float(bitPattern: 0x7FC0_0000)) }
                return .float32(Float(bitPattern: try parser.expectFloat32().bitPattern))
            case "float64.const", "f64.const":
                if try takeNaNPattern() { return .float64(Double(bitPattern: 0x7FF8_0000_0000_0000)) }
                return .float64(Double(bitPattern: try parser.expectFloat64().bitPattern))
            case "char.const":
                let str = try parser.expectString()
                guard let scalar = str.unicodeScalars.first, str.unicodeScalars.count == 1 else {
                    throw WatParserError("char.const expects a single character", location: parser.lexer.location())
                }
                return .char(scalar)
            case "str.const": return .string(try parser.expectString())
            case "list.const": return .list(try parseConstValues())
            case "tuple.const": return .tuple(try parseConstValues())
            case "record.const":
                var fields: [(name: String, value: ComponentValue)] = []
                while try parser.take(.leftParen) {
                    try parser.expectKeyword("field")
                    let name = try parser.expectString()
                    fields.append((name: name, value: try parseConstValueBody()))
                    try parser.expect(.rightParen)
                }
                return .record(fields)
            case "flags.const":
                var labels: Set<String> = []
                while let token = try parser.peek(), case .string = token.kind {
                    labels.insert(try parser.expectString())
                }
                return .flags(labels)
            case "variant.const":
                let caseName = try parser.expectString()
                return .variant(caseName: caseName, payload: try parseOptionalConstValue())
            case "enum.const": return .enum(try parser.expectString())
            case "option.some":
                guard let payload = try parseOptionalConstValue() else {
                    throw WatParserError("option.some expects a payload value", location: parser.lexer.location())
                }
                return .option(payload)
            case "option.none": return .option(nil)
            case "result.ok": return .resultOk(try parseOptionalConstValue())
            case "result.err": return .resultErr(try parseOptionalConstValue())
            default:
                throw WatParserError("unexpected component const value '\(keyword)'", location: parser.lexer.location())
            }
        }

        private mutating func takeNaNPattern() throws(WatParserError) -> Bool {
            if try parser.takeKeyword("nan:canonical") { return true }
            return try parser.takeKeyword("nan:arithmetic")
        }
    }

    // MARK: - Directive Parsing

    extension ComponentWASTDirective {
        static func peek(wastParser: ComponentWASTParser) throws(WatParserError) -> Bool {
            guard let keyword = try wastParser.parser.peekKeyword() else { return false }
            return keyword.starts(with: "assert_")
                || keyword == "component"
                || keyword == "register"
                || keyword == "invoke"
        }

        /// Parse a directive in a Component WAST script from "keyword ...)" form.
        /// Leading left parenthesis is already consumed.
        static func parse(wastParser: inout ComponentWASTParser) throws(WatParserError) -> ComponentWASTDirective {
            let keyword = try wastParser.parser.peekKeyword()
            switch keyword {
            case "component":
                var lookahead = wastParser.parser
                try lookahead.expectKeyword("component")
                if let subKeyword = try lookahead.peekKeyword() {
                    if subKeyword == "definition" {
                        let location = wastParser.parser.lexer.location()
                        try wastParser.parser.expectKeyword("component")
                        try wastParser.parser.expectKeyword("definition")
                        let id = try wastParser.parser.takeId()
                        let source = try ComponentSource.parse(wastParser: &wastParser, id: id)
                        return .componentDefinition(
                            id: id?.value,
                            component: ComponentDirective(
                                source: source,
                                id: id?.value,
                                location: location
                            )
                        )
                    } else if subKeyword == "instance" {
                        try wastParser.parser.expectKeyword("component")
                        try wastParser.parser.expectKeyword("instance")
                        let id = try wastParser.parser.takeId()
                        let componentRef = try wastParser.parser.takeId()
                        try wastParser.parser.expect(.rightParen)
                        return .componentInstance(id: id?.value, componentRef: componentRef?.value)
                    }
                }
                return .component(try ComponentDirective.parse(wastParser: &wastParser))

            case "assert_invalid":
                try wastParser.parser.consume()
                let component = try wastParser.parens { wp throws(WatParserError) in
                    try ComponentDirective.parse(wastParser: &wp)
                }
                let message = try wastParser.parser.expectString()
                try wastParser.parser.expect(.rightParen)
                return .assertInvalid(component: component, message: message)

            case "assert_malformed":
                try wastParser.parser.consume()
                let component = try wastParser.parens { wp throws(WatParserError) in
                    try ComponentDirective.parse(wastParser: &wp)
                }
                let message = try wastParser.parser.expectString()
                try wastParser.parser.expect(.rightParen)
                return .assertMalformed(component: component, message: message)

            case "assert_unlinkable":
                try wastParser.parser.consume()
                let component = try wastParser.parens { wp throws(WatParserError) in
                    try ComponentDirective.parse(wastParser: &wp)
                }
                let message = try wastParser.parser.expectString()
                try wastParser.parser.expect(.rightParen)
                return .assertUnlinkable(component: component, message: message)

            case "assert_return":
                try wastParser.parser.consume()
                let execute = try wastParser.parens { wp throws(WatParserError) in
                    try ComponentWASTExecute.parse(wastParser: &wp)
                }
                let results = try wastParser.parseConstValues()
                try wastParser.parser.expect(.rightParen)
                return .assertReturn(execute: execute, results: results)

            case "assert_trap":
                try wastParser.parser.consume()
                let execute = try wastParser.parens { wp throws(WatParserError) in
                    try ComponentWASTExecute.parse(wastParser: &wp)
                }
                let message = try wastParser.parser.expectString()
                try wastParser.parser.expect(.rightParen)
                return .assertTrap(execute: execute, message: message)

            case "register":
                try wastParser.parser.consume()
                let name = try wastParser.parser.expectString()
                let componentId = try wastParser.parser.takeId()
                try wastParser.parser.expect(.rightParen)
                return .register(name: name, componentId: componentId?.value)

            case "invoke":
                let invoke = try ComponentWASTInvoke.parse(wastParser: &wastParser)
                return .invoke(invoke)

            case let keyword?:
                throw WatParserError(
                    "unexpected component wast directive \(keyword)",
                    location: wastParser.parser.lexer.location()
                )
            case nil:
                throw WatParserError("unexpected eof", location: wastParser.parser.lexer.location())
            }
        }
    }

    // MARK: - ComponentDirective Parsing

    extension ComponentDirective {
        static func parse(wastParser: inout ComponentWASTParser) throws(WatParserError) -> ComponentDirective {
            let location = wastParser.parser.lexer.location()
            try wastParser.parser.expectKeyword("component")
            let id = try wastParser.parser.takeId()
            let source = try ComponentSource.parse(wastParser: &wastParser, id: id)
            return ComponentDirective(source: source, id: id?.value, location: location)
        }
    }

    extension ComponentSource {
        static func parse(wastParser: inout ComponentWASTParser, id: Name?) throws(WatParserError) -> ComponentSource {
            if let rawSource = try wastParser.parser.parseBinaryOrQuote() {
                switch rawSource {
                case .binary(let bytes): return .binary(bytes)
                case .quote(let bytes): return .quote(bytes)
                }
            }

            // Parse as text component using ComponentWatParser
            // Note: `(component $id?` has already been consumed, so we use parseComponentBody
            let componentParser = ComponentWatParser(features: wastParser.features)
            let componentDef = try componentParser.parseComponentBody(&wastParser.parser, id: id)
            return .text(componentDef)
        }
    }

    // MARK: - ComponentWASTExecute Parsing

    extension ComponentWASTExecute {
        static func parse(wastParser: inout ComponentWASTParser) throws(WatParserError) -> ComponentWASTExecute {
            let keyword = try wastParser.parser.peekKeyword()
            switch keyword {
            case "invoke":
                return .invoke(try ComponentWASTInvoke.parse(wastParser: &wastParser))
            case "get":
                try wastParser.parser.consume()
                let component = try wastParser.parser.takeId()
                let exportName = try wastParser.parser.expectString()
                try wastParser.parser.expect(.rightParen)
                return .get(component: component?.value, exportName: exportName)
            case "component":
                // Parse a component definition for assert_trap (instantiation trap testing)
                return .component(try ComponentDirective.parse(wastParser: &wastParser))
            case let keyword?:
                throw WatParserError(
                    "unexpected component wast execute \(keyword)",
                    location: wastParser.parser.lexer.location()
                )
            case nil:
                throw WatParserError("unexpected eof", location: wastParser.parser.lexer.location())
            }
        }
    }

    // MARK: - ComponentWASTInvoke Parsing

    extension ComponentWASTInvoke {
        static func parse(wastParser: inout ComponentWASTParser) throws(WatParserError) -> ComponentWASTInvoke {
            try wastParser.parser.expectKeyword("invoke")
            let component = try wastParser.parser.takeId()
            let name = try wastParser.parser.expectString()
            let args = try wastParser.parseConstValues()
            try wastParser.parser.expect(.rightParen)
            return ComponentWASTInvoke(component: component?.value, name: name, args: args)
        }
    }

#endif
