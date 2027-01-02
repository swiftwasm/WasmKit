/// A type responsible to build a package from parsed `.wit` ASTs
struct PackageBuilder {
    var packageName: PackageNameSyntax?
    var sourceFiles: [SyntaxNode<SourceFileSyntax>] = []

    mutating func append(_ ast: SyntaxNode<SourceFileSyntax>) throws {
        // Check package name consistency
        switch (self.packageName, ast.packageId) {
        case (_, nil): break
        case (nil, let name?):
            self.packageName = name
        case (let existingName?, let newName?):
            guard existingName.isSamePackage(as: newName) else {
                throw SemanticsError.diagnostic(
                    .inconsistentPackageName(
                        newName,
                        existingName: existingName,
                        textRange: newName.textRange
                    )
                )
            }
        }
        self.sourceFiles.append(ast)
    }

    func build() throws -> PackageUnit {
        guard let packageName = self.packageName else {
            throw SemanticsError.diagnostic(.noPackageHeader())
        }
        var sinceChecker = SinceVersionChecker(packageName: packageName)
        for sourceFile in sourceFiles {
            try sinceChecker.walk(sourceFile.syntax)
        }
        return PackageUnit(packageName: packageName, sourceFiles: sourceFiles)
    }
}

private struct SinceVersionChecker: ASTVisitor {
    let packageName: PackageNameSyntax

    func visit<T>(_: T) throws {}
    func visitPost<T>(_: T) throws {}

    func visit(_ world: SyntaxNode<WorldSyntax>) throws { try check(world.attributes) }
    func visit(_ importItem: ImportSyntax) throws { try check(importItem.attributes) }
    func visit(_ export: ExportSyntax) throws { try check(export.attributes) }
    func visit(_ interface: SyntaxNode<InterfaceSyntax>) throws { try check(interface.attributes) }
    func visit(_ typeDef: SyntaxNode<TypeDefSyntax>) throws { try check(typeDef.attributes) }
    func visit(_ namedFunction: SyntaxNode<NamedFunctionSyntax>) throws { try check(namedFunction.attributes) }
    func visit(_ use: SyntaxNode<UseSyntax>) throws { try check(use.attributes) }
    func visit(_ include: IncludeSyntax) throws { try check(include.attributes) }

    private func check(_ attributes: [AttributeSyntax]) throws {
        for case .since(let since) in attributes {
            guard let packageVersion = packageName.version else {
                throw SemanticsError.diagnostic(
                    .sinceInUnversionedPackage(packageName, textRange: since.version.textRange))
            }
            if since.version.isNewer(than: packageVersion) {
                throw SemanticsError.diagnostic(
                    .unreleasedSinceVersion(
                        since.version, packageName: packageName, packageVersion: packageVersion))
            }
        }
    }
}

extension Version {
    /// Semver 2.0.0 precedence, except that build metadata breaks ties as wasm-tools does: none sorts
    /// first, and its identifiers compare like pre-release identifiers.
    fileprivate func isNewer(than other: Version) -> Bool {
        if (major, minor, patch) != (other.major, other.minor, other.patch) {
            return (major, minor, patch) > (other.major, other.minor, other.patch)
        }
        switch (prerelease, other.prerelease) {
        case (nil, .some): return true
        case (.some, nil): return false
        case (let lhs?, let rhs?) where lhs != rhs: return Self.identifiers(rhs, precede: lhs)
        default: break
        }
        switch (buildMetadata, other.buildMetadata) {
        case (.some, nil): return true
        case (let lhs?, let rhs?): return Self.identifiers(rhs, precede: lhs)
        default: return false
        }
    }

    private static func identifiers(_ lhs: String, precede rhs: String) -> Bool {
        lhs.split(separator: ".").lexicographicallyPrecedes(rhs.split(separator: "."), by: identifier(_:precedes:))
    }

    private static func identifier(_ lhs: Substring, precedes rhs: Substring) -> Bool {
        let digits = UInt8(ascii: "0")...UInt8(ascii: "9")
        let lhsIsNumeric = lhs.utf8.allSatisfy { digits.contains($0) }
        let rhsIsNumeric = rhs.utf8.allSatisfy { digits.contains($0) }
        switch (lhsIsNumeric, rhsIsNumeric) {
        case (true, false): return true
        case (false, true): return false
        case (false, false): return lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
        case (true, true):
            let lhsValue = lhs.drop { $0 == "0" }
            let rhsValue = rhs.drop { $0 == "0" }
            if lhsValue.count != rhsValue.count { return lhsValue.count < rhsValue.count }
            if lhsValue != rhsValue { return lhsValue.utf8.lexicographicallyPrecedes(rhsValue.utf8) }
            // Equal values: wasm-tools orders `1` before `01`.
            return lhs.count < rhs.count
        }
    }
}
