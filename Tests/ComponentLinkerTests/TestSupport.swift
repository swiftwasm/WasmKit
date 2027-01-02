#if ComponentModel
    import ComponentLinker
    import ComponentModel
    import Testing
    import WIT
    import WasmParser
    import WasmTools

    func buildContext(_ witSource: String) throws -> SemanticsContext {
        let sourceFile = try SourceFileSyntax.parse(witSource, fileName: "test.wit")
        let resolver = PackageResolver()
        let pkg = try resolver.register(packageSources: [sourceFile])
        return SemanticsContext(rootPackage: pkg, packageResolver: resolver)
    }

    func encodeWorld(_ witSource: String, worldName: String) throws -> [UInt8] {
        let ctx = try buildContext(witSource)
        return try ComponentTypeSerializer.encodeComponentType(
            context: ctx, worldName: worldName
        )
    }

    func buildCoreModule(customSections: [(name: String, bytes: [UInt8])]) -> [UInt8] {
        var module: [UInt8] = []
        module.append(contentsOf: [0x00, 0x61, 0x73, 0x6D])
        module.append(contentsOf: [0x01, 0x00, 0x00, 0x00])

        for (name, bytes) in customSections {
            let nameBytes = Array(name.utf8)
            var payload: [UInt8] = []
            appendLEB128(&payload, UInt32(nameBytes.count))
            payload.append(contentsOf: nameBytes)
            payload.append(contentsOf: bytes)

            module.append(0x00)
            appendLEB128(&module, UInt32(payload.count))
            module.append(contentsOf: payload)
        }
        return module
    }

    func appendLEB128(_ buffer: inout [UInt8], _ value: UInt32) {
        var val = value
        repeat {
            var byte = UInt8(val & 0x7F)
            val >>= 7
            if val != 0 { byte |= 0x80 }
            buffer.append(byte)
        } while val != 0
    }

    /// Encodes `world` and returns one line per declaration of the decoded world type.
    func worldDeclarationLines(_ context: SemanticsContext, world: String) throws -> [String] {
        let module = try ComponentTypeSerializer.injectComponentTypeSection(
            coreModule: buildCoreModule(customSections: []), context: context, worldName: world)
        return try #require(ComponentTypeDecoder.decodeComponentTypeWorlds(from: module).first).typeDecl.declarations.map(declarationLine)
    }

    /// Encodes `world` and returns the export names of each instance type in the decoded world type.
    func instanceExports(_ context: SemanticsContext, world: String) throws -> [[String]] {
        let module = try ComponentTypeSerializer.injectComponentTypeSection(
            coreModule: buildCoreModule(customSections: []), context: context, worldName: world)
        return try #require(ComponentTypeDecoder.decodeComponentTypeWorlds(from: module).first).typeDecl.declarations.compactMap { declaration in
            guard case .instanceDecl(.type(.instance(let instance))) = declaration else { return nil }
            return instance.declarations.compactMap { member in
                guard case .exportDecl(let export) = member else { return nil }
                return export.name
            }
        }
    }

    private func declarationLine(_ declaration: ComponentOrInstanceDecl) -> String {
        switch declaration {
        case .importDecl(let imp): return "import \(imp.name) \(externLine(imp.externDesc))"
        case .instanceDecl(.exportDecl(let exp)): return "export \(exp.name) \(externLine(exp.externDesc))"
        case .instanceDecl(.alias(let alias)):
            switch alias.target {
            case .export(let instance, let name): return "alias export \(instance) \(name)"
            case .coreExport(let instance, let name): return "alias core export \(instance) \(name)"
            case .outer(let count, let index): return "alias outer \(count) \(index)"
            }
        case .instanceDecl(.coreType): return "core type"
        case .instanceDecl(.type(.function(let function))):
            let params = function.params.map { "\($0.name): \(valueLine($0.type))" }.joined(separator: ", ")
            let result = function.result.map { " -> \(valueLine($0))" } ?? ""
            return "type func(\(params))\(result)"
        case .instanceDecl(.type(.definedValue(let value))): return "type \(valueLine(value))"
        case .instanceDecl(.type(.instance)): return "type instance"
        case .instanceDecl(.type(.component)): return "type component"
        case .instanceDecl(.type(.resource)): return "type resource"
        }
    }

    private func externLine(_ desc: ComponentExternDesc) -> String {
        switch desc {
        case .instance(let index): return "instance type \(index)"
        case .function(let index): return "func type \(index)"
        case .component(let index): return "component type \(index)"
        case .coreModule(let index): return "core module type \(index)"
        case .type(.eq(let index)): return "type eq \(index)"
        case .type(.subResource): return "type sub resource"
        case .value: return "value"
        }
    }

    /// Returns the module that `wasm-tools component embed --dummy` writes for world `my-world` of `wit`.
    func referenceModule(_ wit: String, flags: [String] = []) throws -> [UInt8] {
        let result = try runWasmTools(
            args: ["component", "embed", "--dummy", "/w.wit", "-w", "my-world", "-o", "/out.wasm"] + flags,
            inputFiles: [WasmToolsInputFile(guestPath: "/w.wit", content: wit)],
            outputPaths: ["/out.wasm"])
        try #require(result.exitCode == 0, Comment(rawValue: result.stderrString))
        return try #require(result.outputFiles.first).content
    }

    /// Returns the payload of the `component-type` custom section of `referenceModule(wit)`.
    func referencePayload(_ wit: String, flags: [String] = []) throws -> [UInt8] {
        Array(try #require(ComponentTypeDecoder.extractComponentTypeSections(from: referenceModule(wit, flags: flags)).first).bytes)
    }

    /// Encodes `world` and returns, for each instance type declared in the world type, one line per declaration.
    func instanceDeclarationLines(_ context: SemanticsContext, world: String) throws -> [[String]] {
        let module = try ComponentTypeSerializer.injectComponentTypeSection(
            coreModule: buildCoreModule(customSections: []), context: context, worldName: world)
        return try #require(ComponentTypeDecoder.decodeComponentTypeWorlds(from: module).first).typeDecl.declarations.compactMap { declaration in
            guard case .instanceDecl(.type(.instance(let instance))) = declaration else { return nil }
            return instance.declarations.map { declarationLine(.instanceDecl($0)) }
        }
    }

    private func valueLine(_ type: ComponentDefValType) -> String {
        switch type {
        case .inlined(.index(let index)): return "\(index.rawValue)"
        case .inlined(.primitive(let primitive)): return "\(primitive)"
        case .list(let element): return "list \(elementLine(element))"
        case .option(let element): return "option \(elementLine(element))"
        case .tuple(let elements): return "tuple " + elements.map(elementLine).joined(separator: " ")
        case .own(let index): return "own \(index.rawValue)"
        case .borrow(let index): return "borrow \(index.rawValue)"
        default: return "\(type)"
        }
    }

    private func elementLine(_ type: ComponentValType) -> String {
        switch type {
        case .index(let index): return "\(index.rawValue)"
        case .primitive(let primitive): return "\(primitive)"
        }
    }
#endif
