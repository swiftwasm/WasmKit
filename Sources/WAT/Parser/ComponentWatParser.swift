#if ComponentModel

    import ComponentModel
    import WasmParser
    import WasmTypes

    package struct ComponentWatParser: ~Copyable {
        let features: WasmFeatureSet

        /// Stack of components currently being parsed (supports nested components)
        private var componentStack: [ComponentDef] = []

        /// Names in active component and instance type bodies, from outermost to innermost.
        private var typeContextStack: [LocalTypeContext.Bindings] = []

        /// Number of composite value types and instance or component type bodies currently being parsed.
        private var typeNestingDepth = 0

        init(features: WasmFeatureSet) {
            self.features = features
        }

        private var currentComponent: ComponentDef {
            _read {
                yield self.componentStack[componentStack.count - 1]
            }
            _modify {
                yield &self.componentStack[componentStack.count - 1]
            }
        }

        /// Returns the parsed root component after all fields have been processed
        consuming func parse(_ parser: inout Parser) throws(WatParserError) -> ComponentDef {
            try parser.expect(.leftParen)
            try parser.expectKeyword("component")
            let id = try parser.takeId()
            componentStack.append(ComponentDef(id: id))
            try parseComponentFields(&parser)
            try parser.expect(.rightParen)
            return finishComponent()
        }

        /// Visit resolved declarations in binary order without retaining a component tree.
        consuming func visit(
            _ parser: inout Parser,
            includeNames: Bool,
            emit: @escaping (ComponentParseEvent) throws(WatParserError) -> Void
        ) throws(WatParserError) {
            try parser.expect(.leftParen)
            try parser.expectKeyword("component")
            componentStack.append(ComponentDef(id: try parser.takeId()))
            try emit(.begin)
            try parseComponentFields(&parser, includeNames: includeNames, emit: emit)
            try parser.expect(.rightParen)
            try emitFinishedComponent(finishComponent(), includeNames: includeNames, emit: emit)
        }

        private func emitFinishedComponent(
            _ component: ComponentDef,
            includeNames: Bool,
            emit: (ComponentParseEvent) throws(WatParserError) -> Void
        ) throws(WatParserError) {
            for definition in component.definitions {
                try emit(.definition(definition))
            }
            try emit(.end(includeNames ? component.debugNames : nil))
        }

        /// Parses a component body when `(component $id?` has already been consumed.
        /// Expects the parser to be positioned at the first field or closing `)`.
        /// Consumes the closing `)` and returns the parsed ComponentDef.
        consuming func parseComponentBody(_ parser: inout Parser, id: Name?) throws(WatParserError) -> ComponentDef {
            componentStack.append(ComponentDef(id: id))
            try parseComponentFields(&parser)
            try parser.expect(.rightParen)
            return finishComponent()
        }

        /// Pops the current component and moves its inline exports to the end of its definitions.
        private mutating func finishComponent() -> ComponentDef {
            var component = componentStack.removeLast()
            component.definitions += component.inlineExports.map { .componentExport($0) }
            component.inlineExports = []
            return component
        }

        /// Parses zero or more inline exports `(export "name")` and returns their names.
        /// An inline export closes right after its name, unlike an export field such as `(export "name" (func $f))`.
        private func parseInlineExports(_ parser: inout Parser) throws(WatParserError) -> [String] {
            var names: [String] = []
            while true {
                var lookahead = parser
                guard try lookahead.takeParenBlockStart("export"), let name = try lookahead.takeString(), try lookahead.take(.rightParen) else {
                    return names
                }
                names.append(name)
                parser = lookahead
            }
        }

        /// Emit inline export definitions for a set of parsed inline exports.
        private mutating func emitInlineExports(_ names: [String], descriptor: ExternDesc) {
            for name in names {
                let exportDef = ExportDef(
                    exportName: .plain(name),
                    descriptor: descriptor
                )
                currentComponent.inlineExports.append(exportDef)
            }
        }

        /// Consumes an inline import `(import <name>)` and returns its name, or returns nil without consuming input when the next form is not one.
        private func takeInlineImport(_ parser: inout Parser) throws(WatParserError) -> ComponentExternName? {
            var lookahead = parser
            guard try lookahead.takeParenBlockStart("import") else { return nil }
            let name = try parseComponentExternName(&lookahead)
            guard try lookahead.take(.rightParen) else { return nil }
            parser = lookahead
            return name
        }

        /// Consumes a type use `(type <index or id>)` and returns its reference, or returns nil without consuming input when the next form is not one.
        private func takeTypeUse(_ parser: inout Parser) throws(WatParserError) -> Parser.IndexOrId? {
            var lookahead = parser
            guard try lookahead.takeParenBlockStart("type"), let ref = try lookahead.takeIndexOrId(), try lookahead.take(.rightParen) else {
                return nil
            }
            parser = lookahead
            return ref
        }

        private static let maxComponentNestingDepth = 100
        private static let maxTypeNestingDepth = 9

        /// Enters one level of type nesting. The caller decrements `typeNestingDepth` when it leaves the level.
        private mutating func enterTypeNesting(_ parser: inout Parser) throws(WatParserError) {
            guard typeNestingDepth < Self.maxTypeNestingDepth else {
                throw WatParserError("nesting too deep", location: parser.lexer.location())
            }
            typeNestingDepth += 1
        }

        /// Parses component fields until a closing `)` is encountered.
        /// Assumes the parser is positioned after `(component $id?`.
        ///
        /// Uses an iterative approach with an explicit stack to avoid
        /// stack overflow on deeply nested components.
        private mutating func parseComponentFields(
            _ parser: inout Parser, includeNames: Bool = false,
            emit: ((ComponentParseEvent) throws(WatParserError) -> Void)? = nil
        ) throws(WatParserError) {
            var openNestedInlineExports: [[String]] = []

            parsing: while true {
                while try parser.take(.leftParen) {
                    let keyword = try parser.expectKeyword()
                    let location = parser.lexer.location()
                    switch keyword {
                    case "core":
                        try parseCoreDef(&parser)
                    case "type":
                        try parseComponentTypeDef(&parser)
                    case "func":
                        try parseComponentFunc(&parser)
                    case "component":
                        let nestedId = try parser.takeId()
                        let inlineExports = try parseInlineExports(&parser)
                        if let importName = try takeInlineImport(&parser) {
                            let componentIndex = try parseImportedComponent(&parser, importName: importName, id: nestedId)
                            emitInlineExports(inlineExports, descriptor: .component(UInt32(componentIndex)))
                        } else {
                            guard componentStack.count < Self.maxComponentNestingDepth else {
                                throw WatParserError(
                                    "nesting too deep",
                                    location: location
                                )
                            }
                            openNestedInlineExports.append(inlineExports)
                            componentStack.append(ComponentDef(id: nestedId))
                            try emit?(.begin)
                            continue parsing
                        }
                    case "import":
                        try parseComponentImport(&parser, location: location)
                    case "export":
                        try parseComponentExport(&parser, location: location)
                    case "instance":
                        try parseComponentInstance(&parser, location: location)
                    case "alias":
                        try parseComponentAlias(&parser, location: location)
                    case "canon":
                        try parseTopLevelCanon(&parser, location: location)
                    case "start":
                        try parseComponentStart(&parser, location: location)
                    default:
                        throw WatParserError(
                            "Unknown component definition keyword \(keyword)",
                            location: location
                        )
                    }
                    try parser.expect(.rightParen)
                    if let emit {
                        for definition in currentComponent.definitions {
                            try emit(.definition(definition))
                        }
                        currentComponent.definitions.removeAll(keepingCapacity: true)
                    }
                }

                // Inner while exited: no more fields in current component.
                guard let pendingInlineExports = openNestedInlineExports.popLast() else {
                    break parsing
                }
                let nested = finishComponent()
                let componentIndex = try currentComponent.componentsMap.add(.init(id: nested.id))
                emitInlineExports(pendingInlineExports, descriptor: .component(UInt32(componentIndex)))
                try parser.expect(.rightParen)
                if let emit {
                    try emitFinishedComponent(nested, includeNames: includeNames, emit: emit)
                } else {
                    currentComponent.definitions.append(.nestedComponent(nested))
                }
            }
        }

        /// Parse a core definition (module, instance, type, or func via canon lower) and add it to the current component
        private mutating func parseCoreDef(_ parser: inout Parser) throws(WatParserError) {
            let coreKeyword = try parser.expectKeyword()
            let location = parser.lexer.location()
            switch coreKeyword {
            case "module":
                let moduleId = try parser.takeId()
                let inlineExports = try parseInlineExports(&parser)
                let moduleIndex: Int
                if let importName = try takeInlineImport(&parser) {
                    moduleIndex = try parseImportedCoreModule(&parser, importName: importName, id: moduleId)
                } else {
                    let wat = try parseWAT(&parser, features: features)
                    moduleIndex = try currentComponent.coreModulesMap.add(.init(id: moduleId))
                    currentComponent.definitions.append(.coreModule(ModuleDef(id: moduleId, wat: wat)))
                }
                emitInlineExports(inlineExports, descriptor: .module(UInt32(moduleIndex)))

            case "instance":
                let instanceDef = try self.parseCoreInstanceDef(&parser)
                _ = try self.currentComponent.coreInstancesMap.add(.init(id: instanceDef.id))
                self.currentComponent.definitions.append(.coreInstance(instanceDef))

            case "type":
                let coreTypeDef = try self.parseCoreTypeDef(&parser)
                _ = try self.currentComponent.coreTypesMap.add(coreTypeDef)
                self.currentComponent.definitions.append(.coreType(coreTypeDef))

            case "func":
                // (core func $id? (canon lower (func $instance "export")))
                // (core func $id? (canon resource.new $t))
                // (core func $id? (canon resource.drop $t))
                // (core func $id? (canon resource.rep $t))
                // (core func $id? (alias core export $instance "name")): core-func alias sugar
                let coreFuncId = try parser.takeId()
                try parser.expect(.leftParen)
                let coreFuncKind = try parser.expectKeyword()

                switch coreFuncKind {
                case "alias":
                    // Sugar for (alias core export $instance "name" (core func $id)).
                    // The binding id lives on the enclosing (core func $id ...); the inner
                    // (alias ...) carries no (core func ...) target of its own.
                    try parser.expectKeyword("core")
                    try parser.expectKeyword("export")
                    let instanceIndex = try parser.expectIndexOrId()
                    let exportName = try parser.expectString()
                    try parser.expect(.rightParen)  // Close (alias ...); caller closes (core func ...)

                    _ = try emitCoreExportAlias(
                        sort: .func,
                        coreInstanceIndex: instanceIndex,
                        exportName: exportName,
                        bindingId: coreFuncId
                    )

                case "canon":
                    let operation = try parser.expectKeyword()
                    try parseCoreFuncCanon(&parser, operation: operation, form: .nested(id: coreFuncId), location: location)

                default:
                    throw WatParserError(
                        "expected 'canon' or 'alias' in core func definition, got '\(coreFuncKind)'",
                        location: parser.lexer.location()
                    )
                }

            default:
                throw WatParserError(
                    "Unknown core definition keyword \(coreKeyword)",
                    location: location
                )
            }
        }

        /// Register an inline instance type definition and return its type index.
        private mutating func registerInlineInstanceTypeDef(id: Name?, _ decls: [ComponentDecl]) throws(WatParserError) -> Int {
            let typeDef = ComponentTypeDef(id: nil, kind: .instance(decls))
            return try registerInlineComponentTypeDef(typeDef)
        }

        /// Register an inline component type definition and return its type index.
        /// Adds to typeIndexSpace and appends to definitions.
        private mutating func registerInlineComponentTypeDef(_ typeDef: ComponentTypeDef) throws(WatParserError) -> Int {
            let typeIndex = try currentComponent.typeIndexSpace.addDefinition(typeDef)
            currentComponent.definitions.append(.componentType(typeDef))
            return typeIndex
        }

        /// Parse a component extern name: either a plain string or `(interface "name")`.
        private func parseComponentExternName(_ parser: inout Parser) throws(WatParserError) -> ComponentExternName {
            if let name = try parser.takeString() {
                return .plain(name)
            }
            // Must be (interface "name")
            try parser.expect(.leftParen)
            try parser.expectKeyword("interface")
            let name = try parser.expectString()
            try parser.expect(.rightParen)
            return .interface(name)
        }

        private mutating func parseComponentImport(_ parser: inout Parser, location: Location) throws(WatParserError) {
            let importName = try parseComponentExternName(&parser)
            try parser.expect(.leftParen)
            let descKeyword = try parser.expectKeyword()

            switch descKeyword {
            case "type":
                // Handle type imports: (type $id? (sub resource)) or (type $id? (eq $ref))
                let typeId = try parser.takeId()
                var emptyCtx = LocalTypeContext()
                let bound = try parseTypeBound(&parser, localCtx: &emptyCtx)
                try parser.expect(.rightParen)

                // Add the type to component types with a placeholder value type
                // The actual resource type will be provided at instantiation time
                let resourceValueType: ComponentDefValType
                switch bound {
                case .subResource:
                    // Imported resource type - represented as a resource with no destructor
                    resourceValueType = .resource(destructor: nil)
                case .eq(let typeIndex):
                    // Type equality - reference the existing type
                    resourceValueType = .indexed(ComponentTypeIndex(rawValue: Int(typeIndex)))
                }

                let typeDef = ComponentTypeDef(id: typeId, kind: .value(resourceValueType))
                let typeIndex = try currentComponent.typeIndexSpace.addImport(name: typeId, typeDef: typeDef)

                let importDef = ImportDef(
                    importName: importName,
                    descriptor: .type(UInt32(typeIndex), bound)
                )
                // Type imports create type indices through the import section, not the type section.
                currentComponent.definitions.append(.componentImport(importDef))

            case "instance":
                let instanceId = try parser.takeId()
                _ = try parseImportedInstance(&parser, importName: importName, id: instanceId)
                try parser.expect(.rightParen)

            case "func":
                // Handle function imports with inline type or type reference
                let funcId = try parser.takeId()
                let isAsync = try takeAsyncKeyword(&parser)

                // Check for (type $ref) shorthand first
                if try parser.takeParenBlockStart("type") {
                    guard !isAsync else {
                        throw WatParserError("async cannot be combined with a type reference", location: parser.lexer.location())
                    }
                    let typeRef = try parser.expectIndexOrId()
                    try parser.expect(.rightParen)  // Close (type ...)
                    try parser.expect(.rightParen)  // Close (func ...)

                    let funcTypeIndex = try resolveRefWithImplicitOuterAlias(typeRef, sort: .componentType)

                    _ = try currentComponent.componentFunctions.add(
                        ComponentFuncDef(id: funcId, paramNames: [], type: ComponentTypeIndex(rawValue: funcTypeIndex))
                    )

                    let importDef = ImportDef(
                        importName: importName,
                        descriptor: .function(UInt32(funcTypeIndex))
                    )
                    currentComponent.definitions.append(.componentImport(importDef))
                    break
                }

                // Parse function signature (params and result)
                var params: [ComponentFuncType.Param] = []
                var resultType: ComponentDefValType?

                while try parser.takeParenBlockStart("param") {
                    let paramName = try parser.expectString()
                    let paramType = try parseComponentValueType(&parser)
                    params.append(ComponentFuncType.Param(name: paramName, type: paramType))
                    try parser.expect(.rightParen)
                }

                if try parser.takeParenBlockStart("result") {
                    resultType = try parseComponentValueType(&parser)
                    try parser.expect(.rightParen)
                }

                try parser.expect(.rightParen)

                // Create function type
                // Always create a fresh type for each import's inline function type.
                // wasm-tools does not deduplicate inline types created by import desugaring.
                let funcType = ComponentFuncType(params: params, result: resultType, isAsync: isAsync)
                let funcTypeDef = ComponentTypeDef(id: nil, kind: .function(funcType))

                let funcTypeIndex = try currentComponent.typeIndexSpace.addDefinition(funcTypeDef)
                currentComponent.definitions.append(.componentType(funcTypeDef))

                // Add function to componentFunctions
                _ = try currentComponent.componentFunctions.add(
                    ComponentFuncDef(id: funcId, paramNames: params.map(\.name), type: ComponentTypeIndex(rawValue: funcTypeIndex))
                )

                let importDef = ImportDef(
                    importName: importName,
                    descriptor: .function(UInt32(funcTypeIndex))
                )
                currentComponent.definitions.append(.componentImport(importDef))

            case "component":
                let componentId = try parser.takeId()
                _ = try parseImportedComponent(&parser, importName: importName, id: componentId)
                try parser.expect(.rightParen)

            case "core":
                try parser.expectKeyword("module")
                let moduleId = try parser.takeId()
                _ = try parseImportedCoreModule(&parser, importName: importName, id: moduleId)
                try parser.expect(.rightParen)

            case "value":
                // (import "name" (value $id? <valtype>)) (🪙 gated)
                let valueId = try parser.takeId()
                let valType = try parseComponentValueType(&parser)
                try parser.expect(.rightParen)
                let importDef = ImportDef(
                    importName: importName,
                    descriptor: .valueType(valType)
                )
                currentComponent.definitions.append(.componentImport(importDef))
                // Track value in the value index space
                try currentComponent.valuesMap.add(ValueDef(id: valueId))

            default:
                throw WatParserError("Unsupported import descriptor '\(descKeyword)'", location: parser.lexer.location())
            }
        }

        /// Parses the type use or instance type of an instance import, adds the instance, and returns its index.
        private mutating func parseImportedInstance(
            _ parser: inout Parser, importName: ComponentExternName, id: Name?
        ) throws(WatParserError) -> Int {
            let typeIndex: Int
            if let typeRef = try takeTypeUse(&parser) {
                typeIndex = try resolveRefWithImplicitOuterAlias(typeRef, sort: .componentType)
            } else {
                let decls = try parseInstanceTypeDeclarations(&parser)
                typeIndex = try registerInlineInstanceTypeDef(id: id, decls)
            }
            let instanceIndex = try currentComponent.componentInstancesMap.add(.init(id: id))
            let importDef = ImportDef(importName: importName, descriptor: .instance(UInt32(typeIndex)))
            currentComponent.definitions.append(.componentImport(importDef))
            return instanceIndex
        }

        /// Parses the type use or component type of a component import, adds the component, and returns its index.
        private mutating func parseImportedComponent(
            _ parser: inout Parser, importName: ComponentExternName, id: Name?
        ) throws(WatParserError) -> Int {
            let componentIndex = try currentComponent.componentsMap.add(.init(id: id))
            let typeIndex: Int
            if let typeRef = try takeTypeUse(&parser) {
                typeIndex = try resolveRefWithImplicitOuterAlias(typeRef, sort: .componentType)
            } else {
                let decls = try parseComponentTypeDeclarations(&parser)
                typeIndex = try registerInlineComponentTypeDef(ComponentTypeDef(id: nil, kind: .component(decls)))
            }
            let importDef = ImportDef(importName: importName, descriptor: .component(UInt32(typeIndex)))
            currentComponent.definitions.append(.componentImport(importDef))
            return componentIndex
        }

        /// Parses the type use or module type of a core module import, adds the module, and returns its index.
        private mutating func parseImportedCoreModule(
            _ parser: inout Parser, importName: ComponentExternName, id: Name?
        ) throws(WatParserError) -> Int {
            let coreTypeIndex: Int
            if let typeRef = try takeTypeUse(&parser) {
                coreTypeIndex = try resolveRefWithImplicitOuterAlias(typeRef, sort: .coreType)
            } else {
                let moduleType = try parseCoreModuleTypeBody(&parser)
                let coreTypeDef = CoreTypeDef(id: nil, kind: .module(moduleType))
                coreTypeIndex = try currentComponent.coreTypesMap.add(coreTypeDef)
                currentComponent.definitions.append(.coreType(coreTypeDef))
            }
            let moduleIndex = try currentComponent.coreModulesMap.add(.init(id: id))
            let importDef = ImportDef(importName: importName, descriptor: .coreModule(UInt32(coreTypeIndex)))
            currentComponent.definitions.append(.componentImport(importDef))
            return moduleIndex
        }

        /// Syntax: (export $id? "name" (func $ref)) or (export "name" (func $instance "exportname"))
        private mutating func parseComponentExport(_ parser: inout Parser, location: Location) throws(WatParserError) {
            let exportId = try parser.takeId()
            let exportName = try parseComponentExternName(&parser)
            try parser.expect(.leftParen)
            let descKeyword = try parser.expectKeyword()

            let descriptor: ExternDesc
            switch descKeyword {
            case "func":
                // Check if it's (func $idx) or (func $instance "name" ...)
                let firstArg = try parser.expectIndexOrId()
                if let exportedName = try parser.takeString() {
                    let funcIndex = try desugarChainedProjection(&parser, instanceRef: firstArg, firstExportName: exportedName, finalSort: .func)
                    descriptor = .function(funcIndex)
                } else {
                    // It's (func $idx) - direct function index
                    let funcIndex = try currentComponent.componentFunctions.resolveIndex(use: firstArg)
                    descriptor = .function(UInt32(funcIndex))
                }
                try parser.expect(.rightParen)

            case "instance":
                let firstArg = try parser.expectIndexOrId()
                if let exportedName = try parser.takeString() {
                    descriptor = .instance(try desugarChainedProjection(&parser, instanceRef: firstArg, firstExportName: exportedName, finalSort: .instance))
                } else {
                    descriptor = .instance(try UInt32(currentComponent.componentInstancesMap.resolveIndex(use: firstArg)))
                }
                try parser.expect(.rightParen)

            case "type":
                let typeRef = try parser.expectIndexOrId()
                if let exportName = try parser.takeString() {
                    descriptor = .type(try desugarChainedProjection(&parser, instanceRef: typeRef, firstExportName: exportName, finalSort: .type), nil)
                } else {
                    descriptor = .type(try UInt32(resolveRefWithImplicitOuterAlias(typeRef, sort: .componentType)), nil)  // exports don't have bounds
                }
                try parser.expect(.rightParen)

            case "component":
                let firstArg = try parser.expectIndexOrId()
                if let exportedName = try parser.takeString() {
                    descriptor = .component(try desugarChainedProjection(&parser, instanceRef: firstArg, firstExportName: exportedName, finalSort: .component))
                } else {
                    descriptor = .component(try UInt32(resolveRefWithImplicitOuterAlias(firstArg, sort: .component)))
                }
                try parser.expect(.rightParen)

            case "value":
                let valueRef = try parser.expectIndexOrId()
                descriptor = .value(try UInt32(currentComponent.valuesMap.resolveIndex(use: valueRef)))
                try parser.expect(.rightParen)

            case "core":
                try parser.expectKeyword("module")
                let firstArg = try parser.expectIndexOrId()
                if let exportedName = try parser.takeString() {
                    descriptor = .module(try desugarChainedProjection(&parser, instanceRef: firstArg, firstExportName: exportedName, finalSort: .core(.module)))
                } else {
                    descriptor = .module(try UInt32(resolveRefWithImplicitOuterAlias(firstArg, sort: .coreModule)))
                }
                try parser.expect(.rightParen)

            default:
                throw WatParserError("Unsupported export descriptor '\(descKeyword)'", location: parser.lexer.location())
            }

            // Every export creates a new index in its sort's index space
            // (Component Model binary spec: exports produce new indices)
            switch descriptor {
            case .type:
                try currentComponent.typeIndexSpace.addExport(name: exportId)
            case .instance:
                _ = try currentComponent.componentInstancesMap.add(.init(id: exportId))
            case .function:
                let funcDef = ComponentFuncDef(
                    id: exportId,
                    paramNames: [],
                    type: nil
                )
                _ = try currentComponent.componentFunctions.add(funcDef)
            case .component:
                _ = try currentComponent.componentsMap.add(.init(id: exportId))
            case .module, .coreModule:
                _ = try currentComponent.coreModulesMap.add(.init(id: exportId))
            case .value:
                try currentComponent.valuesMap.add(ValueDef(id: exportId))
            default:
                break
            }

            // Parse optional type annotation: (func ...) or (type ...) etc. after the main descriptor
            var typeAnnotation: ExportTypeAnnotation? = nil
            // Deferred annotation type definition: must be appended after the export since
            // annotation types can reference the alias created by the export (e.g., $t' in
            // `(export $t' "t" (type $t)) ... (func (param "x" $t'))`)
            var deferredAnnotationTypeDef: ComponentTypeDef? = nil
            if try parser.peek(.leftParen) != nil {
                // There's a type annotation. Parse it as an inline function/instance/component type
                try parser.expect(.leftParen)
                let annotKeyword = try parser.expectKeyword()
                switch annotKeyword {
                case "func":
                    // Parse inline function type annotation
                    let isAsync = try takeAsyncKeyword(&parser)
                    var params: [ComponentFuncType.Param] = []
                    var resultType: ComponentDefValType?
                    while try parser.takeParenBlockStart("param") {
                        let paramName = try parser.expectString()
                        let paramType = try parseComponentValueType(&parser)
                        params.append(ComponentFuncType.Param(name: paramName, type: paramType))
                        try parser.expect(.rightParen)
                    }
                    if try parser.takeParenBlockStart("result") {
                        resultType = try parseComponentValueType(&parser)
                        try parser.expect(.rightParen)
                    }
                    try parser.expect(.rightParen)
                    // Extract composite value types (own, borrow, etc.) from the
                    // annotation function type into separate type definitions
                    let rawFuncType = ComponentFuncType(params: params, result: resultType, isAsync: isAsync)
                    let funcType = try extractAnnotationFuncTypeComposites(rawFuncType)
                    let typeDef = ComponentTypeDef(id: nil, kind: .function(funcType))
                    let typeIndex = try currentComponent.typeIndexSpace.addDefinition(typeDef)
                    deferredAnnotationTypeDef = typeDef
                    typeAnnotation = ExportTypeAnnotation(typeIndex: typeIndex, kind: .function)
                case "instance":
                    // Parse inline instance type annotation
                    let decls = try parseInstanceTypeDeclarations(&parser)
                    try parser.expect(.rightParen)
                    let typeDef = ComponentTypeDef(id: nil, kind: .instance(decls))
                    let typeIndex = try registerInlineComponentTypeDef(typeDef)
                    typeAnnotation = ExportTypeAnnotation(typeIndex: typeIndex, kind: .instance)
                case "component":
                    // Parse inline component type annotation
                    let decls = try parseComponentTypeDeclarations(&parser)
                    try parser.expect(.rightParen)
                    let typeDef = ComponentTypeDef(id: nil, kind: .component(decls))
                    let typeIndex = try registerInlineComponentTypeDef(typeDef)
                    typeAnnotation = ExportTypeAnnotation(typeIndex: typeIndex, kind: .component)
                default:
                    throw WatParserError("Unsupported export type annotation '\(annotKeyword)'", location: parser.lexer.location())
                }
            }

            // Append annotation type def before the export that references it
            if let typeDef = deferredAnnotationTypeDef {
                currentComponent.definitions.append(.componentType(typeDef))
            }
            let exportDef = ExportDef(
                exportName: exportName,
                descriptor: descriptor,
                typeAnnotation: typeAnnotation
            )
            currentComponent.definitions.append(.componentExport(exportDef))
        }

        /// Resolves `ref` in the current component's `sort` index space. A `$name` the current
        /// component does not declare resolves through an implicit outer alias of the nearest
        /// enclosing component that does.
        private mutating func resolveRefWithImplicitOuterAlias(
            _ ref: Parser.IndexOrId,
            sort: OuterAliasKey.Sort
        ) throws(WatParserError) -> Int {
            guard case .id(let name, _) = ref else {
                return try currentComponent.resolveIndex(use: ref, in: sort)
            }
            if let index = currentComponent.index(of: name.value, in: sort) {
                return index
            }
            let currentDepth = componentStack.count - 1
            for depth in stride(from: currentDepth - 1, through: 0, by: -1) {
                guard let targetIndex = componentStack[depth].index(of: name.value, in: sort) else { continue }
                let key = OuterAliasKey(sort: sort, outerCount: UInt32(currentDepth - depth), targetIndex: UInt32(targetIndex))
                if let cached = currentComponent.implicitOuterAliasCache[key] {
                    return cached
                }
                let index = try currentComponent.addOuterAliasEntry(sort, id: name)
                currentComponent.implicitOuterAliasCache[key] = index
                currentComponent.definitions.append(
                    .alias(
                        ComponentAlias(
                            sort: sort.aliasSort,
                            target: .outer(outerCount: key.outerCount, targetIndex: key.targetIndex),
                            bindingId: name
                        )))
                return index
            }
            throw WatParserError("\(sort.displayName) '\(name.value)' not found in any enclosing scope", location: name.location)
        }

        /// Parse a start definition: (start $func (value $v)* (result (value $r?))*)
        private mutating func parseComponentStart(_ parser: inout Parser, location: Location) throws(WatParserError) {
            let funcRef = try UInt32(currentComponent.componentFunctions.resolveIndex(use: parser.expectIndexOrId()))

            var args: [UInt32] = []
            while try parser.takeParenBlockStart("value") {
                let valueRef = try parser.expectIndexOrId()
                try parser.expect(.rightParen)
                args.append(try UInt32(currentComponent.valuesMap.resolveIndex(use: valueRef)))
            }

            var resultCount = 0
            while try parser.takeParenBlockStart("result") {
                try parser.expect(.leftParen)
                try parser.expectKeyword("value")
                let resultId = try parser.takeId()  // optional result binding id
                // Track result value in the value index space
                try currentComponent.valuesMap.add(ValueDef(id: resultId))
                try parser.expect(.rightParen)
                try parser.expect(.rightParen)
                resultCount += 1
            }

            let startDef = StartDef(funcRef: funcRef, args: args, resultCount: resultCount)
            currentComponent.definitions.append(.componentStart(startDef))
        }

        /// Parses a top-level canon definition: `(canon lift ... (func $id? <type>?))`, or a
        /// definition that produces a core function, `(canon <op> ... (core func $id?))`.
        private mutating func parseTopLevelCanon(_ parser: inout Parser, location: Location) throws(WatParserError) {
            let operation = try parser.expectKeyword()
            if operation == "lift" {
                try parseTopLevelCanonLift(&parser)
            } else {
                try parseCoreFuncCanon(&parser, operation: operation, form: .trailing, location: location)
            }
        }

        /// Where a canon definition that produces a core function binds that function's `$id`.
        private enum CoreFuncCanonForm {
            /// `(core func $id? (canon <op> ...))`; the parse closes `(canon ...)`.
            case nested(id: Name?)
            /// `(canon <op> ... (core func $id?))`; the parse consumes the trailing block.
            case trailing
        }

        /// Parses the rest of a canon definition that produces a core function, after its operation
        /// keyword (`lower`, `resource.new`, `resource.drop`, `resource.rep` or an async built-in),
        /// then registers the core function and appends the canon definition.
        private mutating func parseCoreFuncCanon(
            _ parser: inout Parser,
            operation: String,
            form: CoreFuncCanonForm,
            location: Location
        ) throws(WatParserError) {
            let kind: CanonDef.Kind
            var options: [CanonDef.Option] = []
            switch operation {
            case "lower":
                kind = .lower(try parseCanonLowerFuncRef(&parser))
                let stopBefore: String?
                switch form {
                case .nested: stopBefore = nil
                case .trailing: stopBefore = "core"
                }
                options = try desugarCanonOptions(try parseCanonOptionList(&parser, stopBefore: stopBefore))
            case "resource.new":
                kind = .resourceNew(try parseCanonTypeIndex(&parser))
            case "resource.drop":
                kind = .resourceDrop(try parseCanonTypeIndex(&parser))
            case "resource.rep":
                kind = .resourceRep(try parseCanonTypeIndex(&parser))
            default:
                guard features.contains(.componentModelAsync), let opcode = asyncCanonOpcode(forToken: operation) else {
                    throw WatParserError("Unknown canon operation '\(operation)'", location: parser.lexer.location())
                }
                kind = .asyncBuiltin(opcode: opcode, immediate: try parseAsyncCanonImmediate(opcode, &parser, location: location))
            }

            let coreFuncId: Name?
            switch form {
            case .nested(let id):
                coreFuncId = id
                try parser.expect(.rightParen)
            case .trailing:
                try parser.expectParenBlockStart("core")
                try parser.expectKeyword("func")
                coreFuncId = try parser.takeId()
                try parser.expect(.rightParen)
            }

            try currentComponent.coreFunctionsMap.add(CoreAliasDef(id: coreFuncId))
            currentComponent.definitions.append(.canon(CanonDef(kind: kind, options: options, liftTypeIndex: nil)))
        }

        /// A `(canon lift (core func ...) <options>*)` whose function type is not parsed yet.
        private struct CanonLift {
            let coreFunction: FuncIndex
            let options: [ParsedCanonOption]
        }

        /// Parses `(core func ...) <options>*` after `canon lift`, stopping before
        /// `(stopBefore ...)`, or before the closing `)` when `stopBefore` is nil.
        private mutating func parseCanonLift(_ parser: inout Parser, stopBefore: String?) throws(WatParserError) -> CanonLift {
            let coreFunction = try parseCoreFunctionIndex(&parser)
            let options = try parseCanonOptionList(&parser, stopBefore: stopBefore)
            return CanonLift(coreFunction: coreFunction, options: options)
        }

        /// Appends what a `canon lift` desugars into after its function type at `typeIndex`: an
        /// alias for a `(core func $instance "name")` reference, the aliases its options need,
        /// and the canon definition.
        private mutating func emitCanonLift(_ lift: CanonLift, typeIndex: Int) throws(WatParserError) {
            let coreFunction = try resolveCoreFunction(lift.coreFunction)
            let options = try desugarCanonOptions(lift.options)
            currentComponent.definitions.append(
                .canon(CanonDef(kind: .lift(coreFunction), options: options, liftTypeIndex: typeIndex)))
        }

        /// Returns `existing`, or appends a definition of `funcType` and returns its type index.
        /// Inline function types are not deduplicated, matching `wasm-tools`.
        private mutating func functionTypeIndex(existing: Int?, _ funcType: ComponentFuncType) throws(WatParserError) -> Int {
            if let existing {
                return existing
            }
            return try registerInlineComponentTypeDef(ComponentTypeDef(kind: .function(funcType)))
        }

        /// Parses `(core func ...) <options>* (func $id? <type>?)` after a top-level `canon lift`.
        private mutating func parseTopLevelCanonLift(_ parser: inout Parser) throws(WatParserError) {
            let lift = try parseCanonLift(&parser, stopBefore: "func")

            try parser.expect(.leftParen)
            try parser.expectKeyword("func")
            let funcId = try parser.takeId()
            let isAsync = try takeAsyncKeyword(&parser)
            var parameters = [ComponentFuncType.Param]()
            var resultType: ComponentDefValType?
            var existingTypeRef: Int?
            while try parser.take(.leftParen) {
                let keyword = try parser.expectKeyword()
                switch keyword {
                case "param":
                    parameters.append(try self.parseComponentFuncParam(&parser))
                case "result":
                    resultType = try parseComponentValueType(&parser)
                case "type":
                    guard !isAsync else {
                        throw WatParserError("async cannot be combined with a type reference", location: parser.lexer.location())
                    }
                    let typeRef = try parser.expectIndexOrId()
                    existingTypeRef = try currentComponent.resolveTypeIndex(use: typeRef)
                default:
                    throw WatParserError(
                        "Unknown component function keyword \(keyword) in canon lift",
                        location: parser.lexer.location()
                    )
                }
                try parser.expect(.rightParen)
            }
            try parser.expect(.rightParen)

            let typeIndex = try functionTypeIndex(existing: existingTypeRef, ComponentFuncType(params: parameters, result: resultType, isAsync: isAsync))
            try emitCanonLift(lift, typeIndex: typeIndex)
            _ = try currentComponent.componentFunctions.add(
                ComponentFuncDef(id: funcId, paramNames: parameters.map(\.name), type: ComponentTypeIndex(rawValue: typeIndex))
            )
        }

        /// Parse a component-level alias definition
        /// Syntax: (alias core export $instance "name" (core <sort> $bindingId))
        ///         (alias export $instance "name" (<sort> $bindingId))
        private mutating func parseComponentAlias(_ parser: inout Parser, location: Location) throws(WatParserError) {
            let aliasKeyword = try parser.expectKeyword()

            switch aliasKeyword {
            case "core":
                // Core alias: (alias core export $instance "name" (core <sort> $bindingId))
                try parser.expectKeyword("export")
                let instanceIndex = try parser.expectIndexOrId()
                let exportName = try parser.expectString()

                // Parse: (core <sort> $bindingId)
                try parser.expect(.leftParen)
                try parser.expectKeyword("core")
                let coreSort = try parseCoreDefSort(&parser)
                let bindingId = try parser.takeId()
                try parser.expect(.rightParen)  // Close (core <sort> ...)

                try emitCoreExportAlias(
                    sort: coreSort,
                    coreInstanceIndex: instanceIndex,
                    exportName: exportName,
                    bindingId: bindingId
                )

            case "export":
                // Component alias from instance export: (alias export $instance "name" (<sort> $bindingId))
                let instanceIndex = try parser.expectIndexOrId()
                let exportName = try parser.expectString()

                // Parse: (<sort> $bindingId)
                try parser.expect(.leftParen)
                let sort = try parseComponentDefSort(&parser)
                let bindingId = try parser.takeId()
                try parser.expect(.rightParen)  // Close (<sort> ...)

                try emitComponentExportAlias(
                    sort: sort,
                    instanceIndex: instanceIndex,
                    exportName: exportName,
                    bindingId: bindingId
                )

            case "outer":
                // (alias outer <$ComponentName|count> <$typeId|idx> (<sort> $bindingId?))
                let scope = try parser.expectIndexOrId()
                let targetRef = try parser.expectIndexOrId()

                // Parse sort: (type $id?) | (core type $id?) | (core module $id?) | (component $id?)
                try parser.expect(.leftParen)
                let sort: OuterAliasKey.Sort
                let sortKw = try parser.expectKeyword()
                switch sortKw {
                case "type":
                    sort = .componentType
                case "component":
                    sort = .component
                case "core":
                    let coreKw = try parser.expectKeyword()
                    switch coreKw {
                    case "type": sort = .coreType
                    case "module": sort = .coreModule
                    default: throw WatParserError("Unknown outer alias core sort '\(coreKw)'", location: parser.lexer.location())
                    }
                default:
                    throw WatParserError("Unknown outer alias sort '\(sortKw)'", location: parser.lexer.location())
                }
                let bindingId = try parser.takeId()
                try parser.expect(.rightParen)

                let (outerCount, targetIndex) = try resolveScopedType(targetRef, sort: sort, scope: scope)

                _ = try currentComponent.addOuterAliasEntry(sort, id: bindingId)
                currentComponent.definitions.append(
                    .alias(
                        ComponentAlias(
                            sort: sort.aliasSort,
                            target: .outer(outerCount: outerCount, targetIndex: targetIndex),
                            bindingId: bindingId
                        )))

            default:
                throw WatParserError("Unsupported alias keyword '\(aliasKeyword)'", location: parser.lexer.location())
            }
        }

        /// Parses instance exports `(export "name" (<sort> $ref))`, desugaring a projection `(<sort> $inst "name" ...)` into alias exports.
        private mutating func parseInstanceExports(_ parser: inout Parser) throws(WatParserError) -> [ComponentInstanceExport] {
            var exports = [ComponentInstanceExport]()
            while try parser.takeParenBlockStart("export") {
                let exportName = try parseComponentExternName(&parser)
                try parser.expect(.leftParen)
                let sort = try parseComponentDefSort(&parser)
                let ref: Parser.IndexOrId
                switch sort {
                case .type, .func, .instance, .component, .core(.module):
                    let baseRef = try parser.expectIndexOrId()
                    if let exportedName = try parser.takeString() {
                        let index = try desugarChainedProjection(&parser, instanceRef: baseRef, firstExportName: exportedName, finalSort: sort)
                        ref = .index(index, parser.lexer.location())
                    } else {
                        ref = baseRef
                    }
                case .core(let coreSort):
                    throw WatParserError("Unsupported core export sort '\(coreSort.keyword)'", location: parser.lexer.location())
                case .value:
                    throw WatParserError("Unsupported export sort 'value'", location: parser.lexer.location())
                }
                try parser.expect(.rightParen)
                try parser.expect(.rightParen)
                exports.append(ComponentInstanceExport(name: exportName, sort: sort, ref: try resolveInstanceOperand(sort, ref)))
            }
            return exports
        }

        private func resolveInstanceOperand(_ sort: ComponentDefSort, _ ref: Parser.IndexOrId) throws(WatParserError) -> UInt32 {
            switch sort {
            case .type: try UInt32(currentComponent.resolveTypeIndex(use: ref))
            case .func: try UInt32(currentComponent.componentFunctions.resolveIndex(use: ref))
            case .instance: try UInt32(currentComponent.componentInstancesMap.resolveIndex(use: ref))
            case .component: try UInt32(currentComponent.componentsMap.resolveIndex(use: ref))
            case .core(.module): try UInt32(currentComponent.coreModulesMap.resolveIndex(use: ref))
            case .value, .core:
                throw WatParserError("Unsupported instance operand sort \(sort.text)", location: ref.location)
            }
        }

        private mutating func parseComponentInstance(_ parser: inout Parser, location: Location) throws(WatParserError) {
            let instanceId = try parser.takeId()

            let inlineExports = try parseInlineExports(&parser)

            if let importName = try takeInlineImport(&parser) {
                let instanceIndex = try parseImportedInstance(&parser, importName: importName, id: instanceId)
                emitInlineExports(inlineExports, descriptor: .instance(UInt32(instanceIndex)))
                return
            }

            // Empty instance body: no (export ...) or (instantiate ...) inside.
            if try parser.peek(.rightParen) != nil {
                let instanceIndex = try currentComponent.componentInstancesMap.add(.init(id: instanceId))
                currentComponent.definitions.append(.componentInstance(ComponentInstanceDef(id: instanceId, componentRef: nil, arguments: [])))
                emitInlineExports(inlineExports, descriptor: .instance(UInt32(instanceIndex)))
                return
            }

            // Check if this is a value-based instance (export ...) or instantiate
            guard let nextKeyword = try parser.peekKeywordAfterLeftParen() else {
                throw WatParserError("Expected (instantiate ...) or (export ...) or (import ...)", location: parser.lexer.location())
            }

            if nextKeyword == "export" {
                // Value-based instance: (instance $id (export "name" (<sort> $ref)) ...)
                let exports = try parseInstanceExports(&parser)

                let instanceIndex = try currentComponent.componentInstancesMap.add(.init(id: instanceId))
                currentComponent.definitions.append(.componentInstance(ComponentInstanceDef(id: instanceId, componentRef: nil, arguments: [], exports: exports)))
                emitInlineExports(inlineExports, descriptor: .instance(UInt32(instanceIndex)))
                return
            }

            try parser.expect(.leftParen)
            try parser.expectKeyword("instantiate")

            // Component reference: either a direct index/id or a projection (component $inst "name")
            let componentRef: UInt32
            if let directRef = try parser.takeIndexOrId() {
                componentRef = try UInt32(resolveRefWithImplicitOuterAlias(directRef, sort: .component))
            } else {
                // Must be (component $inst "name") projection
                try parser.expect(.leftParen)
                try parser.expectKeyword("component")
                let instRef = try parser.expectIndexOrId()
                let exportedName = try parser.expectString()
                try parser.expect(.rightParen)

                let idx = try emitComponentExportAlias(
                    sort: .component,
                    instanceIndex: instRef,
                    exportName: exportedName
                )
                componentRef = UInt32(idx)
            }
            var arguments = [ComponentInstanceArgument]()

            while try parser.takeParenBlockStart("with") {
                let argName = try parser.expectString()
                try parser.expect(.leftParen)
                let sort = try parseComponentDefSort(&parser)
                let ref: Parser.IndexOrId
                switch sort {
                case .instance:
                    // (instance $ref) or (instance $inst "name") or (instance (export "name" (<sort> $ref)) ...)
                    if let instanceRef = try parser.takeIndexOrId() {
                        if let exportName = try parser.takeString() {
                            let instanceIndex = try desugarChainedProjection(
                                &parser, instanceRef: instanceRef,
                                firstExportName: exportName, finalSort: .instance
                            )
                            ref = .index(instanceIndex, parser.lexer.location())
                        } else {
                            ref = instanceRef
                        }
                    } else {
                        // Inline anonymous value-based instance
                        let exports = try parseInstanceExports(&parser)
                        let idx = try currentComponent.componentInstancesMap.add(.init(id: nil))
                        currentComponent.definitions.append(.componentInstance(ComponentInstanceDef(id: nil, componentRef: nil, arguments: [], exports: exports)))
                        ref = .index(UInt32(idx), location)
                    }
                case .type, .core(.module):
                    let baseRef = try parser.expectIndexOrId()
                    if let exportName = try parser.takeString() {
                        let index = try desugarChainedProjection(&parser, instanceRef: baseRef, firstExportName: exportName, finalSort: sort)
                        ref = .index(index, parser.lexer.location())
                    } else {
                        ref = baseRef
                    }
                case .component:
                    let componentRef = try parser.expectIndexOrId()
                    let resolvedIndex = try resolveRefWithImplicitOuterAlias(componentRef, sort: .component)
                    ref = .index(UInt32(resolvedIndex), parser.lexer.location())
                case .func:
                    // (func $instance "exportName" ...) or (func $ref)
                    let firstRef = try parser.expectIndexOrId()
                    if let exportName = try parser.takeString() {
                        // Chained projection: (func $inst "a" "b" ... "z")
                        let funcIndex = try desugarChainedProjection(&parser, instanceRef: firstRef, firstExportName: exportName, finalSort: .func)
                        ref = .index(funcIndex, location)
                    } else {
                        // (func $ref) - direct function reference
                        let funcIndex = try currentComponent.componentFunctions.resolveIndex(use: firstRef)
                        ref = .index(UInt32(funcIndex), location)
                    }
                case .core(let coreSort):
                    throw WatParserError(
                        "Unsupported core sort '\(coreSort.keyword)' in instantiation argument",
                        location: parser.lexer.location()
                    )
                case .value:
                    throw WatParserError("Unsupported component instance argument kind 'value'", location: parser.lexer.location())
                }

                try parser.expect(.rightParen)  // Close (instance ...)
                try parser.expect(.rightParen)  // Close (with ...)
                arguments.append(ComponentInstanceArgument(name: argName, sort: sort, ref: try resolveInstanceOperand(sort, ref)))
            }

            try parser.expect(.rightParen)  // Close (instantiate ...)

            let instanceIndex = try currentComponent.componentInstancesMap.add(.init(id: instanceId))
            currentComponent.definitions.append(.componentInstance(ComponentInstanceDef(id: instanceId, componentRef: componentRef, arguments: arguments)))
            emitInlineExports(inlineExports, descriptor: .instance(UInt32(instanceIndex)))
        }

        /// Parse a component type definition (func, instance, component, or primitive) with optional inline exports
        private mutating func parseComponentTypeDef(_ parser: inout Parser) throws(WatParserError) {
            let typeId = try parser.takeId()

            let inlineExports = try parseInlineExports(&parser)

            let kind: ComponentTypeDef.Kind
            var pendingDestructorRef: FuncIndex? = nil  // For resource types with destructors
            if try parser.take(.leftParen) {
                // Parenthesized type constructor
                let typeKeyword = try parser.expectKeyword()

                switch typeKeyword {
                case "func":
                    let isAsync = try takeAsyncKeyword(&parser)
                    let params = try parseFuncParams(&parser)
                    var resultType: ComponentDefValType?
                    if try parser.takeParenBlockStart("result") {
                        resultType = try parseComponentValueType(&parser)
                        try parser.expect(.rightParen)
                    }
                    kind = .function(ComponentFuncType(params: params, result: resultType, isAsync: isAsync))
                    try parser.expect(.rightParen)

                case "instance":
                    let instanceTypeDef = try parseInstanceTypeDeclarations(&parser, typeName: typeId?.value)
                    kind = .instance(instanceTypeDef)
                    try parser.expect(.rightParen)

                case "component":
                    let componentTypeDef = try parseComponentTypeDeclarations(&parser, typeName: typeId?.value)
                    kind = .component(componentTypeDef)
                    try parser.expect(.rightParen)

                case "record", "variant", "flags", "enum", "list", "tuple", "option", "result",
                    "own", "borrow", "stream", "future":
                    let valueType = try parseCompositeValueTypeBody(
                        keyword: typeKeyword, &parser,
                        recurse: { (p: inout ComponentWatParser, parser: inout Parser) throws(WatParserError) -> ComponentDefValType in
                            try p.parseComponentValueType(&parser)
                        },
                        resolveTypeRef: { (p: inout ComponentWatParser, ref: Parser.IndexOrId) throws(WatParserError) -> ComponentTypeIndex in
                            let index = try p.resolveRefWithImplicitOuterAlias(ref, sort: .componentType)
                            return ComponentTypeIndex(rawValue: index)
                        },
                        toInlined: { (p: inout ComponentWatParser, valueType: ComponentDefValType) throws(WatParserError) -> ComponentValType in
                            try p.toInlinedValueType(valueType)
                        }
                    )
                    kind = .value(valueType)

                case "resource":
                    // Parse: (resource (rep i32) [(dtor (func $instance "export"))])
                    // Check for (rep i32)
                    if try parser.takeParenBlockStart("rep") {
                        let repType = try parser.expectKeyword()
                        guard repType == "i32" else {
                            throw WatParserError(
                                "resources can only be represented by `i32`",
                                location: parser.lexer.location()
                            )
                        }
                        try parser.expect(.rightParen)
                    }

                    // Check for optional destructor (dtor (func $instance "export"))
                    if try parser.takeParenBlockStart("dtor") {
                        // Parse (func $instance "export")
                        try parser.expect(.leftParen)
                        try parser.expectKeyword("func")
                        let instanceRef = try parser.expectIndexOrId()
                        let exportName = try parser.expectString()
                        try parser.expect(.rightParen)
                        try parser.expect(.rightParen)

                        // Store the destructor reference; an alias is created before the type.
                        pendingDestructorRef = .export(instance: instanceRef, exportName: exportName)
                    }

                    try parser.expect(.rightParen)

                    // If there's a destructor, emit an alias for it first
                    // This must happen BEFORE the type definition is added to definitions
                    var destructorCoreFuncIndex: ComponentFuncIndex? = nil
                    if case .export(let instanceRef, let exportName) = pendingDestructorRef {
                        let coreFuncIndex = try emitCoreExportAlias(sort: .func, coreInstanceIndex: instanceRef, exportName: exportName)
                        destructorCoreFuncIndex = ComponentFuncIndex(coreFuncIndex)
                    }

                    // Create resource type with the actual destructor index (not sentinel)
                    let resourceType = ComponentDefValType.resource(destructor: destructorCoreFuncIndex)
                    kind = .value(resourceType)

                default:
                    throw WatParserError(
                        "Unsupported type definition keyword \(typeKeyword)",
                        location: parser.lexer.location()
                    )
                }
            } else {
                // Shorthand: primitive value type keyword directly (e.g., `bool`, `u8`, etc.)
                let primitiveType = try parseComponentValueType(&parser)
                kind = .value(primitiveType)
            }

            let typeDef = ComponentTypeDef(id: typeId, kind: kind)
            let typeIndex = try self.currentComponent.typeIndexSpace.addDefinition(typeDef)

            // Add the type definition to fields
            self.currentComponent.definitions.append(.componentType(typeDef))

            // Generate exports for inline export annotations (after the type)
            emitInlineExports(inlineExports, descriptor: .type(UInt32(typeIndex), nil))
        }

        private mutating func parseModuleInstanceArguments(_ parser: inout Parser) throws(WatParserError) -> CoreInstanceDef.Argument {
            try parser.expectKeyword("with")
            let importName = try parser.expectString()
            try parser.expect(.leftParen)

            try parser.expectKeyword("instance")
            let index: UInt32
            if try parser.peek(.leftParen) != nil {
                let exports = try parseCoreExports(&parser)
                let instance = CoreInstanceDef(form: .exports(exports))
                index = try UInt32(currentComponent.coreInstancesMap.add(.init(id: nil)))
                currentComponent.definitions.append(.coreInstance(instance))
            } else {
                index = try UInt32(currentComponent.coreInstancesMap.resolveIndex(use: parser.expectIndexOrId()))
            }
            try parser.expect(.rightParen)
            return .init(importName: importName, instanceIndex: index)
        }

        /// Parse a sequence of (export "name" (<sort> $ref)) entries for core instances.
        private mutating func parseCoreExports(_ parser: inout Parser) throws(WatParserError) -> [CoreInstanceDef.Export] {
            var exports: [CoreInstanceDef.Export] = []
            while try parser.takeParenBlockStart("export") {
                let exportName = try parser.expectString()
                try parser.expect(.leftParen)
                let sort = try parseCoreDefSort(&parser)
                let indexOrId = try parser.expectIndexOrId()

                let resolvedIndex: UInt32
                if let projectedExport = try parser.takeString() {
                    // Core export projection: (func $coreInst "exportName")
                    resolvedIndex = try UInt32(emitCoreExportAlias(sort: sort, coreInstanceIndex: indexOrId, exportName: projectedExport))
                } else {
                    resolvedIndex = try resolveCoreIndex(sort: sort, ref: indexOrId)
                }

                try parser.expect(.rightParen)  // Close (func/memory/etc.)
                try parser.expect(.rightParen)  // Close (export ...)

                exports.append(.init(name: exportName, sort: sort, index: resolvedIndex))
            }
            return exports
        }

        private mutating func parseCoreDefSort(_ parser: inout Parser) throws(WatParserError) -> CoreDefSort {
            let rawKeyword = try parser.expectKeyword()
            guard let keyword = CoreDefSort(keyword: rawKeyword) else {
                throw WatParserError(
                    "Unexpected core declaration sort '\(rawKeyword)'",
                    location: parser.lexer.location()
                )
            }

            return keyword
        }

        private mutating func parseComponentDefSort(_ parser: inout Parser) throws(WatParserError) -> ComponentDefSort {
            let rawKeyword = try parser.expectKeyword()
            switch rawKeyword {
            case "core":
                return .core(try parseCoreDefSort(&parser))

            case "func": return .func
            case "value": return .value
            case "type": return .type
            case "component": return .component
            case "instance": return .instance

            default:
                throw WatParserError(
                    "Unexpected component declaration sort '\(rawKeyword)'",
                    location: parser.lexer.location()
                )
            }
        }

        private mutating func parseCoreInstanceDef(_ parser: inout Parser) throws(WatParserError) -> CoreInstanceDef {
            let instanceId = try parser.takeId()

            // Check if this is an export-form or instantiate-form instance
            guard let nextKeyword = try parser.peekKeywordAfterLeftParen() else {
                throw WatParserError("Expected (instantiate ...) or (export ...)", location: parser.lexer.location())
            }

            if nextKeyword == "export" {
                // Export-form: (core instance $id (export "name" (func $ref)) ...)
                let exports = try parseCoreExports(&parser)
                return CoreInstanceDef(id: instanceId, form: .exports(exports))
            }

            try parser.expect(.leftParen)
            try parser.expectKeyword("instantiate")

            // Module reference: either a direct index/id or a projection (module $inst "name")
            let instantiatedModuleId: UInt32
            if let directRef = try parser.takeIndexOrId() {
                instantiatedModuleId = try UInt32(resolveRefWithImplicitOuterAlias(directRef, sort: .coreModule))
            } else {
                try parser.expect(.leftParen)
                try parser.expectKeyword("module")
                let instRef = try parser.expectIndexOrId()
                let exportedName = try parser.expectString()
                try parser.expect(.rightParen)

                instantiatedModuleId = try UInt32(
                    emitComponentExportAlias(
                        sort: .core(.module),
                        instanceIndex: instRef,
                        exportName: exportedName
                    ))
            }

            var instantiateArguments = [CoreInstanceDef.Argument]()

            while try parser.take(.leftParen) {
                instantiateArguments.append(try self.parseModuleInstanceArguments(&parser))
                try parser.expect(.rightParen)
            }

            try parser.expect(.rightParen)

            return CoreInstanceDef(
                id: instanceId,
                form: .instantiate(moduleId: instantiatedModuleId, arguments: instantiateArguments)
            )
        }

        /// Parse the body of a core module type definition (alias, import, export declarations).
        private mutating func parseCoreModuleTypeBody(_ parser: inout Parser) throws(WatParserError) -> CoreModuleTypeDef {
            var declarations: [CoreModuleDecl<Parser.IndexOrId>] = []
            var nextModuleTypeIndex = 0
            var typeBindings: [String: Int] = [:]

            func bindType(_ name: Name?) throws(WatParserError) {
                guard let name else { return }
                guard typeBindings[name.value] == nil else {
                    throw WatParserError("Duplicate type binding \(name.value)", location: name.location)
                }
                typeBindings[name.value] = nextModuleTypeIndex
            }

            // Track explicitly declared function types for typeuse resolution:
            // inline types are deduplicated against explicit (type ...) declarations only
            var explicitFuncTypes: [WasmTypes.FunctionType: Int] = [:]

            /// Helper: resolve an inline function type against explicit declarations.
            /// If a matching explicit type exists, returns its type index.
            /// Otherwise creates a new inline type declaration and returns its index.
            func resolveInlineType(_ funcType: WasmTypes.FunctionType) -> Int {
                if let existing = explicitFuncTypes[funcType] {
                    return existing
                }
                let typeIdx = nextModuleTypeIndex
                declarations.append(.type(funcType))
                nextModuleTypeIndex += 1
                return typeIdx
            }

            while try parser.take(.leftParen) {
                let declKeyword = try parser.expectKeyword()
                switch declKeyword {
                case "type":
                    let typeId = try parser.takeId()
                    try parser.expect(.leftParen)
                    try parser.expectKeyword("func")
                    let (parameters, _) = try parser.parseParamList(mayHaveName: true) { parser throws(WatParserError) in
                        try Self.parseCoreValueType(&parser)
                    }
                    let results = try parser.parseResultList { parser throws(WatParserError) in
                        try Self.parseCoreValueType(&parser)
                    }
                    let funcType = WasmTypes.FunctionType(parameters: parameters, results: results)
                    try parser.expect(.rightParen)
                    try bindType(typeId)
                    // Register explicit type declarations for typeuse resolution
                    explicitFuncTypes[funcType] = nextModuleTypeIndex
                    declarations.append(.type(funcType))
                    nextModuleTypeIndex += 1

                case "alias":
                    try parser.expectKeyword("outer")
                    let componentIndex = try parser.expectIndexOrId()
                    let typeIndex = try parser.expectIndexOrId()
                    try parser.expect(.leftParen)
                    let aliasSort = try parseCoreDefSort(&parser)
                    let bindingId = try parser.takeId()
                    try parser.expect(.rightParen)

                    let (resolvedIndex, outerCount) = try resolveOuterReference(componentId: componentIndex, typeIndex: typeIndex, sort: aliasSort)

                    declarations.append(.alias(CoreModuleAlias(targetIndex: UInt32(resolvedIndex), outerCount: UInt32(outerCount))))
                    try bindType(bindingId)
                    nextModuleTypeIndex += 1

                case "import":
                    let moduleName = try parser.expectString()
                    let importName = try parser.expectString()
                    var inlineDecls: [CoreModuleDecl<Parser.IndexOrId>]? = []
                    var tempNextTypeIndex = nextModuleTypeIndex
                    var descriptor = try Self.parseCoreImportDesc(&parser, inlineTypeDecls: &inlineDecls, nextTypeIndex: &tempNextTypeIndex)
                    // Deduplicate inline type declarations
                    if let inlineDecls, !inlineDecls.isEmpty {
                        for decl in inlineDecls {
                            if case .type(let funcType) = decl {
                                let idx = resolveInlineType(funcType)
                                descriptor = .func(typeIndex: .index(UInt32(idx), parser.lexer.location()))
                            }
                        }
                    }
                    declarations.append(
                        .import(
                            CoreModuleImport(
                                moduleName: moduleName,
                                name: importName,
                                descriptor: descriptor
                            )))

                case "export":
                    let exportName = try parser.expectString()
                    var exportInlineDecls: [CoreModuleDecl<Parser.IndexOrId>]? = []
                    var tempNextTypeIndex = nextModuleTypeIndex
                    var descriptor = try Self.parseCoreImportDesc(&parser, inlineTypeDecls: &exportInlineDecls, nextTypeIndex: &tempNextTypeIndex)
                    // Deduplicate inline type declarations
                    if let exportInlineDecls, !exportInlineDecls.isEmpty {
                        for decl in exportInlineDecls {
                            if case .type(let funcType) = decl {
                                let idx = resolveInlineType(funcType)
                                descriptor = .func(typeIndex: .index(UInt32(idx), parser.lexer.location()))
                            }
                        }
                    }
                    declarations.append(
                        .export(
                            CoreModuleExport(
                                name: exportName,
                                descriptor: descriptor
                            )))

                default:
                    throw WatParserError("Unknown module declaration '\(declKeyword)'", location: parser.lexer.location())
                }
                try parser.expect(.rightParen)
            }

            func resolve(_ descriptor: CoreImportDesc<Parser.IndexOrId>) throws(WatParserError) -> CoreImportDesc<UInt32> {
                switch descriptor {
                case .func(.index(let index, _)): return .func(typeIndex: index)
                case .func(.id(let name, let location)):
                    guard let index = typeBindings[name.value] else {
                        throw WatParserError("Unknown core type '\(name.value)'", location: location)
                    }
                    return .func(typeIndex: UInt32(index))
                case .global(let type): return .global(type)
                case .table(let type): return .table(type)
                case .memory(let type): return .memory(type)
                }
            }
            var resolved: [CoreModuleDecl<UInt32>] = []
            resolved.reserveCapacity(declarations.count)
            for declaration in declarations {
                switch declaration {
                case .alias(let alias): resolved.append(.alias(alias))
                case .type(let type): resolved.append(.type(type))
                case .import(let decl):
                    resolved.append(.import(CoreModuleImport(moduleName: decl.moduleName, name: decl.name, descriptor: try resolve(decl.descriptor))))
                case .export(let decl):
                    resolved.append(.export(CoreModuleExport(name: decl.name, descriptor: try resolve(decl.descriptor))))
                }
            }
            return CoreModuleTypeDef(declarations: resolved)
        }

        private mutating func parseCoreTypeDef(_ parser: inout Parser) throws(WatParserError) -> CoreTypeDef {
            let typeId = try parser.takeId()
            try parser.expect(.leftParen)
            let keyword = try parser.expectKeyword()

            let kind: CoreTypeDef.Kind
            switch keyword {
            case "func":
                let (parameters, parameterNames) = try parser.parseParamList(mayHaveName: true) { parser throws(WatParserError) in
                    try Self.parseCoreValueType(&parser)
                }

                let results = try parser.parseResultList { parser throws(WatParserError) in
                    try Self.parseCoreValueType(&parser)
                }

                let funcType = WatParser.FunctionType(
                    signature: WasmTypes.FunctionType(parameters: parameters, results: results),
                    parameterNames: parameterNames
                )
                kind = .function(funcType)

            case "module":
                kind = .module(try parseCoreModuleTypeBody(&parser))

            default:
                throw WatParserError("Unknown core type keyword \(keyword)", location: parser.lexer.location())
            }

            try parser.expect(.rightParen)
            return CoreTypeDef(id: typeId, kind: kind)
        }

        /// Resolver that always throws, used for core types that cannot reference other definitions.
        private struct CoreDummyResolver: NameToIndexResolver {
            let message: String
            func resolveIndex(use: Parser.IndexOrId) throws(WatParserError) -> Int {
                throw WatParserError(message, location: use.location)
            }
        }

        private static func parseCoreValueType(_ parser: inout Parser) throws(WatParserError) -> WasmTypes.ValueType {
            var tempParser = WatParser(parser: parser)
            let unresolvedType = try tempParser.valueType()
            parser = tempParser.parser

            // Core types must be simple value types (i32, i64, f32, f64), not type references.
            // Resolve immediately using a dummy resolver since these types don't reference other definitions.
            return try unresolvedType.resolve(CoreDummyResolver(message: "Core value types cannot reference other types"))
        }

        /// Parse a core import/export descriptor: (func (type N)) | (global ...) | (table ...) | (memory ...)
        /// Consumes the outer parentheses.
        private static func parseCoreImportDesc(
            _ parser: inout Parser,
            inlineTypeDecls: inout [CoreModuleDecl<Parser.IndexOrId>]?,
            nextTypeIndex: inout Int
        ) throws(WatParserError) -> CoreImportDesc<Parser.IndexOrId> {
            try parser.expect(.leftParen)
            let descKeyword = try parser.expectKeyword()
            let descriptor: CoreImportDesc<Parser.IndexOrId>
            switch descKeyword {
            case "func":
                // Skip optional export item id (e.g., (func $name))
                _ = try parser.takeId()
                if try parser.takeParenBlockStart("type") {
                    // (func (type N) [(param ...) (result ...)])
                    let typeIndex = try parser.expectIndexOrId()
                    try parser.expect(.rightParen)
                    // Skip any trailing inline param/result annotations (they must
                    // match the referenced type but don't affect the descriptor)
                    _ = try parser.parseParamList(mayHaveName: true) { parser throws(WatParserError) in
                        try parseCoreValueType(&parser)
                    }
                    _ = try parser.parseResultList { parser throws(WatParserError) in
                        try parseCoreValueType(&parser)
                    }
                    descriptor = .func(typeIndex: typeIndex)
                } else {
                    // Inline function type or bare (func): parse params/results
                    let (parameters, _) = try parser.parseParamList(mayHaveName: true) { parser throws(WatParserError) in
                        try parseCoreValueType(&parser)
                    }
                    let results = try parser.parseResultList { parser throws(WatParserError) in
                        try parseCoreValueType(&parser)
                    }
                    let funcType = WasmTypes.FunctionType(parameters: parameters, results: results)
                    let typeIdx = nextTypeIndex
                    nextTypeIndex += 1
                    inlineTypeDecls?.append(.type(funcType))
                    descriptor = .func(typeIndex: .index(UInt32(typeIdx), parser.lexer.location()))
                }
            case "global":
                _ = try parser.takeId()  // skip optional id
                var tempParser = WatParser(parser: parser)
                let unresolvedGlobalType = try tempParser.globalType()
                parser = tempParser.parser
                let globalType = try unresolvedGlobalType.resolve(CoreDummyResolver(message: "Core global types cannot reference other types"))
                descriptor = .global(globalType)
            case "table":
                _ = try parser.takeId()  // skip optional id
                var tempParser = WatParser(parser: parser)
                let unresolvedTableType = try tempParser.tableType()
                parser = tempParser.parser
                let tableType = try unresolvedTableType.resolve(CoreDummyResolver(message: "Core table element types cannot reference other types"))
                descriptor = .table(tableType)
            case "memory":
                _ = try parser.takeId()  // skip optional id
                var tempParser = WatParser(parser: parser)
                let memoryType = try tempParser.memoryType()
                parser = tempParser.parser
                descriptor = .memory(memoryType)
            default:
                throw WatParserError("Unsupported import/export descriptor '\(descKeyword)'", location: parser.lexer.location())
            }
            try parser.expect(.rightParen)
            return descriptor
        }

        /// Resolves an `alias outer` inside a core module type. Returns the target's core type index
        /// and the outer count, counted from the module type, where 1 is the enclosing component.
        private func resolveOuterReference(componentId: Parser.IndexOrId, typeIndex: Parser.IndexOrId, sort: CoreDefSort) throws(WatParserError) -> (resolvedIndex: Int, outerCount: Int) {
            guard sort == .type else {
                throw WatParserError("Outer alias sort '\(sort.keyword)' not yet supported", location: componentId.location)
            }
            let scope: Parser.IndexOrId
            if case .index(let count, let location) = componentId {
                guard count > 0 else {
                    throw WatParserError("Invalid outer alias count of \(count) in a core module type", location: location)
                }
                // The module type body itself is one level inside the active scopes.
                scope = .index(count - 1, location)
            } else {
                scope = componentId
            }
            let (distance, index) = try resolveScopedType(typeIndex, sort: .coreType, scope: scope)
            return (Int(index), Int(distance) + 1)
        }

        /// Parse alias declaration inside a type definition using local type context.
        /// Syntax: (alias export $instance "name" (type $binding))
        ///         (alias outer $component $typeIndex (type $binding))
        private mutating func parseLocalTypeAlias(
            _ parser: inout Parser,
            context: inout LocalTypeContext
        ) throws(WatParserError) -> TypeAliasDecl {
            let targetKeyword = try parser.expectKeyword()
            let targetRef: Parser.IndexOrId
            let outerScope: Parser.IndexOrId?
            let exportName: String?
            switch targetKeyword {
            case "export":
                targetRef = try parser.expectIndexOrId()
                exportName = try parser.expectString()
                outerScope = nil
            case "outer":
                outerScope = try parser.expectIndexOrId()
                targetRef = try parser.expectIndexOrId()
                exportName = nil
            default:
                throw WatParserError("Unknown alias target '\(targetKeyword)'", location: parser.lexer.location())
            }

            try parser.expect(.leftParen)
            let sort = try parseComponentDefSort(&parser)
            let target: TypeAliasDecl.Target
            if let outerScope {
                let indexSort: OuterAliasKey.Sort
                switch sort {
                case .type: indexSort = .componentType
                case .core(.type): indexSort = .coreType
                default:
                    throw WatParserError("Expected type or core type in outer alias", location: parser.lexer.location())
                }
                let (distance, index) = try resolveScopedType(targetRef, in: context.bindings, sort: indexSort, scope: outerScope)
                target = .outer(outerCount: distance, typeIndex: index)
            } else if let exportName, let instanceIndex = context.resolveInstance(targetRef) {
                switch sort {
                case .type, .instance: break
                default:
                    throw WatParserError("Expected type or instance in local export alias", location: parser.lexer.location())
                }
                target = .export(instanceIndex: instanceIndex, exportName: exportName)
            } else {
                throw WatParserError("Cannot resolve instance reference '\(targetRef)' in local type context", location: targetRef.location)
            }

            let bindingId = try parser.takeId()
            try parser.expect(.rightParen)

            return TypeAliasDecl(target: target, sort: sort, bindingId: bindingId)
        }

        /// Parse instance type declarations (type decls and exports, no imports)
        private mutating func parseInstanceTypeDeclarations(_ parser: inout Parser, typeName: String? = nil) throws(WatParserError) -> [ComponentDecl] {
            try parseComponentTypeDeclarations(&parser, typeName: typeName)
        }

        /// Parse component type declarations (type decls, aliases, imports, and exports)
        private mutating func parseComponentTypeDeclarations(_ parser: inout Parser, typeName: String? = nil) throws(WatParserError) -> [ComponentDecl] {
            try enterTypeNesting(&parser)
            defer { typeNestingDepth -= 1 }
            var localCtx = LocalTypeContext()
            localCtx.bindings.name = typeName
            typeContextStack.append(localCtx.bindings)
            let stackIndex = typeContextStack.count - 1
            defer { typeContextStack.removeLast() }

            while try parser.take(.leftParen) {
                let declKeyword = try parser.expectKeyword()
                switch declKeyword {
                case "core":
                    // (core type ...) inside a component type definition
                    try parser.expectKeyword("type")
                    let coreTypeDef = try parseCoreTypeDef(&parser)
                    _ = localCtx.addInlineCoreType(coreTypeDef)
                case "type":
                    let typeId = try parser.takeId()
                    let typeKind = try parseInlineTypeKind(&parser, localCtx: &localCtx, typeName: typeId?.value)
                    _ = localCtx.addInlineType(ComponentTypeDef(id: typeId, kind: typeKind))
                case "import":
                    let importName = try parseComponentExternName(&parser)
                    let descriptor = try parseTypeExternDesc(&parser, localCtx: &localCtx)
                    // Register type if this is a type import
                    if case .type(let typeId, _) = descriptor {
                        _ = localCtx.registerType(name: typeId)
                    }
                    // Register instance if this is an instance import
                    if case .instance(let instanceId, _) = descriptor {
                        _ = localCtx.registerInstance(name: instanceId)
                    }
                    localCtx.declarations.append(.import(ExternDecl(name: importName, descriptor: descriptor)))
                case "export":
                    let exportName = try parseComponentExternName(&parser)
                    let descriptor = try parseTypeExternDesc(&parser, localCtx: &localCtx)
                    // Register type IDs for reference resolution (e.g., (type $T2 ...) creates binding for $T2)
                    if case .type(let id, _) = descriptor {
                        _ = localCtx.registerType(name: id)
                    }
                    // Register instance IDs for alias resolution
                    if case .instance(let id, _) = descriptor {
                        _ = localCtx.registerInstance(name: id)
                    }
                    localCtx.declarations.append(.export(ExternDecl(name: exportName, descriptor: descriptor)))
                case "alias":
                    let aliasDecl = try parseLocalTypeAlias(&parser, context: &localCtx)
                    switch aliasDecl.sort {
                    case .instance:
                        _ = localCtx.registerInstance(name: aliasDecl.bindingId?.value)
                    case .type:
                        _ = localCtx.registerType(name: aliasDecl.bindingId?.value)
                    case .core(.type):
                        _ = localCtx.registerCoreType(name: aliasDecl.bindingId?.value)
                    default:
                        throw WatParserError("Unsupported alias sort in a type declaration", location: parser.lexer.location())
                    }
                    localCtx.declarations.append(.alias(aliasDecl))
                default:
                    throw WatParserError("Unknown component type declaration '\(declKeyword)'", location: parser.lexer.location())
                }
                try parser.expect(.rightParen)
                typeContextStack[stackIndex] = localCtx.bindings
            }

            return localCtx.declarations
        }

        /// Parse the body of a composite value type after the keyword has been consumed.
        /// Returns the raw ComponentDefValType (not indexed/registered).
        private mutating func parseCompositeValueTypeBody(
            keyword: String,
            _ parser: inout Parser,
            recurse: (inout ComponentWatParser, inout Parser) throws(WatParserError) -> ComponentDefValType,
            resolveTypeRef: (inout ComponentWatParser, Parser.IndexOrId) throws(WatParserError) -> ComponentTypeIndex,
            toInlined: (inout ComponentWatParser, ComponentDefValType) throws(WatParserError) -> ComponentValType
        ) throws(WatParserError) -> ComponentDefValType {
            switch keyword {
            case "list":
                let elementType = try recurse(&self, &parser)
                try parser.expect(.rightParen)
                return .list(try toInlined(&self, elementType))

            case "tuple":
                var valTypes: [ComponentValType] = []
                while try !parser.take(.rightParen) {
                    valTypes.append(try toInlined(&self, recurse(&self, &parser)))
                }
                return .tuple(valTypes)

            case "option":
                let someType = try recurse(&self, &parser)
                try parser.expect(.rightParen)
                return .option(try toInlined(&self, someType))

            case "result":
                var okType: ComponentValType?
                var errorType: ComponentValType?
                if try !parser.take(.rightParen) {
                    if try parser.takeParenBlockStart("error") {
                        errorType = try toInlined(&self, recurse(&self, &parser))
                        try parser.expect(.rightParen)
                        try parser.expect(.rightParen)
                    } else if try parser.takeParenBlockStart("ok") {
                        okType = try toInlined(&self, recurse(&self, &parser))
                        try parser.expect(.rightParen)
                        if try parser.takeParenBlockStart("error") {
                            errorType = try toInlined(&self, recurse(&self, &parser))
                            try parser.expect(.rightParen)
                        }
                        try parser.expect(.rightParen)
                    } else {
                        okType = try toInlined(&self, recurse(&self, &parser))
                        if try parser.takeParenBlockStart("error") {
                            errorType = try toInlined(&self, recurse(&self, &parser))
                            try parser.expect(.rightParen)
                        }
                        try parser.expect(.rightParen)
                    }
                }
                return .result(ok: okType, error: errorType)

            case "record":
                var fields: [ComponentRecordField] = []
                while try parser.takeParenBlockStart("field") {
                    let fieldName = try parser.expectString()
                    fields.append(ComponentRecordField(name: fieldName, type: try toInlined(&self, recurse(&self, &parser))))
                    try parser.expect(.rightParen)
                }
                try parser.expect(.rightParen)
                return .record(fields)

            case "variant":
                var cases: [ComponentCaseField] = []
                while try parser.takeParenBlockStart("case") {
                    _ = try parser.takeId()  // optional case binding id (discarded)
                    let caseName = try parser.expectString()
                    let caseType: ComponentValType?
                    if try !parser.take(.rightParen) {
                        caseType = try toInlined(&self, recurse(&self, &parser))
                        try parser.expect(.rightParen)
                    } else {
                        caseType = nil
                    }
                    cases.append(ComponentCaseField(name: caseName, type: caseType))
                }
                try parser.expect(.rightParen)
                return .variant(cases)

            case "flags":
                var flagNames: [String] = []
                while let flagName = try parser.takeString() {
                    flagNames.append(flagName)
                }
                try parser.expect(.rightParen)
                return .flags(flagNames)

            case "enum":
                var enumCases: [String] = []
                while let caseName = try parser.takeString() {
                    enumCases.append(caseName)
                }
                try parser.expect(.rightParen)
                return .enum(enumCases)

            case "own":
                let resourceTypeRef = try parser.expectIndexOrId()
                let resourceTypeIndex = try resolveTypeRef(&self, resourceTypeRef)
                try parser.expect(.rightParen)
                return .own(resourceTypeIndex)

            case "borrow":
                let resourceTypeRef = try parser.expectIndexOrId()
                let resourceTypeIndex = try resolveTypeRef(&self, resourceTypeRef)
                try parser.expect(.rightParen)
                return .borrow(resourceTypeIndex)

            case "stream", "future":
                guard features.contains(.componentModelAsync) else {
                    throw WatParserError(
                        "Unsupported type definition keyword \(keyword)",
                        location: parser.lexer.location()
                    )
                }
                var element: ComponentValType? = nil
                if try !parser.take(.rightParen) {
                    element = try toInlined(&self, recurse(&self, &parser))
                    try parser.expect(.rightParen)
                }
                return keyword == "stream" ? .stream(element: element, end: nil) : .future(element)

            default:
                throw WatParserError(
                    "Unexpected composite component type keyword `\(keyword)`",
                    location: parser.lexer.location()
                )
            }
        }

        /// Unified value type parser. The closures abstract the differences between
        /// global (component-level) and local (type-body-level) contexts.
        private mutating func parseComponentValueTypeImpl(
            _ parser: inout Parser,
            compositeKeyword: String? = nil,
            resolveTypeRef: (inout ComponentWatParser, Parser.IndexOrId) throws(WatParserError) -> ComponentTypeIndex,
            recurse: (inout ComponentWatParser, inout Parser) throws(WatParserError) -> ComponentDefValType,
            registerType: (inout ComponentWatParser, ComponentDefValType) throws(WatParserError) -> ComponentTypeIndex,
            toInlined: (inout ComponentWatParser, ComponentDefValType) throws(WatParserError) -> ComponentValType
        ) throws(WatParserError) -> ComponentDefValType {
            if let compositeKeyword {
                return try parseCompositeValueTypeBody(
                    keyword: compositeKeyword, &parser,
                    recurse: recurse, resolveTypeRef: resolveTypeRef, toInlined: toInlined
                )
            }

            // Type reference by $id
            if let typeRef = try parser.takeId() {
                let typeIndex = try resolveTypeRef(&self, .id(typeRef, typeRef.location))
                return .indexed(typeIndex)
            }

            // Type reference by numeric index
            if let numericIndex: UInt32 = try parser.takeUnsignedInt() {
                let typeIndex = try resolveTypeRef(&self, .index(numericIndex, parser.lexer.location()))
                return .indexed(typeIndex)
            }

            // Primitive types
            if let keyword = try parser.peekKeyword() {
                if let primitiveType = Self.parsePrimitiveValueType(keyword) {
                    try parser.consume()
                    return .primitive(primitiveType)
                }
            }

            // Composite types
            try enterTypeNesting(&parser)
            defer { typeNestingDepth -= 1 }
            try parser.expect(.leftParen)
            let keyword = try parser.expectKeyword()
            let valueType = try parseCompositeValueTypeBody(
                keyword: keyword, &parser,
                recurse: recurse, resolveTypeRef: resolveTypeRef, toInlined: toInlined
            )
            return .indexed(try registerType(&self, valueType))
        }

        /// Parse a primitive value type keyword, returning nil if not a primitive.
        private static func parsePrimitiveValueType(_ keyword: String) -> ComponentPrimValType? {
            switch keyword {
            case "bool": return .bool
            case "u8": return .u8
            case "u16": return .u16
            case "u32": return .u32
            case "u64": return .u64
            case "s8": return .s8
            case "s16": return .s16
            case "s32": return .s32
            case "s64": return .s64
            case "float32", "f32": return .float32
            case "float64", "f64": return .float64
            case "char": return .char
            case "string": return .string
            case "error-context": return .errorContext
            default: return nil
            }
        }

        private mutating func parseComponentValueType(_ parser: inout Parser) throws(WatParserError) -> ComponentDefValType {
            try parseComponentValueTypeImpl(
                &parser,
                resolveTypeRef: { (p: inout ComponentWatParser, ref: Parser.IndexOrId) throws(WatParserError) -> ComponentTypeIndex in
                    let index = try p.resolveRefWithImplicitOuterAlias(ref, sort: .componentType)
                    return ComponentTypeIndex(rawValue: index)
                },
                recurse: { (p: inout ComponentWatParser, parser: inout Parser) throws(WatParserError) -> ComponentDefValType in
                    try p.parseComponentValueType(&parser)
                },
                registerType: { (p: inout ComponentWatParser, valueType: ComponentDefValType) throws(WatParserError) -> ComponentTypeIndex in
                    try p.addAnonymousComponentType(valueType)
                },
                toInlined: { (p: inout ComponentWatParser, valueType: ComponentDefValType) throws(WatParserError) -> ComponentValType in
                    try p.toInlinedValueType(valueType)
                }
            )
        }

        /// Parse a component value type within a local type context.
        /// First checks the local context for type references, then falls back to global resolution
        /// and creates outer aliases as needed.
        private mutating func parseLocalComponentValueType(
            _ parser: inout Parser,
            context: inout LocalTypeContext,
            compositeKeyword: String? = nil
        ) throws(WatParserError) -> ComponentDefValType {
            try parseComponentValueTypeImpl(
                &parser, compositeKeyword: compositeKeyword,
                resolveTypeRef: { (p: inout ComponentWatParser, ref: Parser.IndexOrId) throws(WatParserError) -> ComponentTypeIndex in
                    ComponentTypeIndex(try p.resolveTypeRefInLocalContext(ref, localCtx: &context))
                },
                recurse: { (p: inout ComponentWatParser, parser: inout Parser) throws(WatParserError) -> ComponentDefValType in
                    try p.parseLocalComponentValueType(&parser, context: &context)
                },
                registerType: { (_: inout ComponentWatParser, valueType: ComponentDefValType) throws(WatParserError) -> ComponentTypeIndex in
                    let typeDef = ComponentTypeDef(id: nil, kind: .value(valueType))
                    let idx = context.addInlineType(typeDef)
                    return ComponentTypeIndex(rawValue: Int(idx))
                },
                toInlined: { (_: inout ComponentWatParser, valueType: ComponentDefValType) throws(WatParserError) -> ComponentValType in
                    if case .inlined(let inlined) = valueType { return inlined }
                    let typeDef = ComponentTypeDef(id: nil, kind: .value(valueType))
                    let idx = context.addInlineType(typeDef)
                    return .index(ComponentTypeIndex(rawValue: Int(idx)))
                }
            )
        }

        /// Parse a type kind for inline type declarations inside instance/component types.
        /// Handles: (instance ...), (component ...), (func ...), value types, or type reference
        /// This is used for (type ...) declarations inside instance and component type definitions.
        private mutating func parseInlineTypeKind(
            _ parser: inout Parser,
            localCtx: inout LocalTypeContext,
            typeName: String? = nil
        ) throws(WatParserError) -> ComponentTypeDef.Kind {
            // Check for parenthesized type constructor
            if try parser.peek(.leftParen) != nil {
                try parser.expect(.leftParen)
                let keyword = try parser.expectKeyword()

                switch keyword {
                case "instance":
                    // Parse inline instance type: (instance (export "name" ...) ...)
                    let instanceTypeDef = try parseInstanceTypeDeclarations(&parser, typeName: typeName)
                    try parser.expect(.rightParen)
                    return .instance(instanceTypeDef)

                case "component":
                    // Parse inline component type: (component (import ...) (export ...) ...)
                    let componentTypeDef = try parseComponentTypeDeclarations(&parser, typeName: typeName)
                    try parser.expect(.rightParen)
                    return .component(componentTypeDef)

                case "func":
                    // Parse inline function type: (func (param ...) (result ...))
                    let isAsync = try takeAsyncKeyword(&parser)
                    let params = try parseLocalFuncParams(&parser, context: &localCtx)
                    var resultType: ComponentDefValType?
                    if try parser.takeParenBlockStart("result") {
                        resultType = try parseLocalComponentValueType(&parser, context: &localCtx)
                        try parser.expect(.rightParen)
                    }
                    try parser.expect(.rightParen)
                    // Extract composite value types into separate type definitions
                    let funcType = localCtx.extractFuncTypeComposites(
                        ComponentFuncType(params: params, result: resultType, isAsync: isAsync))
                    return .function(funcType)

                // Handle composite value types via shared parser
                case "list", "tuple", "option", "result", "record", "variant",
                    "flags", "enum", "own", "borrow", "stream", "future":
                    let valueType = try parseLocalComponentValueType(&parser, context: &localCtx, compositeKeyword: keyword)
                    return .value(valueType)

                case "resource":
                    throw WatParserError(
                        "resources can only be defined within a concrete component",
                        location: parser.lexer.location()
                    )

                default:
                    throw WatParserError("Unknown type constructor '\(keyword)' in type declaration", location: parser.lexer.location())
                }
            } else {
                // No parenthesis - parse as primitive value type or type reference
                let valueType = try parseLocalComponentValueType(&parser, context: &localCtx)
                return .value(valueType)
            }
        }

        /// Parse function parameters using local type context
        private mutating func parseLocalFuncParams(
            _ parser: inout Parser,
            context: inout LocalTypeContext
        ) throws(WatParserError) -> [ComponentFuncType.Param] {
            var params: [ComponentFuncType.Param] = []
            while try parser.takeParenBlockStart("param") {
                let name = try parser.expectString()
                let type = try parseLocalComponentValueType(&parser, context: &context)
                params.append(ComponentFuncType.Param(name: name, type: type))
                try parser.expect(.rightParen)
            }
            return params
        }

        /// Add a fresh anonymous component type for an inline type reference.
        ///
        /// wasm-tools never deduplicates anonymous inline value types: each occurrence gets its own
        /// definition even when structurally identical to an earlier one (two `(list string)` params, or
        /// `(list u32)` reused across functions, all become distinct type defs). Emit one fresh def per
        /// occurrence to match the reference encoder byte-for-byte.
        private mutating func addAnonymousComponentType(_ valueType: ComponentDefValType) throws(WatParserError) -> ComponentTypeIndex {
            let typeDef = ComponentTypeDef(id: nil, kind: .value(valueType))
            let typeIndex = try currentComponent.typeIndexSpace.addDefinition(typeDef)
            currentComponent.definitions.append(.componentType(typeDef))
            return ComponentTypeIndex(rawValue: typeIndex)
        }

        /// Convert a ComponentDefValType to an ComponentValType for use in record/variant fields.
        /// Primitives are inlined directly; non-primitives get a type index via addAnonymousComponentType.
        private mutating func toInlinedValueType(_ valueType: ComponentDefValType) throws(WatParserError) -> ComponentValType {
            if case .inlined(let inlined) = valueType {
                return inlined
            }
            let index = try valueType.getOrCreateIndex { () throws(WatParserError) in
                try addAnonymousComponentType(valueType)
            }
            return .index(index)
        }

        private mutating func parseComponentFuncParam(_ parser: inout Parser) throws(WatParserError) -> ComponentFuncType.Param {
            try .init(name: parser.expectString(), type: try parseComponentValueType(&parser))
        }

        /// Parse function parameters for component function types
        private mutating func parseFuncParams(_ parser: inout Parser) throws(WatParserError) -> [ComponentFuncType.Param] {
            var params: [ComponentFuncType.Param] = []
            while try parser.takeParenBlockStart("param") {
                let name = try parser.expectString()
                let type = try parseComponentValueType(&parser)
                params.append(ComponentFuncType.Param(name: name, type: type))
                try parser.expect(.rightParen)
            }
            return params
        }

        /// Parse a type bound: (sub resource) or (eq $typeRef)
        /// Expects the parser to be positioned at the open paren of the bound.
        /// When `localCtx` is provided, type references are resolved against it first.
        private mutating func parseTypeBound(_ parser: inout Parser, localCtx: inout LocalTypeContext) throws(WatParserError) -> TypeBound {
            try parser.expect(.leftParen)
            let keyword = try parser.expectKeyword()
            switch keyword {
            case "sub":
                try parser.expectKeyword("resource")
                try parser.expect(.rightParen)
                return .subResource
            case "eq":
                let typeRef = try parser.expectIndexOrId()
                let typeIndex = try resolveTypeRefInLocalContext(typeRef, localCtx: &localCtx)
                try parser.expect(.rightParen)
                return .eq(typeIndex: typeIndex)
            default:
                throw WatParserError(
                    "Unknown type bound '\(keyword)', expected 'sub' or 'eq'",
                    location: parser.lexer.location()
                )
            }
        }

        /// Parse an extern descriptor for type imports/exports in component types.
        /// Syntax: (type $id? <typebound>) | (func ...) | (instance ...) | (component ...)
        /// When `localCtx` is provided, type references are resolved against the local context first,
        /// and outer aliases are generated for references to the enclosing component's types.
        private mutating func parseTypeExternDesc(
            _ parser: inout Parser,
            localCtx: inout LocalTypeContext
        ) throws(WatParserError) -> TypeExternDesc {
            try parser.expect(.leftParen)
            let keyword = try parser.expectKeyword()

            switch keyword {
            case "core":
                // (core module $id? (type INDEX)?) or (core module $id? (import ...) (export ...) ...)
                try parser.expectKeyword("module")
                let moduleId = try parser.takeId()
                var coreTypeIndex: UInt32
                // Disambiguate (type INDEX) reference from inline body starting with (type $id (func ...))
                // by peeking: if we see (type followed by an id/index and then ), it's a reference.
                var isTypeRef = false
                if try parser.peekKeywordAfterLeftParen() == "type" {
                    var saved = parser
                    _ = try saved.take(.leftParen)
                    _ = try saved.expectKeyword()  // "type"
                    _ = try saved.takeIndexOrId()
                    if try saved.peek(.rightParen) != nil {
                        isTypeRef = true
                    }
                }
                if isTypeRef {
                    _ = try parser.take(.leftParen)
                    _ = try parser.expectKeyword()  // "type"
                    let typeRef = try parser.expectIndexOrId()
                    coreTypeIndex = try resolveTypeRefInLocalContext(typeRef, localCtx: &localCtx, sort: .coreType)
                    try parser.expect(.rightParen)
                } else {
                    // No explicit type: parse inline module type body
                    let moduleTypeDef = try parseCoreModuleTypeBody(&parser)
                    let inlineCoreType = CoreTypeDef(id: nil, kind: .module(moduleTypeDef))
                    coreTypeIndex = localCtx.addInlineCoreType(inlineCoreType)
                }
                try parser.expect(.rightParen)
                return .coreModule(id: moduleId?.value, coreTypeIndex: coreTypeIndex)

            case "type":
                let typeId = try parser.takeId()
                let bound = try parseTypeBound(&parser, localCtx: &localCtx)
                try parser.expect(.rightParen)
                return .type(id: typeId?.value, bound: bound)

            case "func":
                let funcId = try parser.takeId()
                let isAsync = try takeAsyncKeyword(&parser)
                // Parse optional type reference or inline function type
                var typeIndex: UInt32? = nil
                if try parser.takeParenBlockStart("type") {
                    // (type INDEX) - explicit type reference
                    guard !isAsync else {
                        throw WatParserError("async cannot be combined with a type reference", location: parser.lexer.location())
                    }
                    let typeRef = try parser.expectIndexOrId()
                    typeIndex = try resolveTypeRefInLocalContext(typeRef, localCtx: &localCtx)
                    try parser.expect(.rightParen)
                } else if try parser.peek(.leftParen) != nil {
                    // Inline function type with (param ...) and/or (result ...)
                    let params = try parseLocalFuncParams(&parser, context: &localCtx)
                    var resultType: ComponentDefValType?
                    if try parser.takeParenBlockStart("result") {
                        resultType = try parseLocalComponentValueType(&parser, context: &localCtx)
                        try parser.expect(.rightParen)
                    }
                    // Extract composite value types (own, borrow, tuple, etc.) into
                    // separate type definitions before the function type
                    let funcType = localCtx.extractFuncTypeComposites(
                        ComponentFuncType(params: params, result: resultType, isAsync: isAsync))
                    let funcTypeDef = ComponentTypeDef(id: nil, kind: .function(funcType))
                    let idx = localCtx.addInlineType(funcTypeDef)
                    typeIndex = idx
                }
                // If no explicit type reference and no inline type, create empty function type
                // This handles cases like (export "f" (func)) which need an anonymous (func) type
                if typeIndex == nil {
                    let emptyFuncType = ComponentFuncType(params: [], result: nil, isAsync: isAsync)
                    let funcTypeDef = ComponentTypeDef(id: nil, kind: .function(emptyFuncType))
                    let idx = localCtx.addInlineType(funcTypeDef)
                    typeIndex = idx
                }
                try parser.expect(.rightParen)
                return .function(id: funcId?.value, typeIndex: typeIndex)

            case "instance":
                let instanceId = try parser.takeId()
                let typeIndex = try parseInlineOrRefTypeExternDesc(
                    &parser, localCtx: &localCtx,
                    parseDecls: { (s: inout Self, p: inout Parser) throws(WatParserError) in try s.parseInstanceTypeDeclarations(&p) },
                    makeKind: { .instance($0) }
                )
                try parser.expect(.rightParen)
                return .instance(id: instanceId?.value, typeIndex: typeIndex)

            case "component":
                let compId = try parser.takeId()
                let typeIndex = try parseInlineOrRefTypeExternDesc(
                    &parser, localCtx: &localCtx,
                    parseDecls: { (s: inout Self, p: inout Parser) throws(WatParserError) in try s.parseComponentTypeDeclarations(&p) },
                    makeKind: { .component($0) }
                )
                try parser.expect(.rightParen)
                return .component(id: compId?.value, typeIndex: typeIndex)

            default:
                throw WatParserError(
                    "Unknown extern descriptor '\(keyword)'",
                    location: parser.lexer.location()
                )
            }
        }

        /// Disambiguates (type $ref) shorthand vs inline type declarations for instance/component
        /// extern descriptors, returning the resolved type index.
        private mutating func parseInlineOrRefTypeExternDesc(
            _ parser: inout Parser,
            localCtx: inout LocalTypeContext,
            parseDecls: (inout Self, inout Parser) throws(WatParserError) -> [ComponentDecl],
            makeKind: ([ComponentDecl]) -> ComponentTypeDef.Kind
        ) throws(WatParserError) -> UInt32? {
            let savedLexer = parser.lexer
            if try parser.takeParenBlockStart("type") {
                let typeRef = try parser.expectIndexOrId()
                if try parser.take(.rightParen) {
                    return try resolveTypeRefInLocalContext(typeRef, localCtx: &localCtx)
                } else {
                    parser.lexer = savedLexer
                    let decls = try parseDecls(&self, &parser)
                    let typeDef = ComponentTypeDef(id: nil, kind: makeKind(decls))
                    return localCtx.addInlineType(typeDef)
                }
            } else if try parser.peek(.leftParen) != nil {
                let decls = try parseDecls(&self, &parser)
                let typeDef = ComponentTypeDef(id: nil, kind: makeKind(decls))
                return localCtx.addInlineType(typeDef)
            } else if let typeRef = try parser.takeIndexOrId() {
                return try resolveTypeRefInLocalContext(typeRef, localCtx: &localCtx)
            }
            let typeDef = ComponentTypeDef(id: nil, kind: makeKind([]))
            return localCtx.addInlineType(typeDef)
        }

        /// Resolve a reference and compute its distance in the same walk.
        /// A numeric reference without an explicit outer scope stays in the current scope.
        private func resolveScopedType(
            _ ref: Parser.IndexOrId,
            in localBindings: LocalTypeContext.Bindings? = nil,
            sort: OuterAliasKey.Sort = .componentType,
            scope: Parser.IndexOrId? = nil
        ) throws(WatParserError) -> (distance: UInt32, index: UInt32) {
            if scope == nil, case .index(let index, _) = ref {
                return (0, index)
            }

            let typeDepth = typeContextStack.count
            var scopeFound = false
            for distance in 0..<(typeDepth + componentStack.count) {
                let bindings =
                    distance < typeDepth
                    ? ((distance == 0 ? localBindings : nil) ?? typeContextStack[typeDepth - 1 - distance])
                    : nil
                let componentIndex = componentStack.count - 1 - (distance - typeDepth)
                let scopeName = bindings == nil ? componentStack[componentIndex].id?.value : bindings?.name
                switch scope {
                case .index(let count, _) where count != UInt32(distance): continue
                case .id(let name, _) where name.value != scopeName: continue
                default: break
                }
                scopeFound = true
                switch ref {
                case .index(let index, _):
                    return (UInt32(distance), index)
                case .id(let name, _):
                    let index =
                        if let bindings {
                            bindings.index(of: name.value, in: sort)
                        } else {
                            componentStack[componentIndex].index(of: name.value, in: sort).map(UInt32.init)
                        }
                    if let index {
                        return (UInt32(distance), index)
                    }
                }
                // An explicit scope fixes the lookup target even if the name is missing.
                if scope != nil { break }
            }
            if let scope, !scopeFound {
                throw WatParserError("Scope '\(scope)' not found in enclosing scopes", location: scope.location)
            }
            throw WatParserError("Type '\(ref)' not found in the selected scope", location: ref.location)
        }

        private func resolveTypeRefInLocalContext(
            _ ref: Parser.IndexOrId,
            localCtx: inout LocalTypeContext,
            sort: OuterAliasKey.Sort = .componentType
        ) throws(WatParserError) -> UInt32 {
            let (distance, index) = try resolveScopedType(ref, in: localCtx.bindings, sort: sort)
            if distance == 0 { return index }
            let alias = localCtx.getOrCreateOuterAlias(sort: sort, outerCount: distance, targetTypeIndex: index)
            if case .id(let name, _) = ref {
                // Nested type bodies should reach the alias in the nearest enclosing scope.
                if sort == .coreType {
                    localCtx.bindings.coreTypes[name.value] = alias
                } else {
                    localCtx.bindings.types[name.value] = alias
                }
            }
            return alias
        }

        private mutating func parseComponentFunc(_ parser: inout Parser) throws(WatParserError) {
            let funcId = try parser.takeId()
            var parameters = [ComponentFuncType.Param]()
            var resultType: ComponentDefValType?
            var exportDef: (location: Location, exportName: String)?
            var importDef: (location: Location, importModule: String, importName: String)?
            var canonLift: CanonLift?
            var existingTypeRef: Int?  // When (type $ref) is used instead of inline params/result
            var asyncLocation: Location?

            /// Component functions are not tracked as separate entities in the final binary, i.e. there's no dedicated
            /// component functions section in the binary format. They're always encoded as a part of following
            /// sections: imports, exports, types, or canonical definitions.
            /// What looks like a function definition in component WAT `(func ...)` always desugars into one or
            /// more definitions in those sections.
            while true {
                if try takeAsyncKeyword(&parser) {
                    guard asyncLocation == nil, parameters.isEmpty, resultType == nil, canonLift == nil else {
                        throw WatParserError(
                            "async must appear once, before the function's params, result and canon lift",
                            location: parser.lexer.location()
                        )
                    }
                    asyncLocation = parser.lexer.location()
                    continue
                }
                guard try parser.take(.leftParen) else { break }
                let keyword = try parser.expectKeyword()
                switch keyword {
                case "param":
                    guard resultType == nil else {
                        throw WatParserError(
                            "Unknown component function parameter after function result is already declared",
                            location: parser.lexer.location()
                        )
                    }

                    parameters.append(try self.parseComponentFuncParam(&parser))

                case "result":
                    resultType = try parseComponentValueType(&parser)

                case "export":
                    exportDef = (parser.lexer.location(), try parser.expectString())

                case "import":
                    let firstString = try parser.expectString()
                    if let secondString = try parser.takeString() {
                        // Two-string form: (import "module" "name"), for core module imports
                        importDef = (parser.lexer.location(), firstString, secondString)
                    } else {
                        // Single-string form: (import "name"), a component-level inline import
                        importDef = (parser.lexer.location(), "", firstString)
                    }

                case "canon":
                    try parser.expectKeyword("lift")
                    canonLift = try parseCanonLift(&parser, stopBefore: nil)

                case "type":
                    // (type $ref) - reference an existing function type instead of inline params/result
                    let typeRef = try parser.expectIndexOrId()
                    existingTypeRef = try currentComponent.resolveTypeIndex(use: typeRef)

                case "alias":
                    // (alias export $inst "name"): func defined entirely by alias
                    if let asyncLocation {
                        throw WatParserError("async cannot be combined with an alias", location: asyncLocation)
                    }
                    let aliasKeyword = try parser.expectKeyword()
                    guard aliasKeyword == "export" else {
                        throw WatParserError(
                            "Unsupported alias kind '\(aliasKeyword)' in component function",
                            location: parser.lexer.location()
                        )
                    }
                    let instanceRef = try parser.expectIndexOrId()
                    let exportName = try parser.expectString()

                    // Emit alias to create the function (also registers in componentFunctions)
                    let funcIdx = try emitComponentExportAlias(
                        sort: .func,
                        instanceIndex: instanceRef,
                        exportName: exportName,
                        bindingId: funcId
                    )

                    // Emit inline export if present
                    if let exportDef {
                        let exportDefValue = ExportDef(
                            exportName: .plain(exportDef.exportName),
                            descriptor: .function(UInt32(funcIdx))
                        )
                        self.currentComponent.inlineExports.append(exportDefValue)
                    }

                    try parser.expect(.rightParen)  // close (alias ...)
                    return  // early return: alias-based func is fully handled

                default:
                    throw WatParserError(
                        "Unknown component function keyword \(keyword)",
                        location: parser.lexer.location()
                    )
                }

                try parser.expect(.rightParen)
            }

            if let asyncLocation, existingTypeRef != nil {
                throw WatParserError("async cannot be combined with a type reference", location: asyncLocation)
            }

            // Order: type -> core func alias -> option aliases -> canon -> export
            let typeIndex = try functionTypeIndex(
                existing: existingTypeRef,
                ComponentFuncType(params: parameters, result: resultType, isAsync: asyncLocation != nil)
            )
            if let canonLift {
                try emitCanonLift(canonLift, typeIndex: typeIndex)
            }

            let funcIndex = try self.currentComponent.componentFunctions.add(
                ComponentFuncDef(id: funcId, paramNames: parameters.map(\.name), type: ComponentTypeIndex(rawValue: typeIndex))
            )

            if let exportDef {
                let exportDefValue = ExportDef(exportName: .plain(exportDef.exportName), descriptor: .function(UInt32(funcIndex)))
                self.currentComponent.inlineExports.append(exportDefValue)
            }

            if let importDef {
                let importDefValue = ImportDef(
                    importName: .plain(importDef.importName),
                    descriptor: .function(UInt32(typeIndex))
                )
                self.currentComponent.definitions.append(.componentImport(importDefValue))
            }
        }

        /// Extract composite value types from a function type at top-level component scope.
        /// Creates separate type definitions for own/borrow/tuple/etc. and replaces them
        /// with index references, matching wasm-tools behavior.
        private mutating func extractAnnotationFuncTypeComposites(
            _ funcType: ComponentFuncType
        ) throws(WatParserError) -> ComponentFuncType {
            var params = [ComponentFuncType.Param]()
            for param in funcType.params {
                let extractedType = try extractTopLevelCompositeValueType(param.type)
                params.append(ComponentFuncType.Param(name: param.name, type: extractedType))
            }
            let result: ComponentDefValType?
            if let r = funcType.result {
                result = try extractTopLevelCompositeValueType(r)
            } else {
                result = nil
            }
            return ComponentFuncType(params: params, result: result, isAsync: funcType.isAsync)
        }

        /// Extract a composite value type at top-level component scope into a separate
        /// type definition. Returns an index reference to the new type.
        private mutating func extractTopLevelCompositeValueType(
            _ type: ComponentDefValType
        ) throws(WatParserError) -> ComponentDefValType {
            switch type {
            case .inlined(.primitive), .inlined(.index), .primitive(.errorContext):
                return type
            default:
                // Composite type: create a new type definition
                let typeDef = ComponentTypeDef(id: nil, kind: .value(type))
                let typeIndex = try currentComponent.typeIndexSpace.addDefinition(typeDef)
                currentComponent.definitions.append(.componentType(typeDef))
                return .inlined(.index(ComponentTypeIndex(rawValue: typeIndex)))
            }
        }

        /// Desugars a chained projection `(<sort> $inst "e1" ... "eN")` into an instance alias export for each name but the last
        /// and an alias export of `finalSort` for the last. Returns the last alias's index.
        private mutating func desugarChainedProjection(
            _ parser: inout Parser,
            instanceRef: Parser.IndexOrId,
            firstExportName: String,
            finalSort: ComponentDefSort
        ) throws(WatParserError) -> UInt32 {
            var exportNames = [firstExportName]
            while let nextName = try parser.takeString() {
                exportNames.append(nextName)
            }

            let location = parser.lexer.location()
            var currentInstanceRef = Parser.IndexOrId.index(
                UInt32(try currentComponent.componentInstancesMap.resolveIndex(use: instanceRef)),
                location
            )

            for name in exportNames.dropLast() {
                let idx = try emitComponentExportAlias(
                    sort: .instance,
                    instanceIndex: currentInstanceRef,
                    exportName: name
                )
                currentInstanceRef = .index(UInt32(idx), location)
            }

            let idx = try emitComponentExportAlias(
                sort: finalSort,
                instanceIndex: currentInstanceRef,
                exportName: exportNames.last!
            )
            return UInt32(idx)
        }

        /// Emit a component-export alias: create the alias, register a placeholder in the
        /// sort's index space, append the alias to definitions, and return the assigned index.
        @discardableResult
        private mutating func emitComponentExportAlias(
            sort: ComponentDefSort,
            instanceIndex: Parser.IndexOrId,
            exportName: String,
            bindingId: Name? = nil
        ) throws(WatParserError) -> Int {
            let targetIndex = try UInt32(currentComponent.componentInstancesMap.resolveIndex(use: instanceIndex))
            let idx: Int
            switch sort {
            case .func:
                let funcDef = ComponentFuncDef(id: bindingId, paramNames: [], type: nil)
                idx = try currentComponent.componentFunctions.add(funcDef)
            case .instance:
                idx = try currentComponent.componentInstancesMap.add(.init(id: bindingId))
            case .component:
                idx = try currentComponent.componentsMap.add(.init(id: bindingId))
            case .core(.module):
                idx = try currentComponent.coreModulesMap.add(.init(id: bindingId))
            case .type:
                idx = try currentComponent.typeIndexSpace.addAlias(name: bindingId)
            case .core(let coreSort):
                guard let coreIndex = try currentComponent.addCoreAliasEntry(coreSort, id: bindingId) else {
                    throw WatParserError("A component instance cannot export a core \(coreSort.keyword)", location: instanceIndex.location)
                }
                idx = coreIndex
            case .value:
                throw WatParserError("Value aliases are not supported", location: instanceIndex.location)
            }

            let alias = ComponentAlias(
                sort: sort,
                target: .componentExport(
                    instanceIndex: targetIndex,
                    exportName: exportName
                ),
                bindingId: bindingId
            )
            currentComponent.definitions.append(.alias(alias))
            return idx
        }

        /// Resolve a core index from the appropriate index space based on sort.
        private func resolveCoreIndex(sort: CoreDefSort, ref: Parser.IndexOrId) throws(WatParserError) -> UInt32 {
            switch sort {
            case .func:
                return try UInt32(currentComponent.coreFunctionsMap.resolveIndex(use: ref))
            case .memory:
                return try UInt32(currentComponent.coreMemoriesMap.resolveIndex(use: ref))
            case .table:
                return try UInt32(currentComponent.coreTablesMap.resolveIndex(use: ref))
            case .global:
                return try UInt32(currentComponent.coreGlobalsMap.resolveIndex(use: ref))
            case .tag:
                return try UInt32(currentComponent.coreTagsMap.resolveIndex(use: ref))
            case .type, .module, .instance:
                throw WatParserError("Unsupported core sort '\(sort.keyword)' for inline export resolution", location: ref.location)
            }
        }

        /// Emit a core export alias: (alias core export $coreInstance "name" (core <sort>))
        /// Registers the alias in the appropriate core index space and appends to definitions.
        @discardableResult
        private mutating func emitCoreExportAlias(
            sort: CoreDefSort,
            coreInstanceIndex: Parser.IndexOrId,
            exportName: String,
            bindingId: Name? = nil
        ) throws(WatParserError) -> Int {
            let targetIndex = try UInt32(currentComponent.coreInstancesMap.resolveIndex(use: coreInstanceIndex))
            guard let idx = try currentComponent.addCoreAliasEntry(sort, id: bindingId) else {
                throw WatParserError("Unsupported core sort '\(sort.keyword)' for core export alias", location: nil)
            }
            let alias = ComponentAlias(
                sort: .core(sort),
                target: .coreExport(
                    instanceIndex: targetIndex,
                    exportName: exportName
                ),
                bindingId: bindingId
            )
            currentComponent.definitions.append(.alias(alias))
            return idx
        }
        private typealias ParsedCanonOption = CanonOption<MemoryRef, FuncIndex>

        private mutating func resolveCoreFunction(_ ref: FuncIndex) throws(WatParserError) -> UInt32 {
            switch ref {
            case .direct(let ref):
                try UInt32(currentComponent.coreFunctionsMap.resolveIndex(use: ref))
            case .export(let instance, let name):
                try UInt32(emitCoreExportAlias(sort: .func, coreInstanceIndex: instance, exportName: name))
            }
        }

        /// Resolve options in source order so any synthesized aliases keep their indices.
        private mutating func desugarCanonOptions(_ options: [ParsedCanonOption]) throws(WatParserError) -> [CanonDef.Option] {
            var resolved: [CanonDef.Option] = []
            for option in options {
                switch option {
                case .memory(let ref): resolved.append(.memory(try resolveCoreMemoryRef(ref)))
                case .realloc(let ref): resolved.append(.realloc(try resolveCoreFunction(ref)))
                case .postReturn(let ref): resolved.append(.postReturn(try resolveCoreFunction(ref)))
                case .callback(let ref): resolved.append(.callback(try resolveCoreFunction(ref)))
                case .stringEncoding(let encoding): resolved.append(.stringEncoding(encoding))
                case .async: resolved.append(.async)
                }
            }
            return resolved
        }

        private func parseCanonTypeIndex(_ parser: inout Parser) throws(WatParserError) -> UInt32 {
            try UInt32(currentComponent.resolveTypeIndex(use: parser.expectIndexOrId()))
        }

        private mutating func resolveCoreMemoryRef(_ memRef: MemoryRef) throws(WatParserError) -> UInt32 {
            switch memRef {
            case .direct(let ref):
                return UInt32(try currentComponent.coreMemoriesMap.resolveIndex(use: ref))
            case .export(let instance, let exportName):
                return UInt32(try emitCoreExportAlias(sort: .memory, coreInstanceIndex: instance, exportName: exportName))
            }
        }

        private func asyncCanonOpcode(forToken token: String) -> CanonOpcode? {
            switch token {
            case "task.return": return .taskReturn
            case "task.cancel": return .taskCancel
            case "subtask.cancel": return .subtaskCancel
            case "subtask.drop": return .subtaskDrop
            case "context.get": return .contextGetI32
            case "context.set": return .contextSetI32
            case "thread.yield": return .threadYield
            case "thread.suspend": return .threadSuspend
            case "thread.index": return .threadIndex
            case "thread.new-indirect": return .threadNewIndirect
            case "stream.new": return .streamNew
            case "stream.read": return .streamRead
            case "stream.write": return .streamWrite
            case "stream.cancel-read": return .streamCancelRead
            case "stream.cancel-write": return .streamCancelWrite
            case "stream.drop-readable": return .streamDropReadable
            case "stream.drop-writable": return .streamDropWritable
            case "future.new": return .futureNew
            case "future.read": return .futureRead
            case "future.write": return .futureWrite
            case "future.cancel-read": return .futureCancelRead
            case "future.cancel-write": return .futureCancelWrite
            case "future.drop-readable": return .futureDropReadable
            case "future.drop-writable": return .futureDropWritable
            case "waitable-set.new": return .waitableSetNew
            case "waitable-set.wait": return .waitableSetWait
            case "waitable-set.poll": return .waitableSetPoll
            case "waitable-set.drop": return .waitableSetDrop
            case "waitable.join": return .waitableJoin
            case "backpressure.inc": return .backpressureInc
            case "backpressure.dec": return .backpressureDec
            default: return nil
            }
        }

        /// Parses the immediates after an async canon built-in's keyword. The aliases that
        /// memory references desugar to must precede the canon definition.
        private mutating func parseAsyncCanonImmediate(
            _ opcode: CanonOpcode, _ parser: inout Parser, location: Location
        ) throws(WatParserError) -> CanonDef.AsyncImmediate {
            switch opcode {
            case .taskCancel, .subtaskDrop, .threadIndex, .waitableSetNew, .waitableSetDrop, .waitableJoin,
                .backpressureInc, .backpressureDec:
                return .none

            case .streamNew, .streamDropReadable, .streamDropWritable,
                .futureNew, .futureDropReadable, .futureDropWritable:
                return .type(try parseCanonTypeIndex(&parser))

            case .streamRead, .streamWrite, .futureRead, .futureWrite:
                let typeIndex = try parseCanonTypeIndex(&parser)
                let options = try desugarCanonOptions(try parseCanonOptionList(&parser, stopBefore: "core"))
                return .typeWithOptions(typeIndex, options: options)

            case .streamCancelRead, .streamCancelWrite, .futureCancelRead, .futureCancelWrite:
                let typeIndex = try parseCanonTypeIndex(&parser)
                return .typeWithAsyncFlag(typeIndex, async: try takeAsyncKeyword(&parser))

            case .subtaskCancel:
                return .asyncFlag(try takeAsyncKeyword(&parser))

            case .threadYield, .threadSuspend:
                return .cancellableFlag(try parser.takeKeyword("cancellable"))

            case .waitableSetWait, .waitableSetPoll:
                let cancellable = try parser.takeKeyword("cancellable")
                try parser.expectParenBlockStart("memory")
                let memRef = try parseCoreMemoryRef(&parser)
                try parser.expect(.rightParen)
                let memoryIndex = try resolveCoreMemoryRef(memRef)
                return .cancellableWithMemory(cancellable, memoryIndex: memoryIndex)

            case .taskReturn:
                var result: ComponentDefValType?
                if try parser.takeParenBlockStart("result") {
                    result = try parseComponentValueType(&parser)
                    try parser.expect(.rightParen)
                }
                let options = try desugarCanonOptions(try parseCanonOptionList(&parser, stopBefore: "core"))
                return .resultListWithOptions(result, options: options)

            case .contextGetI32, .contextSetI32:
                let valueTypeToken = try parser.expect(.keyword)
                let valueTypeKeyword = valueTypeToken.text(from: parser.lexer)
                let valueType: CanonicalContextValueType
                switch valueTypeKeyword {
                case "i32": valueType = .i32
                case "i64": valueType = .i64
                default:
                    throw WatParserError(
                        "context.get/set value type must be i32 or i64, got '\(valueTypeKeyword)'",
                        location: valueTypeToken.location(in: parser.lexer))
                }
                let slot = try parser.expectUnsignedInt(UInt32.self)
                return .context(valueType, slot: slot)

            case .threadNewIndirect:
                let coreTypeIndex = try UInt32(currentComponent.coreTypesMap.resolveIndex(use: parser.expectIndexOrId()))
                try parser.expectParenBlockStart("table")
                let tableIndex = try resolveCoreIndex(sort: .table, ref: parser.expectIndexOrId())
                try parser.expect(.rightParen)
                return .typeWithTable(type: coreTypeIndex, table: tableIndex)

            default:
                // Unreachable: callers gate on `asyncCanonOpcode(forToken:) != nil`.
                throw WatParserError("unsupported async canon operation '\(opcode)'", location: location)
            }
        }

        /// Parses a canon option list of parenthesized options, bare string encodings and,
        /// with `componentModelAsync`, the bare `async` option. Stops before a trailing
        /// `(<stopKeyword> ...)` block (`(core func ...)` for `lower` and the async built-ins,
        /// `(func ...)` for `lift`), or before the enclosing `)` when `stopKeyword` is `nil`.
        private mutating func parseCanonOptionList(
            _ parser: inout Parser, stopBefore stopKeyword: String?
        ) throws(WatParserError) -> [ParsedCanonOption] {
            var options = [ParsedCanonOption]()
            while true {
                if let stopKeyword {
                    if try parser.peekKeywordAfterLeftParen() == stopKeyword {
                        break  // trailing (stopKeyword …) block, not an option
                    }
                }
                if try parser.take(.leftParen) {
                    options.append(try parseCanonOpt(&parser))
                    try parser.expect(.rightParen)
                    continue
                }
                if try takeAsyncKeyword(&parser) {
                    options.append(.async)
                    continue
                }
                if let encoding = try parseBareStringEncoding(&parser) {
                    options.append(.stringEncoding(encoding))
                    continue
                }
                break
            }
            return options
        }

        private mutating func parseCanonOpt(_ parser: inout Parser) throws(WatParserError) -> ParsedCanonOption {
            let keyword = try parser.expectKeyword()
            switch keyword {
            case "memory":
                return .memory(try parseCoreMemoryRef(&parser))
            case "realloc":
                return .realloc(try parseCanonOptFuncRef(&parser))
            case "post-return":
                return .postReturn(try parseCanonOptFuncRef(&parser))
            case "async":
                return .async
            case "callback":
                return .callback(try parseCanonOptFuncRef(&parser))
            case "string-encoding":
                // Parse string encoding: utf8 | utf16 | latin1+utf16
                let encodingKeyword = try parser.expectKeyword()
                let encoding: ComponentStringEncoding
                switch encodingKeyword {
                case "utf8":
                    encoding = .utf8
                case "utf16":
                    encoding = .utf16
                case "latin1+utf16":
                    encoding = .latin1UTF16
                default:
                    throw WatParserError(
                        "Unknown string encoding '\(encodingKeyword)'",
                        location: parser.lexer.location()
                    )
                }
                return .stringEncoding(encoding)
            default:
                throw WatParserError(
                    "Unknown canon options keyword \(keyword)",
                    location: parser.lexer.location()
                )
            }
        }

        /// Parse a bare `string-encoding=<encoding>` keyword outside parentheses.
        /// Returns nil if the next token is not a bare string-encoding keyword.
        private func parseBareStringEncoding(_ parser: inout Parser) throws(WatParserError) -> ComponentStringEncoding? {
            let prefix = "string-encoding="
            guard let keyword = try parser.peekKeyword(), keyword.hasPrefix(prefix) else {
                return nil
            }
            try parser.consume()
            let suffix = String(keyword.dropFirst(prefix.count))
            switch suffix {
            case "utf8":
                return .utf8
            case "utf16":
                return .utf16
            case "latin1+utf16":
                return .latin1UTF16
            default:
                throw WatParserError(
                    "Unknown string encoding '\(suffix)'",
                    location: parser.lexer.location()
                )
            }
        }

        private func takeAsyncKeyword(_ parser: inout Parser) throws(WatParserError) -> Bool {
            guard features.contains(.componentModelAsync) else { return false }
            return try parser.takeKeyword("async")
        }

        /// Parses `$ref` or `$instance "name"`, building the result with `direct` or `export`.
        private func parseRefOrInstanceExport<Ref>(
            _ parser: inout Parser,
            direct: (Parser.IndexOrId) -> Ref,
            export: (Parser.IndexOrId, String) -> Ref
        ) throws(WatParserError) -> Ref {
            let ref = try parser.expectIndexOrId()
            if let exportName = try parser.takeString() {
                return export(ref, exportName)
            }
            return direct(ref)
        }

        /// Parses a core memory reference: `$ref` or `$instance "name"`.
        private func parseCoreMemoryRef(_ parser: inout Parser) throws(WatParserError) -> MemoryRef {
            try parseRefOrInstanceExport(&parser, direct: MemoryRef.direct, export: MemoryRef.export)
        }

        /// Parses `(core func $ref)` or `(core func $instance "name")`.
        private func parseCoreFunctionIndex(_ parser: inout Parser) throws(WatParserError) -> FuncIndex {
            try parser.expect(.leftParen)
            try parser.expectKeyword("core")
            try parser.expectKeyword("func")
            let ref = try parseRefOrInstanceExport(&parser, direct: FuncIndex.direct, export: FuncIndex.export)
            try parser.expect(.rightParen)
            return ref
        }

        /// Parses a canon option's core function: `$ref` or `$instance "name"`, optionally inside `(func ...)`.
        private func parseCanonOptFuncRef(_ parser: inout Parser) throws(WatParserError) -> FuncIndex {
            guard try parser.take(.leftParen) else {
                return try parseRefOrInstanceExport(&parser, direct: FuncIndex.direct, export: FuncIndex.export)
            }
            try parser.expectKeyword("func")
            let ref = try parseRefOrInstanceExport(&parser, direct: FuncIndex.direct, export: FuncIndex.export)
            try parser.expect(.rightParen)
            return ref
        }

        /// Parse a component function reference: (func $instance "export" ...) or (func $idx)
        /// Used in canon lower syntax. Returns the resolved component function index.
        private mutating func parseCanonLowerFuncRef(
            _ parser: inout Parser
        ) throws(WatParserError) -> ComponentFuncIndex {
            try parser.expect(.leftParen)
            try parser.expectKeyword("func")
            let firstArg = try parser.expectIndexOrId()
            if let exportName = try parser.takeString() {
                // Projection: desugar through an alias
                let funcIndex = try desugarChainedProjection(&parser, instanceRef: firstArg, firstExportName: exportName, finalSort: .func)
                try parser.expect(.rightParen)
                return ComponentFuncIndex(Int(funcIndex))
            } else {
                // (func $idx) form - direct function reference
                let funcIndex = try currentComponent.componentFunctions.resolveIndex(use: firstArg)
                try parser.expect(.rightParen)
                return ComponentFuncIndex(funcIndex)
            }
        }
    }

    extension CoreDefSort {
        init?(keyword: String) {
            switch keyword {
            case "func": self = .func
            case "table": self = .table
            case "memory": self = .memory
            case "global": self = .global
            case "tag": self = .tag
            case "type": self = .type
            case "module": self = .module
            case "instance": self = .instance
            default: return nil
            }
        }

        var keyword: String {
            switch self {
            case .func: return "func"
            case .table: return "table"
            case .memory: return "memory"
            case .global: return "global"
            case .tag: return "tag"
            case .type: return "type"
            case .module: return "module"
            case .instance: return "instance"
            }
        }
    }

    extension ComponentDefSort {
        var text: String {
            switch self {
            case .core(let coreSort): return "core \(coreSort.keyword)"
            case .func: return "func"
            case .value: return "value"
            case .type: return "type"
            case .component: return "component"
            case .instance: return "instance"
            }
        }
    }

#endif
