import Testing

@testable import WasmTypes

#if canImport(ObjectiveC)
    import Foundation
#endif

@Suite
struct WasmNameTests {
    @Test(arguments: [("\u{C5}", "\u{212B}"), ("\u{C5}", "A\u{30A}"), ("\u{212B}", "A\u{30A}")])
    func equivalentSpellingsDiffer(_ spellings: (String, String)) {
        #expect(WasmName(spellings.0) != WasmName(spellings.1))
        #expect(Set([WasmName(spellings.0), WasmName(spellings.1)]).count == 2)
        #expect(hash(spellings.0) != hash(spellings.1))
    }

    @Test(arguments: [
        ("ab", "ab"), ("", ""), ("A\u{30A}", "A\u{30A}"),
        (String(repeating: "a", count: 40), String(repeating: "a", count: 39) + "a"),
    ])
    func equalNamesHashAlike(_ names: (String, String)) {
        #expect(WasmName(names.0) == WasmName(names.1))
        #expect(hash(names.0) == hash(names.1))
    }

    @Test(arguments: [("", "a"), ("a", "ab")])
    func prefixDiffers(_ names: (String, String)) {
        #expect(WasmName(names.0) != WasmName(names.1))
        #expect(WasmName(names.1) != WasmName(names.0))
    }

    @Test
    func consecutiveNamesHashApart() {
        #expect(hash("ab", "c") != hash("a", "bc"))
        #expect(hash("", "abc") != hash("abc", ""))
    }

    @Test(arguments: [("ab", "ac"), (String(repeating: "a", count: 40) + "x", String(repeating: "a", count: 40) + "y")])
    func lastByteHashed(_ names: (String, String)) {
        #expect(hash(names.0) != hash(names.1))
    }

    private func hash(_ names: String...) -> Int {
        var hasher = Hasher()
        for name in names { hasher.combine(WasmName(name)) }
        return hasher.finalize()
    }

    #if canImport(ObjectiveC)
        @Test
        func bridgedNameMatchesNative() throws {
            var scalars: [unichar] = [0x00C5]
            let bridged = NSString(characters: &scalars, length: scalars.count) as String
            try #require(bridged.utf8.withContiguousStorageIfAvailable { _ in 0 } == nil)
            #expect(WasmName(bridged).text.utf8.withContiguousStorageIfAvailable { _ in true } == true)
            #expect(WasmName(bridged) == WasmName("\u{C5}"))
            #expect(WasmName("\u{C5}") == WasmName(bridged))
            #expect(WasmName(bridged) != WasmName("\u{212B}"))
            #expect(hash(bridged) == hash("\u{C5}"))
        }
    #endif
}
