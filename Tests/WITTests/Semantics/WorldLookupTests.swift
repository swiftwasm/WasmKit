import Testing
import WIT

@Suite struct WorldLookupTests {
    private func context(_ sources: String...) throws -> SemanticsContext {
        let resolver = PackageResolver()
        let units = try sources.map { source in
            try resolver.register(packageSources: [try SourceFileSyntax.parse(source, fileName: "test.wit")])
        }
        return SemanticsContext(rootPackage: try #require(units.first), packageResolver: resolver)
    }

    @Test func bareName() throws {
        let context = try context("package local:app;\nworld a {}\nworld b {}")
        let (world, package) = try context.lookupWorld(reference: "b")
        #expect(world.name.text == "b")
        #expect(package == context.rootPackage)
    }

    @Test func keywordName() throws {
        let context = try context("package local:app;\nworld %enum {}")
        let (world, _) = try context.lookupWorld(reference: "enum")
        #expect(world.name.text == "enum")
    }

    @Test func qualifiedName() throws {
        let context = try context(
            "package local:app;\nworld app {}",
            "package wasi:cli@0.2.0;\nworld imports {}",
            "package wasi:cli@0.3.0;\nworld command {}\nworld imports {}"
        )
        let (world, package) = try context.lookupWorld(reference: "wasi:cli/imports@0.3.0")
        #expect(world.name.text == "imports")
        #expect(package.packageName.description == "wasi:cli@0.3.0")
    }

    @Test func worldInPackage() throws {
        let resolver = PackageResolver()
        let root = try resolver.register(packageSources: [
            try SourceFileSyntax.parse("package local:app;\nworld app {}", fileName: "app.wit")
        ])
        let package = try resolver.register(packageSources: [
            try SourceFileSyntax.parse("package wasi:cli@0.3.0;\ninterface types {}", fileName: "types.wit"),
            try SourceFileSyntax.parse("world command {}", fileName: "command.wit"),
        ])
        let context = SemanticsContext(rootPackage: root, packageResolver: resolver)
        let (world, sourceFile) = try context.lookupWorld(name: "command", contextPackage: package)
        #expect(world.name.text == "command")
        #expect(sourceFile.fileName == "command.wit")
        #expect(throws: SemanticsError.diagnostic(.cannotFindWorld(of: "app", textRange: nil))) {
            try context.lookupWorld(name: "app", contextPackage: package)
        }
    }

    @Test func packageByName() throws {
        let context = try context(
            "package local:app;\nworld app {}",
            "package wasi:cli@0.2.0;\nworld command {}",
            "package wasi:cli@0.3.0;\nworld command {}"
        )
        let (_, package) = try context.lookupWorld(reference: "wasi:cli/command@0.3.0")
        let found = try #require(context.packageResolver.findPackage(by: package.packageName))
        #expect(found == package)
        #expect(found.packageName.description == "wasi:cli@0.3.0")
    }

    @Test func missingWorld() throws {
        let context = try context("package local:app;\nworld a {}")
        #expect(throws: SemanticsError.diagnostic(.cannotFindWorld(of: "b", textRange: nil))) {
            try context.lookupWorld(reference: "b")
        }
    }

    @Test func missingPackage() throws {
        let context = try context("package local:app;\nworld a {}")
        #expect {
            try context.lookupWorld(reference: "other:pkg/a")
        } throws: { error in
            guard case SemanticsError.diagnostic(let diagnostic) = error else { return false }
            return diagnostic.message == "No such package 'other:pkg'"
        }
    }

    @Test func trailingTokens() throws {
        let context = try context("package local:app;\nworld app {}", "package wasi:cli@0.3.0;\nworld command {}")
        #expect(throws: SemanticsError.diagnostic(.cannotFindWorld(of: "wasi:cli/command@0.3.0 extra", textRange: nil))) {
            try context.lookupWorld(reference: "wasi:cli/command@0.3.0 extra")
        }
    }

    @Test func unparsableReference() throws {
        let context = try context("package local:app;\nworld app {}")
        #expect(throws: SemanticsError.diagnostic(.cannotFindWorld(of: "local:", textRange: nil))) {
            try context.lookupWorld(reference: "local:")
        }
    }
}
