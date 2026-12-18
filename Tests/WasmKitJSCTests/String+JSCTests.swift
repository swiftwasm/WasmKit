#if canImport(JavaScriptCore)

    import Testing

    @testable import WasmKitJSC

    @Suite
    struct StringJSCTests {

        @Test(arguments: [
            ("abc.d e", "abc.d e"),
            ("\u{212B}", #"\u{212B}"#),
            ("A\u{30A}", #"A\u{030A}"#),
            ("a\u{0}b", #"a\0b"#),
            ("\u{1F600}", #"\u{0001F600}"#),
            ("a'b", #"a\'b"#),
            ("a\\b", #"a\\b"#),
        ])
        func escapedText(_ text: String, _ expected: String) {
            #expect(text.asciiEscaped == expected)
        }
    }

#endif
