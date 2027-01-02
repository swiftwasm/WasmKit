extension SourceFileSyntax {
    static func parse(lexer: inout Lexer, fileName: String) throws -> SyntaxNode<SourceFileSyntax> {
        var packageId: PackageNameSyntax?
        if lexer.peek()?.kind == .keyword(.package) {
            packageId = try PackageNameSyntax.parse(lexer: &lexer)
            try lexer.expect(.semicolon)
        }

        var items: [ASTItemSyntax] = []
        while !lexer.isEOF {
            let docs = try DocumentsSyntax.parse(lexer: &lexer)
            let item = try ASTItemSyntax.parse(lexer: &lexer, documents: docs)
            items.append(item)
        }

        return .init(syntax: SourceFileSyntax(fileName: fileName, packageId: packageId, items: items))
    }
}

extension PackageNameSyntax {
    static func parse(lexer: inout Lexer) throws -> PackageNameSyntax {
        try lexer.expect(.keyword(.package))
        let namespace = try Identifier.parse(lexer: &lexer)
        try lexer.expect(.colon)
        let name = try Identifier.parse(lexer: &lexer)
        let version = try lexer.eat(.at) ? Version.parse(lexer: &lexer) : nil
        let rangeStart = namespace.textRange.lowerBound
        let rangeEnd = (version?.textRange ?? name.textRange).upperBound
        return PackageNameSyntax(namespace: namespace, name: name, version: version, textRange: rangeStart..<rangeEnd)
    }
}

extension Identifier {
    static func parse(lexer: inout Lexer) throws -> Identifier {
        guard let token = lexer.lex() else {
            throw ParseError(description: "an identifier expected but got nothing")
        }
        return try parse(token: token, lexer: lexer)
    }

    /// Parses an identifier from `token`, which `lexer` has already consumed.
    static func parse(token: Lexer.Lexeme, lexer: Lexer) throws -> Identifier {
        let text: String
        switch token.kind {
        case .id:
            text = lexer.parseText(in: token.textRange)
        case .explicitId:
            text = lexer.parseExplicitIdentifier(in: token.textRange)
        default:
            throw ParseError(description: "an identifier expected but got \(token.kind)")
        }

        try validate(text: text)
        return Identifier(text: text, textRange: token.textRange)
    }

    /// Throws unless `text` follows wasm-tools' identifier grammar.
    private static func validate(text: String) throws {
        func invalid(_ reason: String) -> ParseError {
            ParseError(description: "invalid WIT identifier '\(text)': \(reason)")
        }
        guard let firstChar = text.first else { throw invalid("empty identifier") }
        guard firstChar.isASCIILetter else { throw invalid("must start with an ASCII letter") }
        for word in text.split(separator: "-", omittingEmptySubsequences: false) {
            guard !word.isEmpty else { throw invalid("identifiers must have characters between '-'s") }
            var wordIsUpper: Bool?
            for ch in word {
                if ch.isASCIIDigit { continue }
                let isUpper: Bool
                if ch.isASCIIUppercase {
                    isUpper = true
                } else if ch.isASCIILowercase {
                    isUpper = false
                } else {
                    throw invalid("word '\(word)' contains an invalid character")
                }
                if let prior = wordIsUpper {
                    guard prior == isUpper else { throw invalid("word '\(word)' mixes letter cases") }
                } else {
                    wordIsUpper = isUpper
                }
            }
        }
    }
}

extension Character {
    fileprivate var isASCIILowercase: Bool { self >= "a" && self <= "z" }
    fileprivate var isASCIIUppercase: Bool { self >= "A" && self <= "Z" }
    fileprivate var isASCIILetter: Bool { isASCIILowercase || isASCIIUppercase }
    fileprivate var isASCIIDigit: Bool { self >= "0" && self <= "9" }
}

extension Version {
    static func parse(lexer: inout Lexer) throws -> Version {

        // Parse semantic version: https://semver.org
        let (major, start) = try parseNumericIdentifier(lexer: &lexer)
        try lexer.expect(.period)
        let (minor, _) = try parseNumericIdentifier(lexer: &lexer)
        try lexer.expect(.period)
        let (patch, _) = try parseNumericIdentifier(lexer: &lexer)

        let prerelease = try parseMetaIdentifier(lexer: &lexer, prefix: .minus, acceptLeadingZero: false)
        let buildMetadata = try parseMetaIdentifier(lexer: &lexer, prefix: .plus, acceptLeadingZero: true)

        return Version(
            major: major, minor: minor, patch: patch,
            prerelease: prerelease, buildMetadata: buildMetadata,
            textRange: start.lowerBound..<lexer.cursor.nextIndex
        )

        func parseNumericIdentifier(lexer: inout Lexer) throws -> (Int, TextRange) {
            let token = try lexer.expect(.integer)
            let text = lexer.parseText(in: token.textRange)
            if text.hasPrefix("0"), text.count > 1 {
                throw ParseError(description: "leading zero not accepted")
            }
            // integer token contains only digits and it's guaranteed to be parsable by `Int.init`
            let value = Int(text)!
            return (value, token.textRange)
        }

        func parseAlphanumericIdentifier(lexer: inout Lexer) throws {
            while lexer.eat(.integer) || lexer.eat(.id) || lexer.eat(.minus) {}
        }

        func parseDigits(lexer: inout Lexer) throws {
            try lexer.expect(.integer)
        }

        func parseIdentifier(lexer: inout Lexer, acceptLeadingZero: Bool) throws {
            guard let firstToken = lexer.peek() else {
                throw ParseError(description: "expected an identifier token")
            }

            switch firstToken.kind {
            case .integer:
                if acceptLeadingZero {
                    // <alphanumeric identifier> or <numeric identifier>
                    try parseDigits(lexer: &lexer)
                } else {
                    // <numeric identifier>
                    _ = try parseNumericIdentifier(lexer: &lexer)
                }
                // Consume rest of alphanumeric tokens for the case when
                // it starts with integer
                fallthrough
            case .id, .minus:  // <alphanumeric identifier>
                try parseAlphanumericIdentifier(lexer: &lexer)
            default:
                throw ParseError(description: "an id or integer for pre-release id expected")
            }
        }

        func parseMetaIdentifier(lexer: inout Lexer, prefix: TokenKind, acceptLeadingZero: Bool) throws -> String? {
            guard lexer.eat(prefix) else { return nil }
            let start = lexer.cursor.nextIndex
            func buildResultText(_ lexer: inout Lexer) -> String {
                return lexer.parseText(in: start..<lexer.cursor.nextIndex)
            }

            try parseIdentifier(lexer: &lexer, acceptLeadingZero: acceptLeadingZero)

            while true {
                // If there's no trailing period, then this identifier is
                // done.
                guard lexer.eat(.period) else {
                    return buildResultText(&lexer)
                }

                try parseIdentifier(lexer: &lexer, acceptLeadingZero: acceptLeadingZero)
            }
        }
    }
}

extension ASTItemSyntax {
    static func parse(
        lexer: inout Lexer, documents: DocumentsSyntax
    ) throws -> ASTItemSyntax {
        let attributes = try AttributeSyntax.parseItems(lexer: &lexer)
        switch lexer.peek()?.kind {
        case .keyword(.interface):
            return try .interface(
                InterfaceSyntax.parse(
                    lexer: &lexer, documents: documents, attributes: attributes
                ))
        case .keyword(.world):
            return try .world(
                WorldSyntax.parse(
                    lexer: &lexer, documents: documents, attributes: attributes
                ))
        case .keyword(.use):
            guard attributes.isEmpty else {
                throw ParseError(description: "attributes not allowed on top-level use")
            }
            return try .use(.init(syntax: .parse(lexer: &lexer, documents: documents)))
        default:
            throw ParseError(description: "`world`, `interface` or `use` expected")
        }
    }
}

extension TopLevelUseSyntax {
    static func parse(lexer: inout Lexer, documents: DocumentsSyntax) throws -> TopLevelUseSyntax {
        try lexer.expect(.keyword(.use))
        let item = try UsePathSyntax.parse(lexer: &lexer)
        var asName: Identifier?
        if lexer.eat(.keyword(.as)) {
            asName = try .parse(lexer: &lexer)
        }
        try lexer.expect(.semicolon)
        return TopLevelUseSyntax(item: item, asName: asName)
    }
}

extension UseSyntax {
    static func parse(lexer: inout Lexer, attributes: [AttributeSyntax] = []) throws -> SyntaxNode<UseSyntax> {
        try lexer.expect(.keyword(.use))
        let from = try UsePathSyntax.parse(lexer: &lexer)
        try lexer.expect(.period)
        try lexer.expect(.leftBrace)

        var names: [UseNameSyntax] = []
        while !lexer.eat(.rightBrace) {
            var name = try UseNameSyntax(name: .parse(lexer: &lexer))
            if lexer.eat(.keyword(.as)) {
                name.asName = try .parse(lexer: &lexer)
            }
            names.append(name)
            if !lexer.eat(.comma) {
                try lexer.expect(.rightBrace)
                break
            }
        }
        try lexer.expect(.semicolon)
        return .init(syntax: UseSyntax(attributes: attributes, from: from, names: names))
    }
}

extension UsePathSyntax {
    static func parse(lexer: inout Lexer) throws -> UsePathSyntax {
        let id = try Identifier.parse(lexer: &lexer)
        if lexer.eat(.colon) {
            let namespace = id
            let pkgName = try Identifier.parse(lexer: &lexer)
            try lexer.expect(.slash)
            let name = try Identifier.parse(lexer: &lexer)
            let version = lexer.eat(.at) ? try Version.parse(lexer: &lexer) : nil
            return .package(
                id: PackageNameSyntax(
                    namespace: namespace, name: pkgName, version: version,
                    textRange: namespace.textRange.lowerBound..<pkgName.textRange.upperBound
                ),
                name: name
            )
        } else {
            return .id(id)
        }
    }
}

extension DocumentsSyntax {
    static func parse(lexer: inout Lexer) throws -> DocumentsSyntax {
        var comments: [String] = []
        var copy = lexer
        while let token = copy.rawLex() {
            switch token.kind {
            case .whitespace: continue
            case .comment:
                comments.append(lexer.parseText(in: token.textRange))
            default:
                return DocumentsSyntax(comments: comments)
            }
            lexer = copy  // consume comments for real
        }
        return DocumentsSyntax(comments: comments)
    }
}

extension AttributeSyntax {
    static func parseItems(lexer: inout Lexer) throws -> [AttributeSyntax] {
        var items: [AttributeSyntax] = []
        var ids: [Identifier] = []
        while lexer.eat(.at) {
            let id = try Identifier.parse(lexer: &lexer)
            let item: AttributeSyntax
            switch id.text {
            case "since": item = .since(try .parse(lexer: &lexer, id: id))
            case "unstable": item = .unstable(try .parse(lexer: &lexer, id: id))
            case "deprecated": item = .deprecated(try .parse(lexer: &lexer, id: id))
            default:
                throw ParseError(description: "Unexpected attribute: \(id.text)")
            }
            items.append(item)
            ids.append(id)
        }
        var hasSince = false
        var hasUnstable = false
        var hasDeprecated = false
        for (item, id) in zip(items, ids) {
            let isRepeated: Bool
            switch item {
            case .since: (isRepeated, hasSince) = (hasSince, true)
            case .unstable: (isRepeated, hasUnstable) = (hasUnstable, true)
            case .deprecated: (isRepeated, hasDeprecated) = (hasDeprecated, true)
            }
            if isRepeated {
                throw ParseError(description: "cannot specify @\(id.text) twice")
            }
        }
        if hasSince && hasUnstable {
            throw ParseError(description: "cannot specify both @since and @unstable")
        }
        if hasDeprecated && !hasSince && !hasUnstable {
            throw ParseError(description: "cannot specify both @deprecated without @since or @unstable")
        }
        return items
    }
}

extension SinceAttributeSyntax {
    static func parse(lexer: inout Lexer, id: Identifier) throws -> SinceAttributeSyntax {
        try lexer.expect(.leftParen)
        try lexer.expectIdentifier("version")
        try lexer.expect(.equals)
        let version = try Version.parse(lexer: &lexer)
        try lexer.expect(.rightParen)
        return SinceAttributeSyntax(
            version: version,
            textRange: id.textRange.lowerBound..<lexer.cursor.nextIndex
        )
    }
}

extension UnstableAttributeSyntax {
    static func parse(lexer: inout Lexer, id: Identifier) throws -> UnstableAttributeSyntax {
        try lexer.expect(.leftParen)
        try lexer.expectIdentifier("feature")
        try lexer.expect(.equals)
        let feature = try Identifier.parse(lexer: &lexer)
        try lexer.expect(.rightParen)
        return UnstableAttributeSyntax(
            textRange: id.textRange.lowerBound..<lexer.cursor.nextIndex,
            feature: feature
        )
    }
}

extension DeprecatedAttributeSyntax {
    static func parse(lexer: inout Lexer, id: Identifier) throws -> DeprecatedAttributeSyntax {
        try lexer.expect(.leftParen)
        try lexer.expectIdentifier("version")
        try lexer.expect(.equals)
        let version = try Version.parse(lexer: &lexer)
        try lexer.expect(.rightParen)
        return DeprecatedAttributeSyntax(
            textRange: id.textRange.lowerBound..<lexer.cursor.nextIndex,
            version: version
        )
    }
}
