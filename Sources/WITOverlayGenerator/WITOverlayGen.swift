import WIT

struct GenerationError: Error, CustomStringConvertible {
    var description: String
}

func typeNamespace(packageName: PackageNameSyntax, interface: Identifier) throws -> String {
    return try "\(ConvertCase.pascalCase(packageName.namespace))\(ConvertCase.pascalCase(packageName.name))\(ConvertCase.pascalCase(interface))"
}

/// Generates a guest overlay for the worlds in the root package of `context`.
///
/// The overlay declares a `<World>Exports` protocol for each world and calls a type named
/// `<World>ExportsImpl` that conforms to it from each export. See <doc:GeneratingGuestBindings>.
///
/// - Parameter context: The semantics context whose root package contains the worlds.
/// - Returns: The Swift source of the overlay.
public func generateGuest(context: SemanticsContext) throws -> String {
    let printer = SourcePrinter(header: guestPrelude)

    let definitionMapping = GeneratedDefinitionMapping()

    try TypeGenerator(context: context).generate(printer: printer)

    for sourceFile in context.rootPackage.sourceFiles {
        for case .world(let world) in sourceFile.items {
            var generator = WorldGenerator(
                printer: printer,
                packageUnit: context.rootPackage,
                sourceFile: sourceFile,
                world: world,
                signatureTranslation: SignatureTranslation(interfaceContext: nil),
                context: context,
                definitionMapping: definitionMapping
            )
            try generator.generate()
        }
    }
    printer.write(line: "#endif // #if arch(wasm32)")
    return printer.contents
}

/// Generates a host overlay for the worlds in the root package of `context`.
///
/// The overlay declares a struct for each world that wraps a WasmKit `Instance` and calls its exports.
/// See <doc:GeneratingHostBindings>.
///
/// - Parameter context: The semantics context whose root package contains the worlds.
/// - Returns: The Swift source of the overlay.
public func generateHost(context: SemanticsContext) throws -> String {
    let printer = SourcePrinter(
        header: """
            import WasmKit

            """)

    let definitionMapping = GeneratedDefinitionMapping()

    try TypeGenerator(context: context).generate(printer: printer)

    for sourceFile in context.rootPackage.sourceFiles {
        for case .world(let world) in sourceFile.items {
            var generator = HostWorldGenerator(
                printer: printer,
                context: context,
                world: world,
                sourceFile: sourceFile,
                packageUnit: context.rootPackage,
                signatureTranslation: SignatureTranslation(
                    interfaceContext: nil
                ),
                definitionMapping: definitionMapping
            )
            try generator.generate()
        }
    }
    return printer.contents
}

/// Generates a guest export shim for an interface extracted from Swift source by WITExtractor.
///
/// Unlike ``generateGuest(context:)``, the shim declares no types or protocols. Each export calls the
/// existing Swift function of the same name, and `sourceSummaryProvider` maps WIT types back to the
/// existing Swift types.
///
/// - Parameters:
///   - context: The semantics context whose root package contains `interface`.
///   - sourceFile: The WIT source file that defines `interface`.
///   - interface: The interface to export.
///   - sourceSummaryProvider: The mapping from WIT definitions to the Swift declarations they came from.
/// - Returns: The Swift source of the shim.
public func generateGuestExportInterface(
    context: SemanticsContext,
    sourceFile: SyntaxNode<SourceFileSyntax>,
    interface: SyntaxNode<InterfaceSyntax>,
    sourceSummaryProvider: some SourceSummaryProvider
) throws -> String {
    let printer = SourcePrinter(header: guestPrelude)
    let mapping = SourceDefinitionMapping(sourceSummaryProvider: sourceSummaryProvider)
    let typeResolver = {
        try context.resolveType($0, in: interface, sourceFile: sourceFile, contextPackage: context.rootPackage)
    }

    for case .typeDef(let typeDef) in interface.items {
        guard let swiftTypeName = sourceSummaryProvider.qualifiedSwiftTypeName(byWITName: typeDef.name.text) else {
            continue
        }
        switch typeDef.body {
        case .enum(let enumType):
            guard let fieldNames = sourceSummaryProvider.enumCaseNames(byWITName: typeDef.name.text) else {
                continue
            }
            try EnumWitRawValueGetter(
                swiftTypeName: swiftTypeName,
                fieldNames: fieldNames,
                type: enumType
            ).print(printer: printer)
        default: break
        }
    }

    for case .function(let namedFunction) in interface.items {
        let guestExport = GuestExportFunction(
            function: namedFunction.function,
            definitionMapping: mapping,
            name: .interface(
                context.rootPackage.packageName,
                interfaceName: interface.name.text,
                id: namedFunction.name.text
            ),
            implementation: try ConvertCase.camelCase(namedFunction.name)
        )
        try guestExport.print(typeResolver: typeResolver, printer: printer)
    }
    printer.write(line: "#endif // #if arch(wasm32)")
    return printer.contents
}
