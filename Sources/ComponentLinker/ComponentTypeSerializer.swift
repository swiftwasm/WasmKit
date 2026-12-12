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
            case unsupportedFeature(String)
            case invalidWIT(String)
            case lookupFailed(SemanticsError)
            case encodingFailed(WatParserError)

            package var description: String {
                switch self {
                case .worldNotFound(let name, let reason): return "world '\(name)' not found: \(reason)"
                case .unsupportedFeature(let feature): return "unsupported feature: \(feature)"
                case .invalidWIT(let message): return "invalid WIT: \(message)"
                case .lookupFailed(let error): return "invalid WIT: \(error)"
                case .encodingFailed(let error): return "encoding failed: \(error)"
                }
            }
        }

        /// Encode a WIT world as a component-type custom section payload.
        ///
        /// The returned bytes form a complete component binary (header + sections)
        /// suitable for embedding as a `"component-type"` custom section in a core
        /// Wasm module.
        package static func encodeComponentType(
            context: SemanticsContext,
            worldName: String,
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

            let bareWorldName = world.syntax.name.text
            let fqWorldName = worldPackage.packageName.qualifiedName(of: bareWorldName)

            let innerDecls = try buildWorldComponentDecls(
                world: world.syntax, sourceFile: worldSourceFile, context: context, worldPackage: worldPackage)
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
            producersVersion: String? = nil
        ) throws(Error) -> [UInt8] {
            let payload = try encodeComponentType(
                context: context, worldName: worldName, producersVersion: producersVersion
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
        }

        private enum WorldExtern {
            case interface(ResolvedInterface)
            case inlineInterface(name: String, items: [InterfaceItemSyntax])
            case function(name: String, FunctionSyntax)
        }

        private enum ResolvedWorldItem {
            case `import`(WorldExtern)
            case export(WorldExtern)
            case type(TypeDefSyntax)
            case use(ResolvedUse)
        }

        private struct ResolvedUse {
            let use: UseSyntax
            let source: ResolvedInterface
        }

        /// The resolved `use` items of each interface, keyed by the interface's fully qualified name.
        private struct UseSourceCache {
            let context: SemanticsContext
            private var entries: [String: [ResolvedUse]] = [:]

            init(context: SemanticsContext) {
                self.context = context
            }

            mutating func uses(of interface: ResolvedInterface) throws(Error) -> [ResolvedUse] {
                if let cached = entries[interface.fullyQualifiedName] { return cached }
                var uses: [ResolvedUse] = []
                for case .use(let useNode) in interface.interface.items {
                    let source = try resolveInterfacePath(
                        useNode.syntax.from, context: context, contextPackage: interface.owningPackage,
                        sourceFile: interface.sourceFile)
                    uses.append(ResolvedUse(use: useNode.syntax, source: source))
                }
                entries[interface.fullyQualifiedName] = uses
                return uses
            }
        }

        private static func buildWorldComponentDecls(
            world: WorldSyntax,
            sourceFile: SyntaxNode<SourceFileSyntax>,
            context: SemanticsContext,
            worldPackage: PackageUnit
        ) throws(Error) -> [ComponentOrInstanceDecl] {
            var resolvedItems: [ResolvedWorldItem] = []
            try collectWorldItems(
                worldItems: world.items, fromPackage: worldPackage, sourceFile: sourceFile,
                context: context, into: &resolvedItems
            )

            var useSources = UseSourceCache(context: context)
            try resolveImplicitImports(items: &resolvedItems, useSources: &useSources)

            try topologicallySortImports(&resolvedItems, useSources: &useSources)

            var builder = WorldTypeBuilder(context: context, useSources: useSources)
            for item in resolvedItems {
                switch item {
                case .import(let extern): try builder.addExtern(extern, isImport: true)
                case .export(let extern): try builder.addExtern(extern, isImport: false)
                case .type(let typeDef): try builder.addType(typeDef)
                case .use(let resolvedUse): try builder.addUse(resolvedUse.use, source: resolvedUse.source)
                }
            }
            return builder.declarations
        }

        private struct WorldTypeBuilder {
            private struct ExportAlias: Hashable {
                let instanceIndex: UInt32
                let name: String
            }

            let context: SemanticsContext
            private var useSources: UseSourceCache
            private(set) var declarations: [ComponentOrInstanceDecl] = []
            private var types = LocalTypeContext()
            private var instanceIndices: [String: UInt32] = [:]  // fully qualified interface name to instance index
            private var aliases: [ExportAlias: UInt32] = [:]
            private var resourceNames: Set<String> = []
            private var nextInstanceIndex: UInt32 = 0

            init(context: SemanticsContext, useSources: UseSourceCache) {
                self.context = context
                self.useSources = useSources
            }

            mutating func addExtern(_ extern: WorldExtern, isImport: Bool) throws(Error) {
                switch extern {
                case .interface(let interface):
                    try addInterface(interface, isImport: isImport)
                case .inlineInterface(let name, let items):
                    let instanceType = try buildInstanceType(items: items, outerAliases: [:])
                    appendInstance(instanceType, name: name, isImport: isImport)
                case .function(let name, let function):
                    try addFunction(name: name, function, isImport: isImport)
                }
            }

            private mutating func addInterface(_ interface: ResolvedInterface, isImport: Bool) throws(Error) {
                var outerAliases: [String: UInt32] = [:]  // local name to outer type index
                var usedResourceNames: Set<String> = []
                for resolvedUse in try useSources.uses(of: interface) {
                    for useName in resolvedUse.use.names {
                        let localName = (useName.asName ?? useName.name).text
                        if try isResource(named: localName, in: interface) {
                            usedResourceNames.insert(localName)
                        }
                    }
                    if let sourceInstanceIndex = instanceIndices[resolvedUse.source.fullyQualifiedName] {
                        for useName in resolvedUse.use.names {
                            outerAliases[(useName.asName ?? useName.name).text] = aliasExport(
                                instanceIndex: sourceInstanceIndex, name: useName.name.text)
                        }
                    }
                }

                let instanceType = try buildInstanceType(
                    items: interface.interface.items, outerAliases: outerAliases, usedResourceNames: usedResourceNames
                )
                if isImport {
                    instanceIndices[interface.fullyQualifiedName] = nextInstanceIndex
                }
                appendInstance(instanceType, name: interface.fullyQualifiedName, isImport: isImport)
            }

            private mutating func addFunction(name: String, _ function: FunctionSyntax, isImport: Bool) throws(Error) {
                let funcType = try convertFuncType(function, ctx: &types, resourceNames: resourceNames)
                let extracted = types.extractFuncTypeComposites(funcType)
                appendPendingTypes()
                let funcTypeIdx = types.registerType(name: nil)
                declarations.append(.instanceDecl(.type(.function(extracted))))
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
                let valueType = try convertTypeRepr(aliasSyntax.typeRepr, ctx: &types, resourceNames: resourceNames)
                appendPendingTypes()
                let defIdx = types.registerType(name: nil)
                declarations.append(.instanceDecl(.type(.definedValue(valueType))))
                declarations.append(.importDecl(ComponentImportDecl(name: name, externDesc: .type(.eq(typeIndex: defIdx)))))
                _ = types.registerType(name: name)
            }

            mutating func addUse(_ use: UseSyntax, source: ResolvedInterface) throws(Error) {
                guard let instanceIdx = instanceIndices[source.fullyQualifiedName] else {
                    throw .invalidWIT("interface \(source.fullyQualifiedName) used by the world is not imported")
                }
                for useName in use.names {
                    let localName = (useName.asName ?? useName.name).text
                    guard types.typeBindings[localName] == nil else {
                        throw .invalidWIT("name '\(localName)' is defined more than once")
                    }
                    if try isResource(named: useName.name.text, in: source) {
                        resourceNames.insert(localName)
                    }
                    let aliasIdx = aliasExport(instanceIndex: instanceIdx, name: useName.name.text)
                    declarations.append(
                        .importDecl(ComponentImportDecl(name: localName, externDesc: .type(.eq(typeIndex: aliasIdx)))))
                    _ = types.registerType(name: localName)
                }
            }

            /// Returns the type index of the alias of export `name` of instance `instanceIndex`, declaring the alias on first use.
            mutating func aliasExport(instanceIndex: UInt32, name: String) -> UInt32 {
                let key = ExportAlias(instanceIndex: instanceIndex, name: name)
                if let existingIdx = aliases[key] { return existingIdx }
                declarations.append(
                    .instanceDecl(.alias(ComponentAlias(sort: .type, target: .export(instanceIndex: instanceIndex, name: name)))))
                let aliasIdx = types.registerType(name: nil)
                aliases[key] = aliasIdx
                return aliasIdx
            }

            private func isResource(named name: String, in interface: ResolvedInterface) throws(Error) -> Bool {
                let type: WITType
                do {
                    type = try context.lookupType(
                        named: name, in: interface.interface, sourceFile: interface.sourceFile,
                        contextPackage: interface.owningPackage)
                } catch {
                    throw .lookupFailed(error)
                }
                if case .resource = type { return true }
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
                    nextInstanceIndex += 1
                }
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
            items: [InterfaceItemSyntax],
            outerAliases: [String: UInt32],
            usedResourceNames: Set<String> = []
        ) throws(Error) -> ComponentTypeDef {
            var ctx = LocalTypeContext()
            var decls: [InstanceDecl] = []

            var resourceNames: Set<String> = usedResourceNames
            for case .typeDef(let td) in items {
                if case .resource = td.body { resourceNames.insert(td.name.text) }
            }

            let sortedItems = items.sorted { a, b in
                func rank(_ item: InterfaceItemSyntax) -> Int {
                    switch item {
                    case .use: return 0
                    case .typeDef(let td):
                        switch td.body {
                        case .alias: return 1
                        case .enum, .flags: return 2
                        case .record, .variant, .union: return 3
                        case .resource: return 4
                        }
                    case .function: return 5
                    }
                }
                return rank(a) < rank(b)
            }

            // Methods may reference resources declared after their own.
            var deferredResourceMethods: [(ResourceSyntax, String)] = []

            for item in sortedItems {
                switch item {
                case .use(let useNode):
                    let use = useNode.syntax
                    for useName in use.names {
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

                case .typeDef(let typeDefNode):
                    let typeDef = typeDefNode.syntax
                    if case .resource(let resource) = typeDef.body {
                        let resourceIdx = ctx.registerType(name: typeDef.name.text)
                        _ = resourceIdx
                        decls.append(
                            .exportDecl(ComponentExportDecl(name: typeDef.name.text, externDesc: .type(.subResource))))
                        deferredResourceMethods.append((resource, typeDef.name.text))
                    } else {
                        let valType = try convertTypeDefBody(typeDef.body, ctx: &ctx, resourceNames: resourceNames)
                        if case .inlined(.index(let refIdx)) = valType {
                            // `type u = t` converts to a bare index. A bare index is not a valid defined value type.
                            assert(ctx.pendingInlineTypesIsEmpty)
                            let exportIdx = ctx.registerType(name: typeDef.name.text)
                            _ = exportIdx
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
                            let exportIdx = ctx.registerType(name: typeDef.name.text)
                            _ = exportIdx
                            decls.append(
                                .exportDecl(ComponentExportDecl(name: typeDef.name.text, externDesc: .type(.eq(typeIndex: typeIdx)))))
                        }
                    }

                case .function(let funcNode):
                    let funcSyntax = funcNode.syntax
                    let funcType = try convertFuncType(funcSyntax.function, ctx: &ctx, resourceNames: resourceNames)
                    let extracted = ctx.extractFuncTypeComposites(funcType)
                    for inlineType in ctx.takePendingInlineTypes() {
                        decls.append(.type(inlineType))
                    }
                    let idx = ctx.registerType(name: nil as String?)
                    decls.append(.type(.function(extracted)))
                    decls.append(
                        .exportDecl(ComponentExportDecl(name: funcSyntax.name.text, externDesc: .function(typeIndex: idx))))
                }
            }

            for (resource, resourceName) in deferredResourceMethods {
                try buildResourceMethods(
                    resource: resource,
                    resourceName: resourceName,
                    ctx: &ctx, decls: &decls,
                    resourceNames: resourceNames
                )
            }

            return .instance(InstanceTypeDecl(declarations: decls))
        }

        // MARK: - Resource methods

        private static func buildResourceMethods(
            resource: ResourceSyntax,
            resourceName: String,
            ctx: inout LocalTypeContext,
            decls: inout [InstanceDecl],
            resourceNames: Set<String> = []
        ) throws(Error) {
            let resourceTypeIdx = ctx.typeBindings[resourceName]!

            for resourceFunc in resource.functions {
                let exportName: String
                var funcType: ComponentFuncType

                switch resourceFunc {
                case .constructor(let f):
                    exportName = "[constructor]\(resourceName)"
                    funcType = try convertFuncType(f.function, ctx: &ctx, resourceNames: resourceNames)
                    let ownType: ComponentDefValType = .own(ComponentTypeIndex(rawValue: Int(resourceTypeIdx)))
                    funcType = ComponentFuncType(
                        params: funcType.params, result: ownType, isAsync: funcType.isAsync)

                case .method(let f):
                    exportName = "[method]\(resourceName).\(f.name.text)"
                    let baseFuncType = try convertFuncType(f.function, ctx: &ctx, resourceNames: resourceNames)
                    let borrowType: ComponentDefValType = .borrow(ComponentTypeIndex(rawValue: Int(resourceTypeIdx)))
                    var methodParams = [ComponentFuncType.Param(name: "self", type: borrowType)]
                    methodParams.append(contentsOf: baseFuncType.params)
                    funcType = ComponentFuncType(
                        params: methodParams, result: baseFuncType.result, isAsync: baseFuncType.isAsync)

                case .static(let f):
                    exportName = "[static]\(resourceName).\(f.name.text)"
                    funcType = try convertFuncType(f.function, ctx: &ctx, resourceNames: resourceNames)
                }

                let extracted = ctx.extractFuncTypeComposites(funcType)
                for inlineType in ctx.takePendingInlineTypes() {
                    decls.append(.type(inlineType))
                }
                let idx = ctx.registerType(name: nil as String?)
                decls.append(.type(.function(extracted)))
                decls.append(
                    .exportDecl(ComponentExportDecl(name: exportName, externDesc: .function(typeIndex: idx))))
            }
        }

        // MARK: - Type index space

        /// The type index space of one component or instance type, with the hoisted composites still awaiting their declarations.
        private struct LocalTypeContext {
            var typeBindings: [String: UInt32] = [:]
            var nextTypeIndex: UInt32 = 0
            private var pendingInlineTypes: [ComponentTypeDef] = []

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
                let index = registerType(name: nil)
                pendingInlineTypes.append(.definedValue(type))
                return .indexed(ComponentTypeIndex(rawValue: Int(index)))
            }

            mutating func extractFuncTypeComposites(_ funcType: ComponentFuncType) -> ComponentFuncType {
                let params = funcType.params.map { param in
                    ComponentFuncType.Param(name: param.name, type: extractCompositeValueType(param.type))
                }
                let result = funcType.result.map { extractCompositeValueType($0) }
                return ComponentFuncType(params: params, result: result, isAsync: funcType.isAsync)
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

        private static func convertFuncType(
            _ function: FunctionSyntax,
            ctx: inout LocalTypeContext,
            resourceNames: Set<String> = []
        ) throws(Error) -> ComponentFuncType {
            var params: [ComponentFuncType.Param] = []
            for param in function.parameters {
                let type = try convertTypeRepr(param.type, ctx: &ctx, resourceNames: resourceNames)
                params.append(ComponentFuncType.Param(name: param.name.text, type: type))
            }
            let result: ComponentDefValType?
            switch function.results {
            case .anon(let type):
                result = try convertTypeRepr(type, ctx: &ctx, resourceNames: resourceNames)
            case .named(let namedResults):
                guard namedResults.isEmpty else {
                    throw .unsupportedFeature("named function results")
                }
                result = nil
            }
            return ComponentFuncType(params: params, result: result, isAsync: function.isAsync)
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
                guard let idx = ctx.typeBindings[id.text] else {
                    throw .unsupportedFeature("unknown type reference: \(id.text)")
                }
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
                guard let resourceIdx = ctx.typeBindings[handle.id.text] else {
                    throw .unsupportedFeature("unknown resource type: \(handle.id.text)")
                }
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
                guard let idx = ctx.typeBindings[id.text] else {
                    throw .unsupportedFeature("unknown type reference: \(id.text)")
                }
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
                return try convertTypeRepr(alias.typeRepr, ctx: &ctx, resourceNames: resourceNames)
            case .resource:
                return .resource(destructor: nil)
            case .union:
                throw .unsupportedFeature("union types")
            }
        }

        // MARK: - World item collection

        private static func collectWorldItems(
            worldItems: [WorldItemSyntax],
            fromPackage: PackageUnit,
            sourceFile: SyntaxNode<SourceFileSyntax>,
            context: SemanticsContext,
            into items: inout [ResolvedWorldItem]
        ) throws(Error) {
            for item in worldItems {
                switch item {
                case .import(let imp):
                    items.append(
                        .import(try resolveExtern(imp.kind, package: fromPackage, sourceFile: sourceFile, context: context)))
                case .export(let exp):
                    items.append(
                        .export(try resolveExtern(exp.kind, package: fromPackage, sourceFile: sourceFile, context: context)))
                case .type(let td):
                    items.append(.type(td.syntax))
                case .include(let include):
                    let (targetPkg, targetWorld, targetSourceFile) = try lookupIncludedWorld(
                        include.from, fromPackage: fromPackage, context: context
                    )
                    try collectWorldItems(
                        worldItems: targetWorld.items, fromPackage: targetPkg, sourceFile: targetSourceFile,
                        context: context, into: &items
                    )
                case .use(let use):
                    let source = try resolveInterfacePath(
                        use.syntax.from, context: context, contextPackage: fromPackage, sourceFile: sourceFile)
                    items.append(.use(ResolvedUse(use: use.syntax, source: source)))
                }
            }
        }

        private static func resolveExtern(
            _ kind: ExternKindSyntax,
            package: PackageUnit,
            sourceFile: SyntaxNode<SourceFileSyntax>,
            context: SemanticsContext
        ) throws(Error) -> WorldExtern {
            switch kind {
            case .path(let path):
                return .interface(
                    try resolveInterfacePath(path, context: context, contextPackage: package, sourceFile: sourceFile))
            case .function(let name, let function):
                return .function(name: name.text, function)
            case .interface(let name, let items):
                return .inlineInterface(name: name.text, items: items)
            }
        }

        // MARK: - Implicit import resolution

        private static func resolveImplicitImports(
            items: inout [ResolvedWorldItem],
            useSources: inout UseSourceCache
        ) throws(Error) {
            var importedFQNs: Set<String> = []
            var queue: [ResolvedInterface] = []
            for case .import(.interface(let interface)) in items {
                importedFQNs.insert(interface.fullyQualifiedName)
                queue.append(interface)
            }

            func importImplicitly(_ interface: ResolvedInterface) {
                guard importedFQNs.insert(interface.fullyQualifiedName).inserted else { return }
                items.append(.import(.interface(interface)))
                queue.append(interface)
            }

            for case .use(let resolvedUse) in items {
                importImplicitly(resolvedUse.source)
            }

            var qi = 0
            while qi < queue.count {
                let interface = queue[qi]
                qi += 1
                for resolvedUse in try useSources.uses(of: interface) {
                    importImplicitly(resolvedUse.source)
                }
            }
        }

        // MARK: - Topological sort

        private static func topologicallySortImports(
            _ items: inout [ResolvedWorldItem],
            useSources: inout UseSourceCache
        ) throws(Error) {
            var imports: [WorldExtern] = []
            var nonImports: [ResolvedWorldItem] = []
            for item in items {
                switch item {
                case .import(let extern): imports.append(extern)
                default: nonImports.append(item)
                }
            }

            var nameToIndex: [String: Int] = [:]
            for (i, extern) in imports.enumerated() {
                if case .interface(let interface) = extern {
                    nameToIndex[interface.fullyQualifiedName] = i
                }
            }

            var deps: [[Int]] = Array(repeating: [], count: imports.count)
            for (i, extern) in imports.enumerated() {
                guard case .interface(let interface) = extern else { continue }
                for resolvedUse in try useSources.uses(of: interface) {
                    if let depIdx = nameToIndex[resolvedUse.source.fullyQualifiedName] {
                        deps[i].append(depIdx)
                    }
                }
            }

            var inDegree = Array(repeating: 0, count: imports.count)
            for i in 0..<imports.count { inDegree[i] = deps[i].count }
            var queue = (0..<imports.count).filter { inDegree[$0] == 0 }
            var sorted: [Int] = []
            var qi = 0
            while qi < queue.count {
                let node = queue[qi]
                qi += 1
                sorted.append(node)
                for i in 0..<imports.count {
                    if deps[i].contains(node) {
                        inDegree[i] -= 1
                        if inDegree[i] == 0 { queue.append(i) }
                    }
                }
            }
            if sorted.count < imports.count { sorted = Array(0..<imports.count) }

            items = sorted.map { .import(imports[$0]) } + nonImports
        }

        // MARK: - Interface path resolution

        private static func resolveInterfacePath(
            _ path: UsePathSyntax,
            context: SemanticsContext,
            contextPackage: PackageUnit,
            sourceFile: SyntaxNode<SourceFileSyntax>
        ) throws(Error) -> ResolvedInterface {
            do {
                let found = try context.lookupInterface(usePath: path, contextPackage: contextPackage, sourceFile: sourceFile)
                return ResolvedInterface(
                    interface: found.interface,
                    fullyQualifiedName: found.packageUnit.packageName.qualifiedName(of: found.interface.name.text),
                    owningPackage: found.packageUnit, sourceFile: found.sourceFile)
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

#endif
