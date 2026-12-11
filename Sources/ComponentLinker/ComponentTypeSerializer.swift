#if ComponentModel
    import ComponentModel
    package import WAT
    import WIT
    import WasmParser

    /// Serializes WIT world definitions into the component-type custom section
    /// binary format for WasmKit component linking.
    package enum ComponentTypeSerializer {

        package enum Error: Swift.Error, Equatable, CustomStringConvertible {
            case worldNotFound(name: String, reason: String)
            case unsupportedFeature(String)
            case invalidWIT(String)
            case encodingFailed(WatParserError)

            // `WatParserError` is not `Equatable`.
            package static func == (lhs: Error, rhs: Error) -> Bool {
                switch (lhs, rhs) {
                case (.worldNotFound(let an, let ar), .worldNotFound(let bn, let br)): return an == bn && ar == br
                case (.unsupportedFeature(let a), .unsupportedFeature(let b)): return a == b
                case (.invalidWIT(let a), .invalidWIT(let b)): return a == b
                case (.encodingFailed, .encodingFailed): return true
                default: return false
                }
            }

            package var description: String {
                switch self {
                case .worldNotFound(let name, let reason): return "world '\(name)' not found: \(reason)"
                case .unsupportedFeature(let feature): return "unsupported feature: \(feature)"
                case .invalidWIT(let message): return "invalid WIT: \(message)"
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
            do {
                (world, worldPackage) = try context.lookupWorld(reference: worldName)
            } catch {
                throw .worldNotFound(name: worldName, reason: String(describing: error))
            }

            let pkgName = worldPackage.packageName
            let bareWorldName = world.syntax.name.text
            let fqWorldName = makeInterfaceFQN(pkgName, bareWorldName)

            let innerDecls = try buildWorldComponentDecls(
                world: world.syntax, context: context, worldPackage: worldPackage)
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

        private enum ResolvedWorldItem {
            case `import`(ExternKindSyntax, PackageUnit)
            case export(ExternKindSyntax, PackageUnit)
            case type(TypeDefSyntax)
        }

        private static func buildWorldComponentDecls(
            world: WorldSyntax,
            context: SemanticsContext,
            worldPackage: PackageUnit
        ) throws(Error) -> [ComponentOrInstanceDecl] {
            var resolvedItems: [ResolvedWorldItem] = []
            do {
                try collectWorldItems(
                    worldItems: world.items, fromPackage: worldPackage,
                    context: context, into: &resolvedItems
                )
            } catch let error as Error {
                throw error
            } catch {
                throw .invalidWIT("\(error)")
            }

            try resolveImplicitImports(items: &resolvedItems, context: context)

            try topologicallySortImports(&resolvedItems, context: context)

            var decls: [ComponentOrInstanceDecl] = []
            var importedInterfaces: [String: UInt32] = [:]  // interface name, qualified or local, to instance index
            var nextInstanceIndex: UInt32 = 0
            var nextTypeIndex: UInt32 = 0
            var worldAliases: [String: UInt32] = [:]  // "instanceIdx:exportName" to typeIndex
            var worldTypeBindings: [String: UInt32] = [:]

            for item in resolvedItems {
                switch item {
                case .import(let kind, let pkg):
                    try buildWorldExtern(
                        kind: kind, isImport: true, contextPackage: pkg,
                        context: context,
                        importedInterfaces: &importedInterfaces,
                        worldAliases: &worldAliases,
                        worldTypeBindings: worldTypeBindings,
                        nextInstanceIndex: &nextInstanceIndex,
                        nextTypeIndex: &nextTypeIndex,
                        decls: &decls
                    )
                case .export(let kind, let pkg):
                    try buildWorldExtern(
                        kind: kind, isImport: false, contextPackage: pkg,
                        context: context,
                        importedInterfaces: &importedInterfaces,
                        worldAliases: &worldAliases,
                        worldTypeBindings: worldTypeBindings,
                        nextInstanceIndex: &nextInstanceIndex,
                        nextTypeIndex: &nextTypeIndex,
                        decls: &decls
                    )
                case .type(let typeDef):
                    let defIdx = nextTypeIndex
                    do {
                        var ctx = LocalTypeContext()
                        if case .alias(let alias) = typeDef.body {
                            let valueType = try convertTypeRepr(alias.typeRepr, ctx: &ctx)
                            decls.append(.instanceDecl(.type(.definedValue(valueType))))
                        } else {
                            throw Error.unsupportedFeature("world-level non-alias type definitions")
                        }
                    } catch let error as Error {
                        throw error
                    } catch {
                        throw .invalidWIT("\(error)")
                    }
                    nextTypeIndex += 1

                    let importIdx = nextTypeIndex
                    decls.append(
                        .importDecl(ComponentImportDecl(name: typeDef.name.text, externDesc: .type(.eq(typeIndex: defIdx)))))
                    nextTypeIndex += 1

                    worldTypeBindings[typeDef.name.text] = importIdx
                }
            }

            return decls
        }

        /// Appends the declarations for one world import or export to `decls`.
        private static func buildWorldExtern(
            kind: ExternKindSyntax,
            isImport: Bool,
            contextPackage: PackageUnit,
            context: SemanticsContext,
            importedInterfaces: inout [String: UInt32],
            worldAliases: inout [String: UInt32],
            worldTypeBindings: [String: UInt32],
            nextInstanceIndex: inout UInt32,
            nextTypeIndex: inout UInt32,
            decls: inout [ComponentOrInstanceDecl]
        ) throws(Error) {
            switch kind {
            case .path(let path):
                let (iface, fqName, owningPackage, sourceFile) = try resolveInterfacePath(
                    path, context: context, contextPackage: contextPackage)

                var outerAliases: [String: UInt32] = [:]  // local name to outer type index
                var usedResourceNames: Set<String> = []
                for case .use(let useNode) in iface.items {
                    let use = useNode.syntax
                    for useName in use.names {
                        let localName = (useName.asName ?? useName.name).text
                        let usedType: WITType
                        do {
                            usedType = try context.lookupType(
                                named: localName, in: iface, sourceFile: sourceFile, contextPackage: owningPackage)
                        } catch {
                            throw .invalidWIT("\(error)")
                        }
                        if case .resource = usedType {
                            usedResourceNames.insert(localName)
                        }
                    }
                    let source = try resolveInterfacePath(
                        use.from, context: context, contextPackage: owningPackage, sourceFile: sourceFile)
                    if let sourceInstanceIdx = importedInterfaces[source.fullyQualifiedName] {
                        for useName in use.names {
                            let typeName = useName.name.text
                            let localName = (useName.asName ?? useName.name).text
                            let aliasKey = "\(sourceInstanceIdx):\(typeName)"
                            if let existingIdx = worldAliases[aliasKey] {
                                outerAliases[localName] = existingIdx
                            } else {
                                decls.append(
                                    .instanceDecl(
                                        .alias(
                                            ComponentAlias(
                                                sort: .type, target: .export(instanceIndex: sourceInstanceIdx, name: typeName)))))
                                outerAliases[localName] = nextTypeIndex
                                worldAliases[aliasKey] = nextTypeIndex
                                nextTypeIndex += 1
                            }
                        }
                    }
                }

                let instanceTypeIdx = nextTypeIndex
                let instanceType = try buildInstanceType(
                    items: iface.items, outerAliases: outerAliases, usedResourceNames: usedResourceNames
                )
                decls.append(.instanceDecl(.type(instanceType)))
                nextTypeIndex += 1

                let externDesc = ComponentExternDesc.instance(typeIndex: instanceTypeIdx)
                if isImport {
                    decls.append(.importDecl(ComponentImportDecl(name: fqName, externDesc: externDesc)))
                    importedInterfaces[fqName] = nextInstanceIndex
                    // A bare `use` path names the interface by its local name.
                    switch path {
                    case .id(let id): importedInterfaces[id.text] = nextInstanceIndex
                    case .package(_, let id): importedInterfaces[id.text] = nextInstanceIndex
                    }
                    nextInstanceIndex += 1
                } else {
                    decls.append(.instanceDecl(.exportDecl(ComponentExportDecl(name: fqName, externDesc: externDesc))))
                }

            case .function(let name, let funcSyntax):
                var worldCtx = LocalTypeContext()
                // Composites hoisted below take indices in the world's type index space.
                worldCtx.nextTypeIndex = nextTypeIndex
                for (typeName, typeIdx) in worldTypeBindings {
                    worldCtx.typeBindings[typeName] = typeIdx
                }
                let funcType = try convertFuncType(funcSyntax, ctx: &worldCtx)
                let extracted = worldCtx.extractFuncTypeComposites(funcType)
                for inlineType in worldCtx.takePendingInlineTypes() {
                    decls.append(.instanceDecl(.type(inlineType)))
                    nextTypeIndex += 1
                }
                let funcTypeIdx = nextTypeIndex
                decls.append(.instanceDecl(.type(.function(extracted))))
                nextTypeIndex += 1

                let externDesc = ComponentExternDesc.function(typeIndex: funcTypeIdx)
                if isImport {
                    decls.append(.importDecl(ComponentImportDecl(name: name.text, externDesc: externDesc)))
                } else {
                    decls.append(.instanceDecl(.exportDecl(ComponentExportDecl(name: name.text, externDesc: externDesc))))
                }

            case .interface(let name, let items):
                let instanceTypeIdx = nextTypeIndex
                let instanceType = try buildInstanceType(items: items, outerAliases: [:])
                decls.append(.instanceDecl(.type(instanceType)))
                nextTypeIndex += 1

                let externDesc = ComponentExternDesc.instance(typeIndex: instanceTypeIdx)
                if isImport {
                    decls.append(.importDecl(ComponentImportDecl(name: name.text, externDesc: externDesc)))
                    importedInterfaces[name.text] = nextInstanceIndex
                    nextInstanceIndex += 1
                } else {
                    decls.append(.instanceDecl(.exportDecl(ComponentExportDecl(name: name.text, externDesc: externDesc))))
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
            context: SemanticsContext,
            into items: inout [ResolvedWorldItem]
        ) throws {
            for item in worldItems {
                switch item {
                case .import(let imp):
                    items.append(.import(imp.kind, fromPackage))
                case .export(let exp):
                    items.append(.export(exp.kind, fromPackage))
                case .type(let td):
                    items.append(.type(td.syntax))
                case .include(let include):
                    let (targetPkg, targetWorld) = try lookupIncludedWorld(
                        include.from, fromPackage: fromPackage, context: context
                    )
                    try collectWorldItems(
                        worldItems: targetWorld.items, fromPackage: targetPkg,
                        context: context, into: &items
                    )
                case .use:
                    break
                }
            }
        }

        // MARK: - Implicit import resolution

        private static func resolveImplicitImports(
            items: inout [ResolvedWorldItem],
            context: SemanticsContext
        ) throws(Error) {
            var importedFQNs: Set<String> = []
            for case .import(let kind, let pkg) in items {
                importedFQNs.insert(interfaceFQN(kind: kind, pkg: pkg))
            }

            var queue: [(ExternKindSyntax, PackageUnit)] = []
            for case .import(let kind, let pkg) in items {
                queue.append((kind, pkg))
            }

            var qi = 0
            while qi < queue.count {
                let (kind, pkg) = queue[qi]
                qi += 1
                guard case .path(let path) = kind else { continue }
                let (iface, _, owningPackage, sourceFile) = try resolveInterfacePath(
                    path, context: context, contextPackage: pkg)

                for case .use(let useNode) in iface.items {
                    let source = try resolveInterfacePath(
                        useNode.syntax.from, context: context, contextPackage: owningPackage, sourceFile: sourceFile)
                    guard importedFQNs.insert(source.fullyQualifiedName).inserted else { continue }
                    let implicitKind: ExternKindSyntax = .path(
                        .package(id: source.owningPackage.packageName, name: source.interface.name))
                    items.append(.import(implicitKind, source.owningPackage))
                    queue.append((implicitKind, source.owningPackage))
                }
            }
        }

        // MARK: - Topological sort

        private static func topologicallySortImports(
            _ items: inout [ResolvedWorldItem],
            context: SemanticsContext
        ) throws(Error) {
            var imports: [(ExternKindSyntax, PackageUnit)] = []
            var nonImports: [ResolvedWorldItem] = []
            for item in items {
                switch item {
                case .import(let kind, let pkg): imports.append((kind, pkg))
                default: nonImports.append(item)
                }
            }

            var nameToIndex: [String: Int] = [:]
            for (i, (kind, pkg)) in imports.enumerated() {
                nameToIndex[interfaceFQN(kind: kind, pkg: pkg)] = i
            }

            var deps: [[Int]] = Array(repeating: [], count: imports.count)
            for (i, (kind, pkg)) in imports.enumerated() {
                guard case .path(let path) = kind else { continue }
                let (iface, _, owningPackage, sourceFile) = try resolveInterfacePath(
                    path, context: context, contextPackage: pkg)
                for case .use(let useNode) in iface.items {
                    let source = try resolveInterfacePath(
                        useNode.syntax.from, context: context, contextPackage: owningPackage, sourceFile: sourceFile)
                    if let depIdx = nameToIndex[source.fullyQualifiedName] {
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

            items = sorted.map { .import(imports[$0].0, imports[$0].1) } + nonImports
        }

        // MARK: - Interface path resolution

        private static func resolveInterfacePath(
            _ path: UsePathSyntax,
            context: SemanticsContext,
            contextPackage: PackageUnit,
            sourceFile: SyntaxNode<SourceFileSyntax>? = nil
        ) throws(Error) -> (
            interface: SyntaxNode<InterfaceSyntax>, fullyQualifiedName: String, owningPackage: PackageUnit,
            sourceFile: SyntaxNode<SourceFileSyntax>
        ) {
            do {
                let found = try context.lookupInterface(usePath: path, contextPackage: contextPackage, sourceFile: sourceFile)
                let fqName = makeInterfaceFQN(found.packageUnit.packageName, found.interface.name.text)
                return (found.interface, fqName, found.packageUnit, found.sourceFile)
            } catch {
                throw .invalidWIT("\(error)")
            }
        }

        // MARK: - Include resolution

        private static func lookupIncludedWorld(
            _ path: UsePathSyntax,
            fromPackage: PackageUnit,
            context: SemanticsContext
        ) throws -> (PackageUnit, SyntaxNode<WorldSyntax>) {
            switch path {
            case .id(let ident):
                let (world, _) = try context.lookupWorld(name: ident.text, contextPackage: fromPackage)
                return (fromPackage, world)
            case .package(let pkgName, let worldIdent):
                guard let pkg = context.packageResolver.findPackage(by: pkgName) else {
                    throw ComponentTypeSerializer.Error.invalidWIT("package \(pkgName) not found for include")
                }
                let (world, _) = try context.lookupWorld(name: worldIdent.text, contextPackage: pkg)
                return (pkg, world)
            }
        }

        // MARK: - Helpers

        private static func makeInterfaceFQN(_ pkgName: PackageNameSyntax, _ name: String) -> String {
            let desc = pkgName.description
            if let atIdx = desc.firstIndex(of: "@") {
                let base = desc[desc.startIndex..<atIdx]
                let version = desc[atIdx...]
                return "\(base)/\(name)\(version)"
            }
            return "\(desc)/\(name)"
        }

        private static func interfaceFQN(kind: ExternKindSyntax, pkg: PackageUnit) -> String {
            switch kind {
            case .path(.id(let id)):
                return makeInterfaceFQN(pkg.packageName, id.text)
            case .path(.package(let pkgName, let id)):
                return makeInterfaceFQN(pkgName, id.text)
            case .function(let name, _): return name.text
            case .interface(let name, _): return name.text
            }
        }
    }

#endif
