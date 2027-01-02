import Testing

@testable import WIT

@Suite
struct ParseTopTests {

    @Test func aSTEmpty() throws {
        var lexer = Lexer(cursor: .init(input: ""))
        let ast = try SourceFileSyntax.parse(lexer: &lexer)
        #expect(ast.packageId == nil)
        #expect(ast.items.count == 0)
    }

    @Test func aSTEndingWithNewline() throws {
        var lexer = Lexer(cursor: .init(input: "\n"))
        let ast = try SourceFileSyntax.parse(lexer: &lexer)
        #expect(ast.packageId == nil)
        #expect(ast.items.count == 0)
    }

    @Test func aSTWithPackageId() throws {
        var lexer = Lexer(cursor: .init(input: "package foo:bar;"))
        let ast = try SourceFileSyntax.parse(lexer: &lexer)
        #expect(ast.packageId != nil)
    }

    @Test func aSTWithItem() throws {
        var lexer = Lexer(
            cursor: .init(
                input: """
                    interface x {}
                    world y {}
                    use z;
                    """))
        let ast = try SourceFileSyntax.parse(lexer: &lexer)
        #expect(ast.items.count == 3)
    }

    @Test func aSTWithInvalidItem() throws {
        var lexer = Lexer(cursor: .init(input: "."))
        #expect(throws: (any Error).self) {
            try SourceFileSyntax.parse(lexer: &lexer)
        }
    }

    func parsePackageName(_ text: String) throws -> PackageNameSyntax {
        var lexer = Lexer(cursor: .init(input: text))
        return try PackageNameSyntax.parse(lexer: &lexer)
    }

    @Test func packageName() throws {
        let packageId = try parsePackageName("package foo:bar")
        #expect(packageId.namespace.text == "foo")
        #expect(packageId.name.text == "bar")
    }

    @Test func packageNameWithVersion() throws {
        let packageId = try parsePackageName("package foo:bar@1.0.0")
        #expect(packageId.namespace.text == "foo")
        #expect(packageId.name.text == "bar")
    }

    @Test func identifier() throws {
        var lexer = Lexer(cursor: .init(input: "xyz"))
        let id = try Identifier.parse(lexer: &lexer)
        #expect(id.text == "xyz")
    }

    @Test func identifierEmpty() throws {
        var lexer = Lexer(cursor: .init(input: ""))
        #expect(throws: (any Error).self) {
            try Identifier.parse(lexer: &lexer)
        }
    }

    @Test func identifierExplicit() throws {
        var lexer = Lexer(cursor: .init(input: "%abcd"))
        let id = try Identifier.parse(lexer: &lexer)
        #expect(id.text == "abcd")
    }

    @Test func identifierWithInvalidToken() throws {
        var lexer = Lexer(cursor: .init(input: "."))
        #expect(throws: (any Error).self) {
            try Identifier.parse(lexer: &lexer)
        }
    }

    @Test func documents() throws {
        var lexer = Lexer(
            cursor: .init(
                input: """
                    // comment here
                    /* multi-line
                    comment */
                    """))
        let docs = try DocumentsSyntax.parse(lexer: &lexer)
        #expect(docs.comments.count == 2)
        #expect(
            docs.comments == [
                "// comment here\n",
                """
                /* multi-line
                comment */
                """,
            ])
    }

    @Test func documentsEmpty() throws {
        var lexer = Lexer(cursor: .init(input: ""))
        let docs = try DocumentsSyntax.parse(lexer: &lexer)
        #expect(docs.comments.count == 0)
    }

    @Test func topLevelUseAs() throws {
        var lexer = Lexer(cursor: .init(input: "use abc as xyz;"))
        let use = try TopLevelUseSyntax.parse(lexer: &lexer, documents: .init(comments: []))
        #expect(use.item.name.text == "abc")
        #expect(use.asName?.text == "xyz")
    }

    @Test func use() throws {
        var lexer = Lexer(cursor: .init(input: "use abc.{x, y, z};"))
        let use = try UseSyntax.parse(lexer: &lexer)
        #expect(use.from.name.text == "abc")
        #expect(use.names.map(\.name.text) == ["x", "y", "z"])
        #expect(use.names.map(\.asName?.text) == [nil, nil, nil])
    }

    @Test func useAs() throws {
        var lexer = Lexer(cursor: .init(input: "use abc.{x as d, y as e, z};"))
        let use = try UseSyntax.parse(lexer: &lexer)
        #expect(use.from.name.text == "abc")
        #expect(use.names.map(\.name.text) == ["x", "y", "z"])
        #expect(use.names.map(\.asName?.text) == ["d", "e", nil])
    }

    @Test func usePath() throws {
        var lexer = Lexer(cursor: .init(input: "use ns1:pkg1/item1@1.0.0;"))
        let use = try TopLevelUseSyntax.parse(lexer: &lexer, documents: .init(comments: []))
        #expect(use.item.name.text == "item1")
        guard case .package(let id, _) = use.item else {
            Issue.record("expected package but got \(use.item)")
            return
        }
        #expect(id.namespace.text == "ns1")
        #expect(id.name.text == "pkg1")
    }

    @Test func attributeSince() throws {
        var lexer = Lexer(cursor: .init(input: "@since(version = 1.0.0)"))
        let attributes = try AttributeSyntax.parseItems(lexer: &lexer)
        #expect(attributes.count == 1)
        guard case .since(let attribute) = attributes.first else {
            Issue.record("expected since but got \(attributes)")
            return
        }
        #expect(attribute.version.description == "1.0.0")
    }

    @Test func sinceFeatureRejected() throws {
        let error = try #require(throws: ParseError.self) {
            var lexer = Lexer(cursor: .init(input: "@since(version = 1.0.0, feature = foo-bar)"))
            _ = try AttributeSyntax.parseItems(lexer: &lexer)
        }
        #expect(error.description == ") expected but got ,")
    }

    @Test func attributeUnstable() throws {
        var lexer = Lexer(cursor: .init(input: "@unstable(feature = foo)"))
        let attributes = try AttributeSyntax.parseItems(lexer: &lexer)
        #expect(attributes.count == 1)
        guard case .unstable(let attribute) = attributes.first else {
            Issue.record("expected since but got \(attributes)")
            return
        }
        #expect(attribute.feature.text == "foo")
    }

    @Test func attributeDeprecated() throws {
        var lexer = Lexer(cursor: .init(input: "@since(version = 1.0.0) @deprecated(version = 1.0.3)"))
        let attributes = try AttributeSyntax.parseItems(lexer: &lexer)
        #expect(attributes.count == 2)
        guard case .deprecated(let attribute) = attributes.last else {
            Issue.record("expected deprecated but got \(attributes)")
            return
        }
        #expect(attribute.version.description == "1.0.3")
    }

    @Test func unstableDeprecated() throws {
        var lexer = Lexer(cursor: .init(input: "@unstable(feature = foo) @deprecated(version = 1.0.3)"))
        let attributes = try AttributeSyntax.parseItems(lexer: &lexer)
        guard attributes.count == 2, case .unstable = attributes[0], case .deprecated = attributes[1] else {
            Issue.record("expected unstable and deprecated but got \(attributes)")
            return
        }
    }

    @Test func deprecatedWithoutGate() throws {
        let error = try #require(throws: ParseError.self) {
            var lexer = Lexer(cursor: .init(input: "@deprecated(version = 1.0.3)"))
            _ = try AttributeSyntax.parseItems(lexer: &lexer)
        }
        #expect(error.description == "cannot specify both @deprecated without @since or @unstable")
    }

    @Test(arguments: [
        "@since(version = 1.0.0) @unstable(feature = foo)",
        "@unstable(feature = foo) @since(version = 1.0.0)",
    ])
    func sinceWithUnstable(input: String) throws {
        let error = try #require(throws: ParseError.self) {
            var lexer = Lexer(cursor: .init(input: input))
            _ = try AttributeSyntax.parseItems(lexer: &lexer)
        }
        #expect(error.description == "cannot specify both @since and @unstable")
    }

    @Test(arguments: [
        ("@since(version = 1.0.0) @since(version = 1.0.0)", "since"),
        ("@since(version = 1.0.0) @since(version = 0.1.0)", "since"),
        ("@since(version = 1.0.0) @since(version = 1.0.0) @since(version = 1.0.0)", "since"),
        ("@unstable(feature = a) @unstable(feature = b)", "unstable"),
        ("@since(version = 1.0.0) @deprecated(version = 0.1.0) @deprecated(version = 0.2.0)", "deprecated"),
    ])
    func duplicateAttribute(input: String, name: String) throws {
        let error = try #require(throws: ParseError.self) {
            var lexer = Lexer(cursor: .init(input: input))
            _ = try AttributeSyntax.parseItems(lexer: &lexer)
        }
        #expect(error.description == "cannot specify @\(name) twice")
    }

    @Test(arguments: [
        ("@since(version = 1.0.0) @unstable(feature = f) @since(version = 1.0.0)", "since"),
        ("@unstable(feature = f) @since(version = 1.0.0) @unstable(feature = f)", "unstable"),
        ("@since(version = 1.0.0) @unstable(feature = f) @deprecated(version = 1.0.0) @deprecated(version = 1.0.0)", "deprecated"),
        ("@deprecated(version = 1.0.0) @deprecated(version = 1.0.0)", "deprecated"),
        ("@since(version = 1.0.0) @deprecated(version = 1.0.0) @since(version = 1.0.0)", "since"),
        ("@since(version = 1.0.0) @deprecated(version = 1.0.0) @deprecated(version = 1.0.0) @since(version = 1.0.0)", "deprecated"),
        ("@deprecated(version = 1.0.0) @since(version = 1.0.0) @since(version = 1.0.0) @deprecated(version = 1.0.0)", "since"),
    ])
    func duplicatePrecedence(input: String, name: String) throws {
        let error = try #require(throws: ParseError.self) {
            var lexer = Lexer(cursor: .init(input: input))
            _ = try AttributeSyntax.parseItems(lexer: &lexer)
        }
        #expect(error.description == "cannot specify @\(name) twice")
    }

    @Test(arguments: [
        ("@since(version = 1.0.0) @since(version = 1.0.0) @unstable(bogus = f)", "feature expected but got bogus"),
        ("@since(version = 1.0.0) @since(version = 1.0.0) @bogus", "Unexpected attribute: bogus"),
    ])
    func syntaxErrorBeforeDuplicate(input: String, message: String) throws {
        let error = try #require(throws: ParseError.self) {
            var lexer = Lexer(cursor: .init(input: input))
            _ = try AttributeSyntax.parseItems(lexer: &lexer)
        }
        #expect(error.description == message)
    }

    @Test(
        arguments: [
            ("", " world w {}"),
            ("", " interface i {}"),
            ("interface i { ", " type t = u32; }"),
            ("interface i { ", " resource r; }"),
            ("interface i { ", " f: func(); }"),
            ("interface i { resource r { ", " m: func(); } }"),
            ("world w { ", " import i; }"),
            ("world w { ", " export i; }"),
            ("world w { ", " use i.{t}; }"),
            ("interface j { ", " use i.{t}; }"),
            ("world w { ", " include v; }"),
        ],
        [
            ("@since(version = 1.0.0) @since(version = 1.0.0)", "since"),
            ("@unstable(feature = f) @unstable(feature = f)", "unstable"),
            ("@since(version = 1.0.0) @deprecated(version = 1.0.0) @deprecated(version = 1.0.0)", "deprecated"),
        ]
    )
    func duplicateOnEveryItem(item: (String, String), duplicate: (String, String)) throws {
        let (prefix, suffix) = item
        let (attributes, name) = duplicate
        let input = "package t:p@1.0.0;\n\(prefix)\(attributes)\(suffix)"
        let error = try #require(throws: ParseError.self) {
            var lexer = Lexer(cursor: .init(input: input))
            _ = try SourceFileSyntax.parse(lexer: &lexer)
        }
        #expect(error.description == "cannot specify @\(name) twice")
    }

    @Test func topLevelUseAttributes() throws {
        let error = try #require(throws: ParseError.self) {
            var lexer = Lexer(cursor: .init(input: "@unstable(feature = foo) use ns:pkg/item@1.0.0 as alias;"))
            _ = try SourceFileSyntax.parse(lexer: &lexer)
        }
        #expect(error.description == "attributes not allowed on top-level use")
    }

    @Test(arguments: WITKeyword.allCases.map(\.rawValue))
    func keywordWhereIdentifierExpected(keyword: String) throws {
        let error = try #require(throws: ParseError.self) {
            var lexer = Lexer(cursor: .init(input: keyword))
            _ = try Identifier.parse(lexer: &lexer)
        }
        #expect(error.description == "an identifier expected but got \(keyword)")
    }

    @Test(arguments: [
        ("%", "invalid WIT identifier '': empty identifier"),
        ("%_", "invalid WIT identifier '_': must start with an ASCII letter"),
        ("a--b", "invalid WIT identifier 'a--b': identifiers must have characters between '-'s"),
        ("a_b", "invalid WIT identifier 'a_b': word 'a_b' contains an invalid character"),
        ("aB", "invalid WIT identifier 'aB': word 'aB' mixes letter cases"),
    ])
    func invalidIdentifier(input: String, message: String) throws {
        let error = try #require(throws: ParseError.self) {
            var lexer = Lexer(cursor: .init(input: input))
            _ = try Identifier.parse(lexer: &lexer)
        }
        #expect(error.description == message)
    }
}

extension SourceFileSyntax {
    static func parse(lexer: inout Lexer) throws -> SyntaxNode<SourceFileSyntax> {
        try SourceFileSyntax.parse(lexer: &lexer, fileName: "test.wit")
    }
}
