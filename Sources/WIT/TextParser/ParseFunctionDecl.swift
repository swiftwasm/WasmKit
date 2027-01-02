extension ResourceFunctionSyntax {
    static func parse(
        lexer: inout Lexer,
        documents: DocumentsSyntax,
        attributes: [AttributeSyntax],
        resourceName: String
    ) throws -> ResourceFunctionSyntax {
        guard let token = lexer.peek() else {
            throw ParseError(description: "`constructor` or identifier expected but got nothing")
        }
        switch token.kind {
        case .keyword(.constructor):
            try lexer.expect(.keyword(.constructor))
            try lexer.expect(.leftParen)

            let funcStart = lexer.cursor.nextIndex
            let params = try Parser.parseListTrailer(
                lexer: &lexer, end: .rightParen
            ) { docs, lexer in
                let start = lexer.cursor.nextIndex
                let name = try Identifier.parse(lexer: &lexer)
                try lexer.expect(.colon)
                let type = try TypeReprSyntax.parse(lexer: &lexer)
                return ParameterSyntax(name: name, type: type, textRange: start..<lexer.cursor.nextIndex)
            }
            let results: ResultListSyntax
            if lexer.eat(.rArrow) {
                let type = try TypeReprSyntax.parse(lexer: &lexer)
                guard case .result(let result) = type else {
                    throw ParseError(description: "constructor result must be a `result` type")
                }
                let ok: Identifier? =
                    switch result.ok {
                    case .name(let name), .handle(.own(let name)): name
                    default: nil
                    }
                guard ok?.text == resourceName else {
                    throw ParseError(description: "`ok` type of constructor result must be `\(resourceName)`")
                }
                results = .anon(type)
            } else {
                results = .named([])
            }
            try lexer.expect(.semicolon)
            return .constructor(
                .init(
                    syntax: NamedFunctionSyntax(
                        documents: documents,
                        attributes: attributes,
                        name: Identifier(text: "constructor", textRange: token.textRange),
                        function: FunctionSyntax(
                            parameters: params,
                            results: results,
                            isAsync: false,
                            textRange: funcStart..<lexer.cursor.nextIndex
                        )
                    )
                )
            )
        case .explicitId, .id:
            let name = try Identifier.parse(lexer: &lexer)
            try lexer.expect(.colon)
            let ctor: (SyntaxNode<NamedFunctionSyntax>) -> ResourceFunctionSyntax
            if lexer.eat(.keyword(.static)) {
                ctor = ResourceFunctionSyntax.static
            } else {
                ctor = ResourceFunctionSyntax.method
            }
            let function = try FunctionSyntax.parse(lexer: &lexer)
            try lexer.expect(.semicolon)
            return ctor(
                .init(
                    syntax:
                        NamedFunctionSyntax(
                            documents: documents,
                            attributes: attributes,
                            name: name,
                            function: function
                        )
                )
            )
        default:
            throw ParseError(description: "`constructor` or identifier expected but got \(token.kind)")
        }
    }
}

extension FunctionSyntax {
    static func parse(lexer: inout Lexer) throws -> FunctionSyntax {
        func parseParameters(lexer: inout Lexer, leftParen: Bool) throws -> ParameterList {
            if leftParen {
                try lexer.expect(.leftParen)
            }
            return try Parser.parseListTrailer(lexer: &lexer, end: .rightParen) { docs, lexer in
                let start = lexer.cursor.nextIndex
                let name = try Identifier.parse(lexer: &lexer)
                try lexer.expect(.colon)
                let type = try TypeReprSyntax.parse(lexer: &lexer)
                return ParameterSyntax(name: name, type: type, textRange: start..<lexer.cursor.nextIndex)
            }
        }

        let start = lexer.cursor.nextIndex
        let isAsync = lexer.eat(.keyword(.async))
        try lexer.expect(.keyword(.func))
        let params = try parseParameters(lexer: &lexer, leftParen: true)
        let results: ResultListSyntax
        if lexer.eat(.rArrow) {
            if lexer.eat(.leftParen) {
                results = .named(try parseParameters(lexer: &lexer, leftParen: false))
            } else {
                results = try .anon(TypeReprSyntax.parse(lexer: &lexer))
            }
        } else {
            results = .named([])
        }

        return FunctionSyntax(parameters: params, results: results, isAsync: isAsync, textRange: start..<lexer.cursor.nextIndex)
    }
}

extension NamedFunctionSyntax {
    static func parse(lexer: inout Lexer, documents: DocumentsSyntax, attributes: [AttributeSyntax] = []) throws -> SyntaxNode<NamedFunctionSyntax> {
        let name = try Identifier.parse(lexer: &lexer)
        try lexer.expect(.colon)
        let function = try FunctionSyntax.parse(lexer: &lexer)
        try lexer.expect(.semicolon)
        return .init(syntax: NamedFunctionSyntax(documents: documents, attributes: attributes, name: name, function: function))
    }
}
