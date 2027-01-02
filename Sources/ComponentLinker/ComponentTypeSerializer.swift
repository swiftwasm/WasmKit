#if ComponentModel
    import ComponentModel
    package import WAT
    package import WIT
    import WasmParser

    /// Serializes WIT world definitions into the component-type custom section
    /// binary format for WasmKit component linking.
    package enum ComponentTypeSerializer {

        package enum Error: Swift.Error, Equatable, CustomStringConvertible {
            case worldNotFound(name: String, reason: SemanticsError)
            case worldExcluded(name: String, package: String)
            case unsupportedFeature(String)
            case invalidWIT(String)
            case lookupFailed(SemanticsError)
            case encodingFailed(WatParserError)

            package var description: String {
                switch self {
                case .worldNotFound(let name, let reason): return "world '\(name)' not found: \(reason)"
                case .worldExcluded(let name, let package): return "World `\(name)` not found in package `\(package)`"
                case .unsupportedFeature(let feature): return "unsupported feature: \(feature)"
                case .invalidWIT(let message): return "invalid WIT: \(message)"
                case .lookupFailed(let error): return "invalid WIT: \(error)"
                case .encodingFailed(let error): return "encoding failed: \(error)"
                }
            }
        }

        /// The `@unstable` features an encoding enables.
        package enum FeatureSet {
            case named(Set<String>)
            case all

            fileprivate func enables(_ attributes: [AttributeSyntax]) -> Bool {
                guard case .named(let names) = self else { return true }
                for case .unstable(let unstable) in attributes where !names.contains(unstable.feature.text) {
                    return false
                }
                return true
            }
        }

        private static let excludedType = "found a reference to a type which is excluded due to its feature not being activated"
        private static let excludedInterface =
            "found a reference to a interface which is excluded due to its feature not being activated"
        private static let excludedInterfaceOfType =
            excludedInterface + "; this type is not gated by a feature but its interface is"
        private static let excludedWorld = "found a reference to a world which is excluded due to its feature not being activated"

        /// Encode a WIT world as a component-type custom section payload.
        ///
        /// The returned bytes form a complete component binary (header + sections)
        /// suitable for embedding as a `"component-type"` custom section in a core
        /// Wasm module.
        package static func encodeComponentType(
            context: SemanticsContext,
            worldName: String,
            features: FeatureSet = .named([]),
            encodingVersion: UInt32 = 4,
            producersVersion: String? = nil
        ) throws(Error) -> [UInt8] {
            let world: SyntaxNode<WorldSyntax>
            let worldPackage: PackageUnit
            let worldSourceFile: SyntaxNode<SourceFileSyntax>
            do {
                (world, worldPackage) = try context.lookupWorld(reference: worldName)
                worldSourceFile = try context.lookupWorld(name: world.syntax.name.text, contextPackage: worldPackage).sourceFile
            } catch {
                throw .worldNotFound(name: worldName, reason: error)
            }
            guard features.enables(world.syntax.attributes) else {
                throw .worldExcluded(name: world.syntax.name.text, package: "\(worldPackage.packageName)")
            }

            let bareWorldName = world.syntax.name.text
            let fqWorldName = worldPackage.packageName.qualifiedName(of: bareWorldName)

            let innerDecls = try buildWorldComponentDecls(
                world: world.syntax, sourceFile: worldSourceFile, context: context, worldPackage: worldPackage,
                features: features)
            let outerComponentType = ComponentTypeDef.component(
                ComponentTypeDecl(declarations: [
                    .instanceDecl(.type(.component(ComponentTypeDecl(declarations: innerDecls)))),
                    .instanceDecl(
                        .exportDecl(ComponentExportDecl(name: fqWorldName, externDesc: .component(typeIndex: 0)))),
                ]))

            var writer = ComponentSectionWriter()
            var encodingSection = Encoder()
            encodingSection.encode("wit-component-encoding")
            encodingSection.writeUnsignedLEB128(encodingVersion)
            // The wit-component format follows the version with a 0x00 byte.
            encodingSection.output.append(0x00)
            writer.appendSection(.custom, bytes: encodingSection.output)
            do throws(WatParserError) {
                try writer.appendEntry(.type) { encoder throws(WatParserError) in try encoder.encode(outerComponentType) }
                try writer.appendEntry(.export) { encoder throws(WatParserError) in
                    try encoder.encode(ComponentExportDef(name: bareWorldName, sort: .type, index: 0, externDesc: nil))
                }
            } catch {
                throw .encodingFailed(error)
            }
            var output = writer.finish().output

            if let producersVersion {
                output.append(contentsOf: producersSection(toolVersion: producersVersion))
            }

            return output
        }

        /// Returns the `producers` custom section the reference embedder appends after the component type.
        private static func producersSection(toolVersion: String) -> [UInt8] {
            var encoder = Encoder()
            encoder.section(id: 0x00) { content in
                content.encode("producers")
                content.output.append(0x01)  // one field
                content.encode("processed-by")
                content.output.append(0x01)  // one value
                content.encode("wit-component")
                content.encode(toolVersion)
            }
            return encoder.output
        }

        /// Returns `coreModule` with a `component-type` custom section for `worldName` appended.
        package static func injectComponentTypeSection(
            coreModule: [UInt8],
            context: SemanticsContext,
            worldName: String,
            features: FeatureSet = .named([]),
            producersVersion: String? = nil
        ) throws(Error) -> [UInt8] {
            let payload = try encodeComponentType(
                context: context, worldName: worldName, features: features, producersVersion: producersVersion
            )

            var encoder = Encoder()
            encoder.output = coreModule
            encoder.section(id: 0x00) { content in
                content.encode("component-type")
                content.output.append(contentsOf: payload)
            }
            return encoder.output
        }

        // MARK: - World translation

        private struct ResolvedInterface {
            let interface: SyntaxNode<InterfaceSyntax>
            let fullyQualifiedName: String
            let owningPackage: PackageUnit
            let sourceFile: SyntaxNode<SourceFileSyntax>
            let items: EnabledItems
        }

        private struct EnabledItems {
            var items: [InterfaceItemSyntax] = []
            var resourceFunctions: [String: [ResourceFunctionSyntax]] = [:]
            var removedNames: Set<String> = []
        }

        private struct InlineInterface {
            var name: String
            let items: EnabledItems
            let package: PackageUnit
            let sourceFile: SyntaxNode<SourceFileSyntax>
        }

        private enum WorldExtern {
            case interface(ResolvedInterface)
            case inlineInterface(InlineInterface)
            case function(name: String, FunctionSyntax)

            /// Identifies the extern among the world's imports, or among its exports.
            var key: String {
                switch self {
                case .interface(let interface): return interface.fullyQualifiedName
                case .inlineInterface(let inline): return "inline \(inline.name)"
                case .function(let name, _): return name
                }
            }

            func renamed(_ names: [String: String]) -> WorldExtern {
                switch self {
                case .interface: return self
                case .inlineInterface(var inline):
                    inline.name = names[inline.name] ?? inline.name
                    return .inlineInterface(inline)
                case .function(let name, let function): return .function(name: names[name] ?? name, function)
                }
            }
        }

        private struct ResolvedUse {
            let use: UseSyntax
            let source: ResolvedInterface

            init(use: UseSyntax, source: ResolvedInterface) throws(Error) {
                for useName in use.names where source.items.removedNames.contains(useName.name.text) {
                    throw .invalidWIT(excludedType)
                }
                self.use = use
                self.source = source
            }

            var key: String {
                "\(source.fullyQualifiedName) " + use.names.map { ($0.asName ?? $0.name).text }.joined(separator: ",")
            }
        }

        private enum ImportSeed {
            /// Import the interface, after its dependencies.
            case interface(WorldExtern)
            /// Import the dependencies of an exported interface, walking through the world's other exports.
            case exportDependencies(WorldExtern)
        }

        /// The items of a world with its includes merged in, each kind in emission order.
        private struct WorldItems {
            var importSeeds: [ImportSeed] = []
            var uses: [ResolvedUse] = []
            var types: [TypeDefSyntax] = []
            var functionImports: [WorldExtern] = []
            var functionExports: [WorldExtern] = []
            var interfaceExports: [WorldExtern] = []

            mutating func merge(_ included: WorldItems) {
                appendNew(included.uses, to: &uses, key: \.key)
                appendNew(included.types, to: &types, key: \.name.text)
                appendNew(included.functionImports, to: &functionImports, key: \.key)
                appendNew(included.functionExports, to: &functionExports, key: \.key)
                appendNew(included.interfaceExports, to: &interfaceExports, key: \.key)
            }

            private func appendNew<T>(_ items: [T], to list: inout [T], key: (T) -> String) {
                var keys = Set(list.map(key))
                for item in items where keys.insert(key(item)).inserted {
                    list.append(item)
                }
            }

            func renamed(_ names: [String: String]) -> WorldItems {
                guard !names.isEmpty else { return self }
                var result = self
                result.importSeeds = importSeeds.map { seed in
                    switch seed {
                    case .interface(let extern): return .interface(extern.renamed(names))
                    case .exportDependencies(let extern): return .exportDependencies(extern.renamed(names))
                    }
                }
                result.functionImports = functionImports.map { $0.renamed(names) }
                result.functionExports = functionExports.map { $0.renamed(names) }
                result.interfaceExports = interfaceExports.map { $0.renamed(names) }
                return result
            }
        }

        /// Places each interface after the interfaces it uses, depth-first in `use` order.
        private struct WorldInterfaceOrder {
            var useSources: UseSourceCache
            /// The world's exported package interfaces, by fully qualified name.
            let exported: [String: WorldExtern]
            private(set) var imports: [WorldExtern] = []
            private(set) var exports: [WorldExtern] = []
            private var importKeys: Set<String> = []
            private var exportKeys: Set<String> = []
            private var walkedExports: Set<String> = []

            init(useSources: UseSourceCache, exported: [String: WorldExtern]) {
                self.useSources = useSources
                self.exported = exported
            }

            mutating func placeImport(_ extern: WorldExtern) throws(Error) {
                guard importKeys.insert(extern.key).inserted else { return }
                for resolvedUse in try useSources.uses(of: extern) {
                    try placeImport(.interface(resolvedUse.source))
                }
                imports.append(extern)
            }

            /// Imports what `extern` uses. For a used interface that the world exports, imports that interface's
            /// dependencies instead.
            mutating func placeDependencies(ofExport extern: WorldExtern) throws(Error) {
                for resolvedUse in try useSources.uses(of: extern) {
                    let name = resolvedUse.source.fullyQualifiedName
                    if let export = exported[name] {
                        if walkedExports.insert(name).inserted {
                            try placeDependencies(ofExport: export)
                        }
                    } else {
                        try placeImport(.interface(resolvedUse.source))
                    }
                }
            }

            mutating func placeExport(_ extern: WorldExtern) throws(Error) {
                guard exportKeys.insert(extern.key).inserted else { return }
                for resolvedUse in try useSources.uses(of: extern) {
                    if let export = exported[resolvedUse.source.fullyQualifiedName] {
                        try placeExport(export)
                    }
                }
                exports.append(extern)
            }
        }

        /// The resolved `use` items of each interface, keyed by the interface's fully qualified name.
        private struct UseSourceCache {
            let context: SemanticsContext
            let features: FeatureSet
            private var entries: [String: [ResolvedUse]] = [:]

            init(context: SemanticsContext, features: FeatureSet) {
                self.context = context
                self.features = features
            }

            mutating func uses(of interface: ResolvedInterface) throws(Error) -> [ResolvedUse] {
                if let cached = entries[interface.fullyQualifiedName] { return cached }
                let uses = try resolveUses(
                    interface.items.items, package: interface.owningPackage, sourceFile: interface.sourceFile)
                entries[interface.fullyQualifiedName] = uses
                return uses
            }

            mutating func uses(of extern: WorldExtern) throws(Error) -> [ResolvedUse] {
                switch extern {
                case .interface(let interface): return try uses(of: interface)
                case .inlineInterface(let inline):
                    return try resolveUses(inline.items.items, package: inline.package, sourceFile: inline.sourceFile)
                case .function: return []
                }
            }

            private func resolveUses(
                _ items: [InterfaceItemSyntax], package: PackageUnit, sourceFile: SyntaxNode<SourceFileSyntax>
            ) throws(Error) -> [ResolvedUse] {
                var uses: [ResolvedUse] = []
                for case .use(let useNode) in items {
                    let source = try resolveInterfacePath(
                        useNode.syntax.from, context: context, contextPackage: package, sourceFile: sourceFile,
                        features: features, usedNames: useNode.syntax.names)
                    uses.append(try ResolvedUse(use: useNode.syntax, source: source))
                }
                return uses
            }
        }

        private static func buildWorldComponentDecls(
            world: WorldSyntax,
            sourceFile: SyntaxNode<SourceFileSyntax>,
            context: SemanticsContext,
            worldPackage: PackageUnit,
            features: FeatureSet
        ) throws(Error) -> [ComponentOrInstanceDecl] {
            let items = try collectWorldItems(
                worldItems: world.items, fromPackage: worldPackage, sourceFile: sourceFile, context: context,
                features: features)

            var exported: [String: WorldExtern] = [:]
            for case .interface(let interface) in items.interfaceExports {
                exported[interface.fullyQualifiedName] = .interface(interface)
            }
            var order = WorldInterfaceOrder(useSources: UseSourceCache(context: context, features: features), exported: exported)
            for seed in items.importSeeds {
                switch seed {
                case .interface(let extern): try order.placeImport(extern)
                case .exportDependencies(let extern): try order.placeDependencies(ofExport: extern)
                }
            }
            for extern in items.interfaceExports {
                try order.placeExport(extern)
            }

            var builder = WorldTypeBuilder(context: context, useSources: order.useSources)
            for extern in order.imports { try builder.addExtern(extern, isImport: true) }
            for resolvedUse in items.uses { try builder.addUse(resolvedUse.use, source: resolvedUse.source) }
            for typeDef in items.types { try builder.addType(typeDef) }
            for extern in items.functionImports { try builder.addExtern(extern, isImport: true) }
            for extern in items.functionExports { try builder.addExtern(extern, isImport: false) }
            for extern in order.exports { try builder.addExtern(extern, isImport: false) }
            return builder.declarations
        }

        private struct WorldTypeBuilder {
            private struct InterfaceType: Hashable {
                let interface: String
                let name: String
            }

            let context: SemanticsContext
            private var useSources: UseSourceCache
            private(set) var declarations: [ComponentOrInstanceDecl] = []
            private var types = LocalTypeContext()
            private var importedInstances: [String: UInt32] = [:]  // fully qualified interface name to instance index
            private var exportedInstances: [String: UInt32] = [:]
            private var aliases: [InterfaceType: UInt32] = [:]
            private var resourceNames: Set<String> = []
            private var nextInstanceIndex: UInt32 = 0

            init(context: SemanticsContext, useSources: UseSourceCache) {
                self.context = context
                self.useSources = useSources
            }

            mutating func addExtern(_ extern: WorldExtern, isImport: Bool) throws(Error) {
                switch extern {
                case .interface(let interface):
                    try addInterface(
                        name: interface.fullyQualifiedName, items: interface.items,
                        uses: useSources.uses(of: extern), isImport: isImport)
                case .inlineInterface(let inline):
                    try addInterface(
                        name: inline.name, items: inline.items, uses: useSources.uses(of: extern), isImport: isImport)
                case .function(let name, let function):
                    try addFunction(name: name, function, isImport: isImport)
                }
            }

            private mutating func addInterface(
                name: String, items: EnabledItems, uses: [ResolvedUse], isImport: Bool
            ) throws(Error) {
                var outerAliases: [String: UInt32] = [:]  // local name to outer type index
                var usedResourceNames: Set<String> = []
                for resolvedUse in uses {
                    for useName in resolvedUse.use.names {
                        let localName = (useName.asName ?? useName.name).text
                        if try isResource(named: useName.name.text, in: resolvedUse.source) {
                            usedResourceNames.insert(localName)
                        }
                        if let aliasIdx = typeAlias(
                            resolvedUse.source.fullyQualifiedName, useName.name.text, preferExport: !isImport)
                        {
                            outerAliases[localName] = aliasIdx
                        }
                    }
                }

                let instanceType = try buildInstanceType(
                    items: items, outerAliases: outerAliases, usedResourceNames: usedResourceNames
                )
                appendInstance(instanceType, name: name, isImport: isImport)
            }

            private mutating func addFunction(name: String, _ function: FunctionSyntax, isImport: Bool) throws(Error) {
                let funcType = try convertFuncType(function, ctx: &types, resourceNames: resourceNames)
                let funcTypeIdx = types.hoistFunctionType(funcType)
                appendPendingTypes()
                appendExtern(name: name, .function(typeIndex: funcTypeIdx), isImport: isImport)
            }

            mutating func addType(_ typeDef: TypeDefSyntax) throws(Error) {
                let name = typeDef.name.text
                guard types.typeBindings[name] == nil else {
                    throw .invalidWIT("name '\(name)' is defined more than once")
                }
                guard case .alias(let aliasSyntax) = typeDef.body else {
                    throw .unsupportedFeature("world-level non-alias type definitions")
                }
                if case .name(let target) = aliasSyntax.typeRepr {
                    let targetIdx = try types.index(of: target.text)
                    if resourceNames.contains(target.text) { resourceNames.insert(name) }
                    declarations.append(.importDecl(ComponentImportDecl(name: name, externDesc: .type(.eq(typeIndex: targetIdx)))))
                    _ = types.registerType(name: name)
                    return
                }
                let valueType = try convertTypeRepr(aliasSyntax.typeRepr, ctx: &types, resourceNames: resourceNames)
                appendPendingTypes()
                let defIdx = types.registerType(name: nil)
                declarations.append(.instanceDecl(.type(.definedValue(valueType))))
                declarations.append(.importDecl(ComponentImportDecl(name: name, externDesc: .type(.eq(typeIndex: defIdx)))))
                _ = types.registerType(name: name)
            }

            mutating func addUse(_ use: UseSyntax, source: ResolvedInterface) throws(Error) {
                for useName in use.names {
                    let localName = (useName.asName ?? useName.name).text
                    guard types.typeBindings[localName] == nil else {
                        throw .invalidWIT("name '\(localName)' is defined more than once")
                    }
                    if try isResource(named: useName.name.text, in: source) {
                        resourceNames.insert(localName)
                    }
                    guard let aliasIdx = typeAlias(source.fullyQualifiedName, useName.name.text, preferExport: false) else {
                        throw .invalidWIT("interface \(source.fullyQualifiedName) used by the world is not imported")
                    }
                    declarations.append(
                        .importDecl(ComponentImportDecl(name: localName, externDesc: .type(.eq(typeIndex: aliasIdx)))))
                    _ = types.registerType(name: localName)
                }
            }

            /// Returns the type index of the alias of type `name` of `interface`, declaring the alias on first use.
            private mutating func typeAlias(_ interface: String, _ name: String, preferExport: Bool) -> UInt32? {
                let key = InterfaceType(interface: interface, name: name)
                if let existingIdx = aliases[key] { return existingIdx }
                guard let instanceIndex = (preferExport ? exportedInstances[interface] : nil) ?? importedInstances[interface]
                else { return nil }
                declarations.append(
                    .instanceDecl(.alias(ComponentAlias(sort: .type, target: .export(instanceIndex: instanceIndex, name: name)))))
                let aliasIdx = types.registerType(name: nil)
                aliases[key] = aliasIdx
                return aliasIdx
            }

            private mutating func isResource(named name: String, in interface: ResolvedInterface) throws(Error) -> Bool {
                let type: WITType
                do {
                    type = try context.lookupType(
                        named: name, in: interface.interface, sourceFile: interface.sourceFile,
                        contextPackage: interface.owningPackage)
                } catch {
                    throw .lookupFailed(error)
                }
                switch type {
                case .resource: return true
                // Both `type x = r` and `type x = own<r>` resolve to an owning handle.
                case .handleOwn: break
                default: return false
                }
                for case .typeDef(let typeDefNode) in interface.items.items where typeDefNode.syntax.name.text == name {
                    guard let target = aliasedName(typeDefNode.syntax.body) else { return false }
                    return try isResource(named: target, in: interface)
                }
                for resolvedUse in try useSources.uses(of: interface) {
                    for useName in resolvedUse.use.names where (useName.asName ?? useName.name).text == name {
                        return try isResource(named: useName.name.text, in: resolvedUse.source)
                    }
                }
                return false
            }

            private mutating func appendPendingTypes() {
                for inlineType in types.takePendingInlineTypes() {
                    declarations.append(.instanceDecl(.type(inlineType)))
                }
            }

            private mutating func appendInstance(_ instanceType: ComponentTypeDef, name: String, isImport: Bool) {
                let instanceTypeIdx = types.registerType(name: nil)
                declarations.append(.instanceDecl(.type(instanceType)))
                appendExtern(name: name, .instance(typeIndex: instanceTypeIdx), isImport: isImport)
                if isImport {
                    importedInstances[name] = nextInstanceIndex
                } else {
                    exportedInstances[name] = nextInstanceIndex
                }
                nextInstanceIndex += 1
            }

            private mutating func appendExtern(name: String, _ externDesc: ComponentExternDesc, isImport: Bool) {
                if isImport {
                    declarations.append(.importDecl(ComponentImportDecl(name: name, externDesc: externDesc)))
                } else {
                    declarations.append(.instanceDecl(.exportDecl(ComponentExportDecl(name: name, externDesc: externDesc))))
                }
            }
        }

        // MARK: - Instance type building

        private static func buildInstanceType(
            items: EnabledItems,
            outerAliases: [String: UInt32],
            usedResourceNames: Set<String> = []
        ) throws(Error) -> ComponentTypeDef {
            var ctx = LocalTypeContext()
            ctx.removedNames = items.removedNames
            var decls: [InstanceDecl] = []

            var resourceNames: Set<String> = usedResourceNames
            var typeDefs: [TypeDefSyntax] = []
            for case .typeDef(let typeDefNode) in items.items {
                typeDefs.append(typeDefNode.syntax)
                if case .resource = typeDefNode.syntax.body { resourceNames.insert(typeDefNode.syntax.name.text) }
            }

            for case .use(let useNode) in items.items {
                for useName in useNode.syntax.names {
                    let localName = (useName.asName ?? useName.name).text
                    if let outerIdx = outerAliases[localName] {
                        decls.append(.alias(ComponentAlias(sort: .type, target: .outer(count: 1, index: outerIdx))))
                        let aliasIdx = ctx.registerType(name: nil as String?)
                        // Binary.md: an `exportdecl` adds a type index.
                        _ = ctx.registerType(name: localName)
                        decls.append(
                            .exportDecl(ComponentExportDecl(name: localName, externDesc: .type(.eq(typeIndex: aliasIdx)))))
                    }
                }
            }

            let localNames = Set(typeDefs.map(\.name.text))
            var dependencies: [String: [String]] = [:]
            for typeDef in typeDefs {
                dependencies[typeDef.name.text] = referencedTypeNames(typeDef.body).filter(localNames.contains)
            }
            var unplaced = typeDefs
            var placedNames: Set<String> = []
            // wasm-tools places the earliest declared type with all its local dependencies placed.
            while let earliest = unplaced.first {
                guard
                    let nextIndex = unplaced.firstIndex(where: {
                        dependencies[$0.name.text, default: []].allSatisfy(placedNames.contains)
                    })
                else {
                    let blocking =
                        dependencies[earliest.name.text, default: []].first { !placedNames.contains($0) }
                        ?? earliest.name.text
                    throw .invalidWIT("type `\(blocking)` depends on itself")
                }
                let typeDef = unplaced.remove(at: nextIndex)
                placedNames.insert(typeDef.name.text)
                if case .resource = typeDef.body {
                    _ = ctx.registerType(name: typeDef.name.text)
                    decls.append(.exportDecl(ComponentExportDecl(name: typeDef.name.text, externDesc: .type(.subResource))))
                    continue
                }
                let valType = try convertTypeDefBody(typeDef.body, ctx: &ctx, resourceNames: resourceNames)
                if case .inlined(.index(let refIdx)) = valType {
                    // `type u = t` converts to a bare index. A bare index is not a valid defined value type.
                    assert(ctx.pendingInlineTypesIsEmpty)
                    if let target = aliasedName(typeDef.body), resourceNames.contains(target) {
                        resourceNames.insert(typeDef.name.text)
                    }
                    _ = ctx.registerType(name: typeDef.name.text)
                    decls.append(
                        .exportDecl(ComponentExportDecl(name: typeDef.name.text, externDesc: .type(.eq(typeIndex: UInt32(refIdx.rawValue))))))
                } else {
                    // Hoisted composites must precede the type that uses them.
                    for inlineType in ctx.takePendingInlineTypes() {
                        decls.append(.type(inlineType))
                        // `extractCompositeValueType` registered these indices.
                    }
                    let typeIdx = ctx.registerType(name: nil as String?)
                    decls.append(.type(.definedValue(valType)))
                    _ = ctx.registerType(name: typeDef.name.text)
                    decls.append(
                        .exportDecl(ComponentExportDecl(name: typeDef.name.text, externDesc: .type(.eq(typeIndex: typeIdx)))))
                }
            }

            for typeDef in typeDefs {
                if case .resource = typeDef.body {
                    try buildResourceMethods(
                        functions: items.resourceFunctions[typeDef.name.text, default: []],
                        resourceName: typeDef.name.text,
                        ctx: &ctx, decls: &decls,
                        resourceNames: resourceNames
                    )
                }
            }

            for case .function(let funcNode) in items.items {
                let funcSyntax = funcNode.syntax
                let funcType = try convertFuncType(funcSyntax.function, ctx: &ctx, resourceNames: resourceNames)
                let idx = ctx.hoistFunctionType(funcType)
                for inlineType in ctx.takePendingInlineTypes() {
                    decls.append(.type(inlineType))
                }
                decls.append(
                    .exportDecl(ComponentExportDecl(name: funcSyntax.name.text, externDesc: .function(typeIndex: idx))))
            }

            return .instance(InstanceTypeDecl(declarations: decls))
        }

        private static func referencedTypeNames(_ body: TypeDefBodySyntax) -> [String] {
            func names(_ type: TypeReprSyntax) -> [String] {
                switch type {
                case .bool, .u8, .u16, .u32, .u64, .s8, .s16, .s32, .s64, .float32, .float64, .char, .string: return []
                case .name(let id): return [id.text]
                case .handle(let handle): return [handle.id.text]
                case .list(let element), .option(let element): return names(element)
                case .tuple(let elements): return elements.flatMap(names)
                case .result(let result): return [result.ok, result.error].compactMap { $0 }.flatMap(names)
                case .future(let element): return element.map(names) ?? []
                case .stream(let stream): return [stream.element, stream.end].compactMap { $0 }.flatMap(names)
                }
            }
            switch body {
            case .record(let record): return record.fields.flatMap { names($0.type) }
            case .variant(let variant): return variant.cases.compactMap(\.type).flatMap(names)
            case .union(let union): return union.cases.flatMap { names($0.type) }
            case .alias(let alias): return names(alias.typeRepr)
            case .enum, .flags, .resource: return []
            }
        }

        // MARK: - Resource methods

        private static func buildResourceMethods(
            functions: [ResourceFunctionSyntax],
            resourceName: String,
            ctx: inout LocalTypeContext,
            decls: inout [InstanceDecl],
            resourceNames: Set<String> = []
        ) throws(Error) {
            let resourceTypeIdx = ctx.typeBindings[resourceName]!

            for resourceFunc in functions {
                let exportName: String
                let funcType: ComponentFuncType

                switch resourceFunc {
                case .constructor(let f):
                    exportName = "[constructor]\(resourceName)"
                    funcType = try convertFuncType(
                        f.function, role: .constructor(resourceIndex: resourceTypeIdx), ctx: &ctx, resourceNames: resourceNames)

                case .method(let f):
                    exportName = "[method]\(resourceName).\(f.name.text)"
                    funcType = try convertFuncType(
                        f.function, role: .method(resourceIndex: resourceTypeIdx), ctx: &ctx, resourceNames: resourceNames)

                case .static(let f):
                    exportName = "[static]\(resourceName).\(f.name.text)"
                    funcType = try convertFuncType(f.function, ctx: &ctx, resourceNames: resourceNames)
                }

                let idx = ctx.hoistFunctionType(funcType)
                for inlineType in ctx.takePendingInlineTypes() {
                    decls.append(.type(inlineType))
                }
                decls.append(
                    .exportDecl(ComponentExportDecl(name: exportName, externDesc: .function(typeIndex: idx))))
            }
        }

        // MARK: - Type index space

        /// The type index space of one component or instance type, with the hoisted composites still awaiting their declarations.
        ///
        /// Anonymous value types and function types are declared once per index space and reused by structural
        /// equality. Named definitions are registered with `registerType` and never enter either cache.
        private struct LocalTypeContext {
            var typeBindings: [String: UInt32] = [:]
            var removedNames: Set<String> = []
            var nextTypeIndex: UInt32 = 0
            private var pendingInlineTypes: [ComponentTypeDef] = []
            private var anonymousTypeIndices: [ComponentDefValType: UInt32] = [:]
            private var functionTypeIndices: [ComponentFuncType: UInt32] = [:]

            func index(of name: String) throws(Error) -> UInt32 {
                if let index = typeBindings[name] { return index }
                if removedNames.contains(name) { throw .invalidWIT(excludedType) }
                throw .unsupportedFeature("unknown type reference: \(name)")
            }

            mutating func registerType(name: String?) -> UInt32 {
                let index = nextTypeIndex
                if let name {
                    typeBindings[name] = index
                }
                nextTypeIndex += 1
                return index
            }

            mutating func extractCompositeValueType(_ type: ComponentDefValType) -> ComponentDefValType {
                if case .inlined = type { return type }
                if let index = anonymousTypeIndices[type] {
                    return .indexed(ComponentTypeIndex(rawValue: Int(index)))
                }
                let index = registerType(name: nil)
                anonymousTypeIndices[type] = index
                pendingInlineTypes.append(.definedValue(type))
                return .indexed(ComponentTypeIndex(rawValue: Int(index)))
            }

            /// Returns the index of `funcType`, queueing its declaration on first use.
            mutating func hoistFunctionType(_ funcType: ComponentFuncType) -> UInt32 {
                if let index = functionTypeIndices[funcType] { return index }
                let index = registerType(name: nil)
                functionTypeIndices[funcType] = index
                pendingInlineTypes.append(.function(funcType))
                return index
            }

            mutating func takePendingInlineTypes() -> [ComponentTypeDef] {
                defer { pendingInlineTypes = [] }
                return pendingInlineTypes
            }

            var pendingInlineTypesIsEmpty: Bool {
                pendingInlineTypes.isEmpty
            }
        }

        // MARK: - Type conversion (WIT to ComponentModel)

        private enum FunctionRole {
            case freestanding
            /// Takes `self: borrow<resource>` before the declared parameters.
            case method(resourceIndex: UInt32)
            case constructor(resourceIndex: UInt32)
        }

        /// Converts `function`, hoisting the composite types of each parameter in order, then those of the result.
        private static func convertFuncType(
            _ function: FunctionSyntax,
            role: FunctionRole = .freestanding,
            ctx: inout LocalTypeContext,
            resourceNames: Set<String> = []
        ) throws(Error) -> ComponentFuncType {
            var params: [ComponentFuncType.Param] = []
            if case .method(let resourceIndex) = role {
                let borrowType = ctx.extractCompositeValueType(.borrow(ComponentTypeIndex(rawValue: Int(resourceIndex))))
                params.append(ComponentFuncType.Param(name: "self", type: borrowType))
            }
            for param in function.parameters {
                let type = try convertTypeRepr(param.type, ctx: &ctx, resourceNames: resourceNames)
                params.append(ComponentFuncType.Param(name: param.name.text, type: ctx.extractCompositeValueType(type)))
            }
            let result: ComponentDefValType?
            switch (role, function.results) {
            case (.constructor(let resourceIndex), .named(let namedResults)) where namedResults.isEmpty:
                result = .own(ComponentTypeIndex(rawValue: Int(resourceIndex)))
            case (_, .anon(let type)):
                result = try convertTypeRepr(type, ctx: &ctx, resourceNames: resourceNames)
            case (_, .named(let namedResults)):
                guard namedResults.isEmpty else {
                    throw .unsupportedFeature("named function results")
                }
                result = nil
            }
            let hoistedResult: ComponentDefValType? = if let result { ctx.extractCompositeValueType(result) } else { nil }
            return ComponentFuncType(params: params, result: hoistedResult, isAsync: function.isAsync)
        }

        /// Converts `type`, leaving composite types for the caller to hoist.
        private static func convertTypeRepr(
            _ type: TypeReprSyntax,
            ctx: inout LocalTypeContext,
            resourceNames: Set<String> = []
        ) throws(Error) -> ComponentDefValType {
            switch type {
            case .bool: return .primitive(.bool)
            case .u8: return .primitive(.u8)
            case .u16: return .primitive(.u16)
            case .u32: return .primitive(.u32)
            case .u64: return .primitive(.u64)
            case .s8: return .primitive(.s8)
            case .s16: return .primitive(.s16)
            case .s32: return .primitive(.s32)
            case .s64: return .primitive(.s64)
            case .float32: return .primitive(.float32)
            case .float64: return .primitive(.float64)
            case .char: return .primitive(.char)
            case .string: return .primitive(.string)

            case .name(let id):
                let idx = try ctx.index(of: id.text)
                // Bare resource names become own<T> per WIT spec
                if resourceNames.contains(id.text) {
                    return .own(ComponentTypeIndex(rawValue: Int(idx)))
                }
                return .indexed(ComponentTypeIndex(rawValue: Int(idx)))

            case .list(let elem):
                return .list(try convertInlinedTypeRepr(elem, ctx: &ctx, resourceNames: resourceNames))
            case .option(let inner):
                return .option(try convertInlinedTypeRepr(inner, ctx: &ctx, resourceNames: resourceNames))
            case .tuple(let elems):
                var converted: [ComponentValType] = []
                for elem in elems { converted.append(try convertInlinedTypeRepr(elem, ctx: &ctx, resourceNames: resourceNames)) }
                return .tuple(converted)
            case .result(let result):
                let ok: ComponentValType? = if let okType = result.ok { try convertInlinedTypeRepr(okType, ctx: &ctx, resourceNames: resourceNames) } else { nil }
                let err: ComponentValType? = if let errType = result.error { try convertInlinedTypeRepr(errType, ctx: &ctx, resourceNames: resourceNames) } else { nil }
                return .result(ok: ok, error: err)

            case .handle(let handle):
                let resourceIdx = try ctx.index(of: handle.id.text)
                switch handle {
                case .own: return .own(ComponentTypeIndex(rawValue: Int(resourceIdx)))
                case .borrow: return .borrow(ComponentTypeIndex(rawValue: Int(resourceIdx)))
                }

            case .future(let elementRepr):
                let element: ComponentValType? =
                    if let elementRepr {
                        try convertInlinedTypeRepr(elementRepr, ctx: &ctx, resourceNames: resourceNames)
                    } else { nil }
                return .future(element)
            case .stream(let stream):
                guard stream.end == nil else {
                    throw .unsupportedFeature("stream `end` type has no binary representation")
                }
                let element: ComponentValType? =
                    if let streamElement = stream.element {
                        try convertInlinedTypeRepr(streamElement, ctx: &ctx, resourceNames: resourceNames)
                    } else { nil }
                return .stream(element: element, end: nil)
            }
        }

        /// Converts `type`, hoisting a composite type into `ctx` and returning its index.
        private static func convertInlinedTypeRepr(
            _ type: TypeReprSyntax,
            ctx: inout LocalTypeContext,
            resourceNames: Set<String> = []
        ) throws(Error) -> ComponentValType {
            switch type {
            case .name(let id):
                let idx = try ctx.index(of: id.text)
                if resourceNames.contains(id.text) {
                    let ownType: ComponentDefValType = .own(ComponentTypeIndex(rawValue: Int(idx)))
                    let extracted = ctx.extractCompositeValueType(ownType)
                    guard case .inlined(let inlined) = extracted else {
                        throw .unsupportedFeature("failed to extract own type for resource: \(id.text)")
                    }
                    return inlined
                }
                return .index(ComponentTypeIndex(rawValue: Int(idx)))
            default:
                let valType = try convertTypeRepr(type, ctx: &ctx, resourceNames: resourceNames)
                let extracted = ctx.extractCompositeValueType(valType)
                guard case .inlined(let inlined) = extracted else {
                    throw .unsupportedFeature("failed to extract composite type: \(type)")
                }
                return inlined
            }
        }

        private static func convertTypeDefBody(
            _ body: TypeDefBodySyntax,
            ctx: inout LocalTypeContext,
            resourceNames: Set<String> = []
        ) throws(Error) -> ComponentDefValType {
            switch body {
            case .record(let record):
                var fields: [ComponentRecordField] = []
                for field in record.fields {
                    fields.append(
                        ComponentRecordField(
                            name: field.name.text,
                            type: try convertInlinedTypeRepr(field.type, ctx: &ctx, resourceNames: resourceNames)
                        ))
                }
                return .record(fields)
            case .enum(let enumType):
                return .enum(enumType.cases.map(\.name.text))
            case .flags(let flags):
                return .flags(flags.flags.map(\.name.text))
            case .variant(let variant):
                var cases: [ComponentCaseField] = []
                for variantCase in variant.cases {
                    let caseType: ComponentValType?
                    if let type = variantCase.type {
                        caseType = try convertInlinedTypeRepr(type, ctx: &ctx, resourceNames: resourceNames)
                    } else {
                        caseType = nil
                    }
                    cases.append(ComponentCaseField(name: variantCase.name.text, type: caseType))
                }
                return .variant(cases)
            case .alias(let alias):
                if case .name(let target) = alias.typeRepr {
                    let targetIdx = try ctx.index(of: target.text)
                    return .indexed(ComponentTypeIndex(rawValue: Int(targetIdx)))
                }
                return try convertTypeRepr(alias.typeRepr, ctx: &ctx, resourceNames: resourceNames)
            case .resource:
                return .resource(destructor: nil)
            case .union:
                throw .unsupportedFeature("union types")
            }
        }

        private static func aliasedName(_ body: TypeDefBodySyntax) -> String? {
            guard case .alias(let alias) = body, case .name(let target) = alias.typeRepr else { return nil }
            return target.text
        }

        // MARK: - World item collection

        private static func collectWorldItems(
            worldItems: [WorldItemSyntax],
            fromPackage: PackageUnit,
            sourceFile: SyntaxNode<SourceFileSyntax>,
            context: SemanticsContext,
            features: FeatureSet
        ) throws(Error) -> WorldItems {
            var items = WorldItems()
            var interfaceImports: [ImportSeed] = []
            var useSources: [ImportSeed] = []
            var exportDependencies: [ImportSeed] = []
            var included: [WorldItems] = []
            for item in worldItems {
                switch item {
                case .import(let imp):
                    guard features.enables(imp.attributes) else { continue }
                    let extern = try resolveExtern(
                        imp.kind, package: fromPackage, sourceFile: sourceFile, context: context, features: features)
                    if case .function = extern {
                        items.functionImports.append(extern)
                    } else {
                        interfaceImports.append(.interface(extern))
                    }
                case .export(let exp):
                    guard features.enables(exp.attributes) else { continue }
                    let extern = try resolveExtern(
                        exp.kind, package: fromPackage, sourceFile: sourceFile, context: context, features: features)
                    if case .function = extern {
                        items.functionExports.append(extern)
                    } else {
                        items.interfaceExports.append(extern)
                        exportDependencies.append(.exportDependencies(extern))
                    }
                case .type(let td):
                    guard features.enables(td.syntax.attributes) else { throw .invalidWIT(excludedType) }
                    items.types.append(td.syntax)
                case .include(let include):
                    guard features.enables(include.attributes) else { continue }
                    let (targetPkg, targetWorld, targetSourceFile) = try lookupIncludedWorld(
                        include.from, fromPackage: fromPackage, context: context
                    )
                    guard features.enables(targetWorld.attributes) else { throw .invalidWIT(excludedWorld) }
                    var renames: [String: String] = [:]
                    for name in include.names {
                        renames[name.name.text] = name.asName.text
                    }
                    included.append(
                        try collectWorldItems(
                            worldItems: targetWorld.items, fromPackage: targetPkg, sourceFile: targetSourceFile,
                            context: context, features: features
                        ).renamed(renames))
                case .use(let use):
                    guard features.enables(use.syntax.attributes) else { throw .invalidWIT(excludedType) }
                    let source = try resolveInterfacePath(
                        use.syntax.from, context: context, contextPackage: fromPackage, sourceFile: sourceFile,
                        features: features, usedNames: use.syntax.names)
                    items.uses.append(try ResolvedUse(use: use.syntax, source: source))
                    useSources.append(.interface(.interface(source)))
                }
            }
            items.importSeeds = interfaceImports + included.flatMap(\.importSeeds) + useSources + exportDependencies
            for world in included {
                items.merge(world)
            }
            return items
        }

        private static func resolveExtern(
            _ kind: ExternKindSyntax,
            package: PackageUnit,
            sourceFile: SyntaxNode<SourceFileSyntax>,
            context: SemanticsContext,
            features: FeatureSet
        ) throws(Error) -> WorldExtern {
            switch kind {
            case .path(let path):
                return .interface(
                    try resolveInterfacePath(
                        path, context: context, contextPackage: package, sourceFile: sourceFile, features: features,
                        usedNames: nil))
            case .function(let name, let function):
                return .function(name: name.text, function)
            case .interface(let name, let items):
                let enabled = try enabledItems(
                    items, package: package, sourceFile: sourceFile, context: context, features: features)
                return .inlineInterface(InlineInterface(name: name.text, items: enabled, package: package, sourceFile: sourceFile))
            }
        }

        private static func enabledItems(
            _ items: [InterfaceItemSyntax],
            package: PackageUnit,
            sourceFile: SyntaxNode<SourceFileSyntax>,
            context: SemanticsContext,
            features: FeatureSet
        ) throws(Error) -> EnabledItems {
            var enabled = EnabledItems()
            for item in items {
                switch item {
                case .typeDef(let typeDefNode):
                    let typeDef = typeDefNode.syntax
                    var functions: [ResourceFunctionSyntax] = []
                    if case .resource(let resource) = typeDef.body {
                        functions = resource.functions.filter { features.enables($0.namedFunction.syntax.attributes) }
                    }
                    guard features.enables(typeDef.attributes) else {
                        guard functions.isEmpty else { throw .invalidWIT(excludedType) }
                        enabled.removedNames.insert(typeDef.name.text)
                        continue
                    }
                    if case .resource = typeDef.body {
                        enabled.resourceFunctions[typeDef.name.text] = functions
                    }
                case .function(let funcNode):
                    guard features.enables(funcNode.syntax.attributes) else { continue }
                case .use(let useNode):
                    let source = try lookupInterface(
                        useNode.syntax.from, context: context, contextPackage: package, sourceFile: sourceFile)
                    guard features.enables(source.interface.attributes) else {
                        throw .invalidWIT(
                            removedInterfaceUseMessage(useNode.syntax.names, from: source.interface.syntax, features: features))
                    }
                    guard features.enables(useNode.syntax.attributes) else {
                        enabled.removedNames.formUnion(useNode.syntax.names.map { ($0.asName ?? $0.name).text })
                        continue
                    }
                }
                enabled.items.append(item)
            }
            return enabled
        }

        private static func removedInterfaceUseMessage(
            _ names: [UseNameSyntax], from interface: InterfaceSyntax, features: FeatureSet
        ) -> String {
            let usedNames = Set(names.map(\.name.text))
            for case .typeDef(let typeDef) in interface.items
            where usedNames.contains(typeDef.syntax.name.text) && !features.enables(typeDef.syntax.attributes) {
                return excludedType
            }
            return excludedInterfaceOfType
        }

        // MARK: - Interface path resolution

        private static func resolveInterfacePath(
            _ path: UsePathSyntax,
            context: SemanticsContext,
            contextPackage: PackageUnit,
            sourceFile: SyntaxNode<SourceFileSyntax>,
            features: FeatureSet,
            usedNames: [UseNameSyntax]?
        ) throws(Error) -> ResolvedInterface {
            let found = try lookupInterface(path, context: context, contextPackage: contextPackage, sourceFile: sourceFile)
            guard features.enables(found.interface.attributes) else {
                guard let usedNames else { throw .invalidWIT(excludedInterface) }
                throw .invalidWIT(removedInterfaceUseMessage(usedNames, from: found.interface.syntax, features: features))
            }
            return ResolvedInterface(
                interface: found.interface,
                fullyQualifiedName: found.packageUnit.packageName.qualifiedName(of: found.interface.name.text),
                owningPackage: found.packageUnit, sourceFile: found.sourceFile,
                items: try enabledItems(
                    found.interface.items, package: found.packageUnit, sourceFile: found.sourceFile, context: context,
                    features: features))
        }

        private static func lookupInterface(
            _ path: UsePathSyntax,
            context: SemanticsContext,
            contextPackage: PackageUnit,
            sourceFile: SyntaxNode<SourceFileSyntax>
        ) throws(Error) -> (interface: SyntaxNode<InterfaceSyntax>, sourceFile: SyntaxNode<SourceFileSyntax>, packageUnit: PackageUnit) {
            do {
                return try context.lookupInterface(usePath: path, contextPackage: contextPackage, sourceFile: sourceFile)
            } catch {
                throw .lookupFailed(error)
            }
        }

        // MARK: - Include resolution

        private static func lookupIncludedWorld(
            _ path: UsePathSyntax,
            fromPackage: PackageUnit,
            context: SemanticsContext
        ) throws(Error) -> (PackageUnit, SyntaxNode<WorldSyntax>, SyntaxNode<SourceFileSyntax>) {
            do {
                let found = try context.lookupWorld(usePath: path, contextPackage: fromPackage)
                return (found.package, found.world, found.sourceFile)
            } catch {
                throw .lookupFailed(error)
            }
        }
    }

    extension ResourceFunctionSyntax {
        fileprivate var namedFunction: SyntaxNode<NamedFunctionSyntax> {
            switch self {
            case .method(let function), .static(let function), .constructor(let function): return function
            }
        }
    }

#endif
