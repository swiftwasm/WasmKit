import Testing
import WIT

@Suite struct InterfaceLookupTests {
    private func context(_ sources: String...) throws -> SemanticsContext {
        let resolver = PackageResolver()
        let units = try sources.map { source in
            try resolver.register(packageSources: [try SourceFileSyntax.parse(source, fileName: "test.wit")])
        }
        return SemanticsContext(rootPackage: try #require(units.first), packageResolver: resolver)
    }

    private func interface(
        _ name: String, in sourceFile: SyntaxNode<SourceFileSyntax>
    ) throws -> SyntaxNode<InterfaceSyntax> {
        var found: SyntaxNode<InterfaceSyntax>?
        for case .interface(let iface) in sourceFile.items where iface.name.text == name {
            found = iface
        }
        return try #require(found)
    }

    @Test func fileLevelUse() throws {
        let context = try context(
            "package foo:root;\nuse foo:pkg1/y;\ninterface x { use y.{r1}; }",
            "package foo:pkg1;\ninterface y { record r1 { a: u32 } }"
        )
        let sourceFile = try #require(context.rootPackage.sourceFiles.first)
        var usePath: UsePathSyntax?
        for case .use(let use) in try interface("x", in: sourceFile).items {
            usePath = use.syntax.from
        }
        let found = try context.lookupInterface(
            usePath: try #require(usePath), contextPackage: context.rootPackage, sourceFile: sourceFile)
        #expect(found.packageUnit.packageName.description == "foo:pkg1")
        #expect(found.interface.name.text == "y")
    }

    @Test func usedResourceType() throws {
        let context = try context("package t:p;\ninterface a { resource r; }\ninterface b { use a.{r}; type h = own<r>; }")
        let sourceFile = try #require(context.rootPackage.sourceFiles.first)
        let b = try interface("b", in: sourceFile)
        let used = try context.lookupType(named: "r", in: b, sourceFile: sourceFile, contextPackage: context.rootPackage)
        let alias = try context.lookupType(named: "h", in: b, sourceFile: sourceFile, contextPackage: context.rootPackage)
        #expect(isResource(used))
        #expect(!isResource(alias))
    }

    private func isResource(_ type: WITType) -> Bool {
        if case .resource = type { return true }
        return false
    }
}
