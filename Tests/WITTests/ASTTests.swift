import Testing
import WIT

@Suite struct ASTTests {
    @Test func syntaxFields() throws {
        let sourceFile = try SourceFileSyntax.parse(
            """
            package local:app;
            interface i {
                resource r { m: func(); }
                type h = borrow<r>;
                type s = stream<u8>;
            }
            world base {}
            world w { include base; }
            """, fileName: "test.wit")
        var functionCounts: [Int] = []
        var handleNames: [String] = []
        var streams: [StreamSyntax] = []
        var includes: [UsePathSyntax] = []
        for item in sourceFile.items {
            switch item {
            case .interface(let interface):
                for case .typeDef(let typeDef) in interface.items {
                    switch typeDef.body {
                    case .resource(let resource): functionCounts.append(resource.functions.count)
                    case .alias(let alias):
                        if case .handle(let handle) = alias.typeRepr { handleNames.append(handle.id.text) }
                        if case .stream(let stream) = alias.typeRepr { streams.append(stream) }
                    default: break
                    }
                }
            case .world(let world):
                for case .include(let include) in world.items { includes.append(include.from) }
            case .use: break
            }
        }
        #expect(functionCounts == [1])
        #expect(handleNames == ["r"])
        #expect(streams.map(\.element) == [.u8])
        #expect(streams.map(\.end) == [nil])
        let includeNames = includes.compactMap { path -> String? in
            guard case .id(let id) = path else { return nil }
            return id.text
        }
        #expect(includeNames == ["base"])
    }

    @Test func packageItemName() throws {
        let versioned = try SourceFileSyntax.parse("package wasi:cli@0.3.0-rc.1;", fileName: "a.wit")
        let versionless = try SourceFileSyntax.parse("package local:app;", fileName: "b.wit")
        #expect(versioned.packageId?.qualifiedName(of: "run") == "wasi:cli/run@0.3.0-rc.1")
        #expect(versionless.packageId?.qualifiedName(of: "run") == "local:app/run")
    }
}
