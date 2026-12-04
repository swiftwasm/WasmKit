#if ComponentModel
    import ComponentModel
    import WasmParser
    import WasmTypes

    /// Binary encoder for components. Iterates the definitions in order,
    /// batching consecutive same-type definitions into sections.
    package struct ComponentEncoder: Sendable {
        private struct Frame {
            var output = Encoder()
            var section = Encoder()
            var kind: ComponentSectionID?
            var count: UInt32 = 0

            init() {
                output.writeComponentHeader()
            }

            mutating func flushSection() {
                guard let kind else { return }
                output.section(id: kind.rawValue) { encoder in
                    encoder.writeUnsignedLEB128(count)
                    encoder.output.append(contentsOf: section.output)
                }
                section.output.removeAll(keepingCapacity: true)
                self.kind = nil
                count = 0
            }

            mutating func writeStandalone(_ kind: ComponentSectionID, bytes: [UInt8]) {
                flushSection()
                output.section(id: kind.rawValue) { encoder in
                    encoder.output.append(contentsOf: bytes)
                }
            }
        }

        private var frames: [Frame] = []
        private var result: [UInt8] = []

        package init(features: WasmFeatureSet = .default) {}

        /// Encode a retained WAST component using the same events as the WAT parser.
        package mutating func encode(
            _ component: ComponentWatParser.ComponentDef, options: EncodeOptions
        ) throws(WatParserError) -> [UInt8] {
            defer { frames.removeAll(keepingCapacity: true) }
            try consume(.begin)
            var stack = [(component: component, next: 0)]
            while let item = stack.popLast() {
                if item.next == item.component.definitions.count {
                    try consume(.end(options.nameSection ? item.component.debugNames : nil))
                    continue
                }
                stack.append((item.component, item.next + 1))
                switch item.component.definitions[item.next] {
                case .nestedComponent(let child):
                    try consume(.begin)
                    stack.append((child, 0))
                case let definition:
                    try consume(.definition(definition))
                }
            }
            return takeResult()
        }

        mutating func consume(_ event: ComponentParseEvent) throws(WatParserError) {
            switch event {
            case .begin:
                frames.append(Frame())
            case .definition(let definition):
                let kind = definition.sectionKind
                let frame = frames.count - 1
                switch kind {
                case .coreModule, .start:
                    var payload = Encoder()
                    try Self.encodeDefinition(definition, encoder: &payload)
                    frames[frame].writeStandalone(kind, bytes: payload.output)
                default:
                    if frames[frame].kind != kind {
                        frames[frame].flushSection()
                        frames[frame].kind = kind
                    }
                    try Self.encodeDefinition(definition, encoder: &frames[frame].section)
                    frames[frame].count += 1
                }
            case .end(let names):
                var frame = frames.removeLast()
                frame.flushSection()
                if let names {
                    Self.encodeNameSection(names, encoder: &frame.output)
                }
                if frames.isEmpty {
                    result = frame.output.output
                } else {
                    frames[frames.count - 1].writeStandalone(.component, bytes: frame.output.output)
                }
            }
        }

        mutating func takeResult() -> [UInt8] {
            let bytes = result
            result = []
            return bytes
        }

        private static func encodeDefinition(
            _ definition: ComponentDefinition,
            encoder: inout Encoder
        ) throws(WatParserError) {
            switch definition {
            case .coreModule(let moduleDef):
                try Self.encodeCoreModule(moduleDef, encoder: &encoder)

            case .coreInstance(let instanceDef):
                Self.encodeCoreInstance(
                    instanceDef,
                    encoder: &encoder
                )

            case .coreType(let coreTypeDef):
                Self.encodeCoreType(coreTypeDef, encoder: &encoder)

            case .componentType(let typeDef):
                try Self.encodeComponentType(
                    typeDef,
                    encoder: &encoder
                )

            case .nestedComponent:
                preconditionFailure("Nested components are emitted as paired begin and end events")

            case .componentInstance(let instanceDef):
                Self.encodeComponentInstance(
                    instanceDef,
                    encoder: &encoder
                )

            case .alias(let aliasDef):
                Self.encodeAlias(aliasDef, encoder: &encoder)

            case .canon(let canonDef):
                try Self.encodeCanon(
                    canonDef,
                    encoder: &encoder
                )

            case .componentStart(let startDef):
                Self.encodeStart(
                    startDef,
                    encoder: &encoder
                )

            case .componentImport(let importDef):
                try Self.encodeImport(
                    importDef,
                    encoder: &encoder
                )

            case .componentExport(let exportDef):
                try Self.encodeExport(
                    exportDef,
                    encoder: &encoder
                )
            }
        }

        // MARK: - Individual Definition Encoders

        private static func encodeCoreModule(
            _ moduleDef: ComponentWatParser.ModuleDef,
            encoder: inout Encoder
        ) throws(WatParserError) {
            switch moduleDef.content {
            case .binary(let bytes):
                encoder.output.append(contentsOf: bytes)
            case .wat(var mutableWat):
                if mutableWat.id == nil, let id = moduleDef.id {
                    mutableWat.id = .identifier(id.value)
                }
                let moduleBytes = try WAT.encode(
                    module: &mutableWat,
                    options: EncodeOptions(nameSection: true)
                )
                encoder.output.append(contentsOf: moduleBytes)
            case .placeholder:
                preconditionFailure("encodeCoreModule called for placeholder module (alias/import)")
            }
        }

        private static func encodeCoreInstance(
            _ instanceDef: ComponentWatParser.CoreInstanceDef,
            encoder: inout Encoder
        ) {
            switch instanceDef.form {
            case .instantiate(let moduleId, let arguments):
                encoder.append(InstanceForm.instantiate)

                // Module index
                encoder.writeUnsignedLEB128(moduleId)

                // Arguments
                encoder.writeUnsignedLEB128(UInt32(arguments.count))
                for arg in arguments {
                    encoder.encode(arg.importName)
                    encoder.append(CoreDefSort.instance)
                    encoder.writeUnsignedLEB128(arg.instanceIndex)
                }

            case .exports(let exports):
                // Binary.md: core:instanceexpr ::= 0x01 e*:vec(<core:inlineexport>)
                // core:inlineexport ::= n:<core:name> si:<core:sortidx>
                // core:sortidx ::= sort:<core:sort> idx:<u32>
                encoder.append(InstanceForm.inlineExports)
                encoder.writeUnsignedLEB128(UInt32(exports.count))
                for export in exports {
                    encoder.encode(export.name)
                    encoder.append(export.sort)
                    encoder.writeUnsignedLEB128(export.index)
                }
            }
        }

        private static func encodeCoreType(
            _ coreTypeDef: ComponentWatParser.CoreTypeDef,
            encoder: inout Encoder
        ) {
            switch coreTypeDef.kind {
            case .function(let funcType):
                encoder.encode(funcType.signature)

            case .module(let moduleTypeDef):
                encoder.append(DefinedTypeOpcode.coreModule)
                encoder.writeUnsignedLEB128(UInt32(moduleTypeDef.declarations.count))
                for decl in moduleTypeDef.declarations {
                    encodeModuleDecl(decl, encoder: &encoder)
                }
            }
        }

        private static func encodeModuleDecl(
            _ decl: ComponentWatParser.CoreModuleDecl<UInt32>,
            encoder: inout Encoder
        ) {
            switch decl {
            case .type(let funcType):
                // Type declaration in module type body
                encoder.output.append(0x01)  // type declaration tag
                encoder.encode(funcType)

            case .import(let importDef):
                encoder.output.append(0x00)  // import declaration
                encoder.encode(importDef.moduleName)
                encoder.encode(importDef.name)
                encodeCoreImportDesc(importDef.descriptor, encoder: &encoder)

            case .alias(let alias):
                encoder.output.append(0x02)  // alias declaration
                encoder.append(CoreDefSort.type)
                encoder.output.append(0x01)  // outer alias kind
                encoder.writeUnsignedLEB128(alias.outerCount)
                encoder.writeUnsignedLEB128(alias.targetIndex)

            case .export(let exportDef):
                encoder.output.append(0x03)  // export declaration
                encoder.encode(exportDef.name)
                encodeCoreImportDesc(exportDef.descriptor, encoder: &encoder)
            }
        }

        /// Encode a core import/export descriptor (core:importdesc in the binary spec).
        /// Used for both import declarations and export declarations in module types.
        private static func encodeCoreImportDesc(
            _ desc: ComponentWatParser.CoreImportDesc<UInt32>,
            encoder: inout Encoder
        ) {
            switch desc {
            case .func(let typeRef):
                encoder.output.append(0x00)  // func
                encoder.writeUnsignedLEB128(typeRef)
            case .global(let globalType):
                encoder.output.append(0x03)  // global
                globalType.encode(to: &encoder)
            case .table(let tableType):
                encoder.output.append(0x01)  // table
                tableType.encode(to: &encoder)
            case .memory(let memoryType):
                encoder.output.append(0x02)  // memory
                memoryType.encode(to: &encoder)
            }
        }

        private static func encodeComponentType(
            _ typeDef: ComponentWatParser.ComponentTypeDef,
            encoder: inout Encoder
        ) throws(WatParserError) {
            switch typeDef.kind {
            case .function(let funcType):
                encoder.append(funcType.isAsync ? DefinedTypeOpcode.funcAsync : DefinedTypeOpcode.funcSync)
                try encodeFuncType(funcType, encoder: &encoder)

            case .value(let valueType):
                try encodeValueType(valueType, encoder: &encoder)

            case .instance(let decls):
                encoder.append(DefinedTypeOpcode.instanceType)
                try encodeComponentTypeDecls(decls, encoder: &encoder)

            case .component(let decls):
                encoder.append(DefinedTypeOpcode.componentType)
                try encodeComponentTypeDecls(decls, encoder: &encoder)
            }
        }

        private static func encodeFuncType(
            _ funcType: ComponentFuncType,
            encoder: inout Encoder
        ) throws(WatParserError) {
            // Params
            encoder.writeUnsignedLEB128(UInt32(funcType.params.count))
            for param in funcType.params {
                encoder.encode(param.name)
                try encodeValueType(param.type, encoder: &encoder)
            }

            try encodeResultList(funcType.result, encoder: &encoder)
        }

        private static func encodeResultList(
            _ result: ComponentDefValType?,
            encoder: inout Encoder
        ) throws(WatParserError) {
            if let result {
                encoder.append(ResultMarker.hasResult)
                try encodeValueType(result, encoder: &encoder)
            } else {
                encoder.append(ResultMarker.namedResults)
                encoder.output.append(0x00)  // 0 named results = no result
            }
        }

        private static func encodeValueType(
            _ valueType: ComponentDefValType,
            encoder: inout Encoder
        ) throws(WatParserError) {
            switch valueType {
            // Inlined types (primitive or indexed)
            case .inlined(let inlined):
                try encodeInlinedValueType(inlined, encoder: &encoder)
            case .own(let typeIndex):
                encoder.append(CompositeValTypeOpcode.own)
                encoder.writeUnsignedLEB128(UInt32(typeIndex.rawValue))
            case .borrow(let typeIndex):
                encoder.append(CompositeValTypeOpcode.borrow)
                encoder.writeUnsignedLEB128(UInt32(typeIndex.rawValue))
            case .list(let elemType):
                encoder.append(CompositeValTypeOpcode.list)
                try encodeInlinedValueType(elemType, encoder: &encoder)
            case .record(let fields):
                encoder.append(CompositeValTypeOpcode.record)
                encoder.writeUnsignedLEB128(UInt32(fields.count))
                for field in fields {
                    encoder.encode(field.name)
                    try encodeInlinedValueType(field.type, encoder: &encoder)
                }
            case .variant(let cases):
                encoder.append(CompositeValTypeOpcode.variant)
                encoder.writeUnsignedLEB128(UInt32(cases.count))
                for caseField in cases {
                    encoder.encode(caseField.name)
                    try encodeOptionalValueType(caseField.type, encoder: &encoder)
                    encoder.append(OptionalMarker.absent)  // refines: none
                }
            case .tuple(let types):
                encoder.append(CompositeValTypeOpcode.tuple)
                encoder.writeUnsignedLEB128(UInt32(types.count))
                for type in types {
                    try encodeInlinedValueType(type, encoder: &encoder)
                }
            case .flags(let names):
                encoder.append(CompositeValTypeOpcode.flags)
                encoder.writeUnsignedLEB128(UInt32(names.count))
                for name in names {
                    encoder.encode(name)
                }
            case .`enum`(let names):
                encoder.append(CompositeValTypeOpcode.`enum`)
                encoder.writeUnsignedLEB128(UInt32(names.count))
                for name in names {
                    encoder.encode(name)
                }
            case .option(let innerType):
                encoder.append(CompositeValTypeOpcode.option)
                try encodeInlinedValueType(innerType, encoder: &encoder)
            case .result(let okType, let errType):
                encoder.append(CompositeValTypeOpcode.result)
                try encodeOptionalValueType(okType, encoder: &encoder)
                try encodeOptionalValueType(errType, encoder: &encoder)
            case .resource(let destructor):
                encoder.append(DefinedTypeOpcode.resourceSync)
                encoder.encode(ValueType.i32)
                if let dtor = destructor {
                    encoder.append(OptionalMarker.present)
                    encoder.writeUnsignedLEB128(UInt32(dtor.rawValue))
                } else {
                    encoder.append(OptionalMarker.absent)
                }
            case .stream(let element, let end):
                guard end == nil else {
                    throw WatParserError("binary `stream` type cannot encode a WIT `end` type", location: nil)
                }
                encoder.append(CompositeValTypeOpcode.stream)
                try encodeOptionalValueType(element, encoder: &encoder)
            case .future(let element):
                encoder.append(CompositeValTypeOpcode.future)
                try encodeOptionalValueType(element, encoder: &encoder)
            }
        }

        private static func encodeOptionalValueType(
            _ valType: ComponentValType?, encoder: inout Encoder
        ) throws(WatParserError) {
            if let valType {
                encoder.append(OptionalMarker.present)
                try encodeInlinedValueType(valType, encoder: &encoder)
            } else {
                encoder.append(OptionalMarker.absent)
            }
        }

        private static func encodeInlinedValueType(
            _ valType: ComponentValType,
            encoder: inout Encoder
        ) throws(WatParserError) {
            switch valType {
            case .primitive(let prim):
                encoder.append(prim)
            case .index(let typeIndex):
                // Value types use s33 encoding: primitives are negative (0x64-0x7F single bytes),
                // type indices are non-negative signed LEB128. Signed encoding ensures
                // indices >= 100 (0x64) don't collide with primitive opcodes.
                encoder.writeSignedLEB128(Int64(typeIndex.rawValue))
            }
        }

        private static func encodeComponentTypeDecls(
            _ decls: [ComponentWatParser.ComponentDecl],
            encoder: inout Encoder
        ) throws(WatParserError) {
            encoder.writeUnsignedLEB128(UInt32(decls.count))
            for decl in decls {
                switch decl {
                case .coreType(let coreTypeDef):
                    encoder.append(TypeDeclTag.coreType)
                    encodeCoreType(coreTypeDef, encoder: &encoder)
                case .type(let typeDef):
                    encoder.append(TypeDeclTag.type)
                    try encodeComponentType(typeDef, encoder: &encoder)
                case .alias(let aliasDecl):
                    encoder.append(TypeDeclTag.alias)
                    try encodeTypeAliasDecl(aliasDecl, encoder: &encoder)
                case .import(let externDecl):
                    encoder.append(TypeDeclTag.import)
                    encodeComponentExternName(externDecl.name, encoder: &encoder)
                    try encodeTypeExternDesc(externDecl.descriptor, encoder: &encoder)
                case .export(let externDecl):
                    encoder.append(TypeDeclTag.export)
                    encodeComponentExternName(externDecl.name, encoder: &encoder)
                    try encodeTypeExternDesc(externDecl.descriptor, encoder: &encoder)
                }
            }
        }

        private static func encodeTypeAliasDecl(
            _ aliasDecl: ComponentWatParser.TypeAliasDecl,
            encoder: inout Encoder
        ) throws(WatParserError) {
            // Component Model Binary.md: alias ::= s:<sort> t:<aliastarget>
            encoder.encode(aliasDecl.sort)

            switch aliasDecl.target {
            case .export(let instanceIndex, let exportName):
                encoder.append(AliasTargetOpcode.export)
                encoder.writeUnsignedLEB128(instanceIndex)
                encoder.encode(exportName)

            case .outer(let outerCount, let typeIndex):
                encoder.append(AliasTargetOpcode.outer)
                encoder.writeUnsignedLEB128(outerCount)
                encoder.writeUnsignedLEB128(typeIndex)
            }
        }

        private static func encodeTypeExternDesc(
            _ desc: ComponentWatParser.TypeExternDesc,
            encoder: inout Encoder
        ) throws(WatParserError) {
            switch desc {
            case .coreModule(_, let coreTypeIndex):
                encoder.append(ExternDescKind.coreModule)
                encoder.append(CoreDefSort.module)
                encoder.writeUnsignedLEB128(coreTypeIndex)

            case .function(_, let typeIndex):
                encoder.append(ExternDescKind.function)
                if let typeIndex = typeIndex {
                    encoder.writeUnsignedLEB128(typeIndex)
                } else {
                    encoder.writeUnsignedLEB128(UInt32(0))  // placeholder
                }

            case .type(_, let bound):
                encoder.append(ExternDescKind.type)
                encodeTypeBound(bound, encoder: &encoder)

            case .instance(_, let typeIndex):
                encoder.append(ExternDescKind.instance)
                if let typeIndex = typeIndex {
                    encoder.writeUnsignedLEB128(typeIndex)
                } else {
                    encoder.writeUnsignedLEB128(UInt32(0))  // placeholder
                }

            case .value(_, let typeIndex):
                encoder.append(ExternDescKind.value)
                if let typeIndex = typeIndex {
                    encoder.writeUnsignedLEB128(typeIndex)
                } else {
                    encoder.writeUnsignedLEB128(UInt32(0))  // placeholder
                }

            case .component(_, let typeIndex):
                encoder.append(ExternDescKind.component)
                if let typeIndex = typeIndex {
                    encoder.writeUnsignedLEB128(typeIndex)
                } else {
                    encoder.writeUnsignedLEB128(UInt32(0))  // placeholder
                }
            }
        }

        private static func encodeTypeBound(
            _ bound: ComponentWatParser.TypeBound,
            encoder: inout Encoder
        ) {
            switch bound {
            case .subResource:
                encoder.append(TypeBoundOpcode.subResource)
            case .eq(let typeIndex):
                encoder.append(TypeBoundOpcode.eq)
                encoder.writeUnsignedLEB128(typeIndex)
            }
        }

        private static func encodeComponentInstance(
            _ instanceDef: ComponentWatParser.ComponentInstanceDef,
            encoder: inout Encoder
        ) {
            guard let componentIndex = instanceDef.componentRef else {
                // Value-based instance: (instance (export "name" (<sort> $ref)) ...)
                encoder.append(InstanceForm.inlineExports)
                encoder.writeUnsignedLEB128(UInt32(instanceDef.exports.count))
                for export in instanceDef.exports {
                    encodeComponentExternName(export.name, encoder: &encoder)
                    encodeSortIndex(export.sort, export.ref, encoder: &encoder)
                }
                return
            }

            encoder.append(InstanceForm.instantiate)

            encoder.writeUnsignedLEB128(componentIndex)

            encoder.writeUnsignedLEB128(UInt32(instanceDef.arguments.count))
            for arg in instanceDef.arguments {
                encoder.encode(arg.name)
                encodeSortIndex(arg.sort, arg.ref, encoder: &encoder)
            }
        }

        private static func encodeSortIndex(_ sort: ComponentDefSort, _ index: UInt32, encoder: inout Encoder) {
            encoder.encode(sort)
            encoder.writeUnsignedLEB128(index)
        }

        private static func encodeAlias(
            _ aliasDef: ComponentWatParser.ComponentAlias,
            encoder: inout Encoder
        ) {
            encoder.encode(aliasDef.sort)

            switch aliasDef.target {
            case .coreExport(let instanceIndex, let exportName):
                encoder.append(AliasTargetOpcode.coreExport)
                encoder.writeUnsignedLEB128(instanceIndex)
                encoder.encode(exportName)

            case .componentExport(let instanceIndex, let exportName):
                encoder.append(AliasTargetOpcode.export)
                encoder.writeUnsignedLEB128(instanceIndex)
                encoder.encode(exportName)

            case .outer(let outerCount, let targetIndex):
                encoder.append(AliasTargetOpcode.outer)
                encoder.writeUnsignedLEB128(outerCount)
                encoder.writeUnsignedLEB128(targetIndex)
            }
        }

        private static func encodeCanon(
            _ canonDef: ComponentWatParser.CanonDef,
            encoder: inout Encoder
        ) throws(WatParserError) {
            switch canonDef.kind {
            case .lift(let funcIndex):
                encoder.append(CanonOpcode.lift)
                encoder.append(CoreDefSort.func)

                encoder.writeUnsignedLEB128(funcIndex)

                encodeCanonOptions(canonDef.options, encoder: &encoder)
                // Emit the type index
                if let liftTypeIndex = canonDef.liftTypeIndex {
                    encoder.writeUnsignedLEB128(UInt32(liftTypeIndex))
                } else {
                    encoder.writeUnsignedLEB128(UInt32(0))  // Default to type 0
                }

            case .lower(let componentFuncIndex):
                encoder.append(CanonOpcode.lower)
                encoder.append(CoreDefSort.func)
                encoder.writeUnsignedLEB128(componentFuncIndex.rawValue)
                encodeCanonOptions(canonDef.options, encoder: &encoder)

            case .resourceNew(let typeRef):
                encoder.append(CanonOpcode.resourceNew)
                encoder.writeUnsignedLEB128(typeRef)

            case .resourceDrop(let typeRef):
                encoder.append(CanonOpcode.resourceDrop)
                encoder.writeUnsignedLEB128(typeRef)

            case .resourceRep(let typeRef):
                encoder.append(CanonOpcode.resourceRep)
                encoder.writeUnsignedLEB128(typeRef)

            case .asyncBuiltin(let opcode, let immediate):
                encoder.append(opcode)
                try encodeAsyncImmediate(immediate, encoder: &encoder)
            }
        }

        private static func encodeCanonOptions(
            _ options: [ComponentWatParser.CanonDef.Option],
            encoder: inout Encoder
        ) {
            encoder.writeUnsignedLEB128(UInt32(options.count))
            for option in options {
                switch option {
                case .stringEncoding(let encoding):
                    switch encoding {
                    case .utf8:
                        encoder.append(CanonOptionTag.stringEncodingUtf8)
                    case .utf16:
                        encoder.append(CanonOptionTag.stringEncodingUtf16)
                    case .latin1UTF16:
                        encoder.append(CanonOptionTag.stringEncodingLatin1Utf16)
                    }
                case .memory(let index):
                    encoder.append(CanonOptionTag.memory)
                    encoder.writeUnsignedLEB128(index)
                case .realloc(let funcIndex):
                    encoder.append(CanonOptionTag.realloc)
                    encoder.writeUnsignedLEB128(funcIndex)
                case .postReturn(let funcIndex):
                    encoder.append(CanonOptionTag.postReturn)
                    encoder.writeUnsignedLEB128(funcIndex)
                case .async:
                    encoder.append(CanonOptionTag.async)
                case .callback(let funcIndex):
                    encoder.append(CanonOptionTag.callback)
                    encoder.writeUnsignedLEB128(funcIndex)
                }
            }
        }

        /// Encodes the immediates of an async canon built-in, the inverse of
        /// `ComponentParser.parseAsyncCanonicalImmediates`.
        private static func encodeAsyncImmediate(
            _ immediate: ComponentWatParser.CanonDef.AsyncImmediate,
            encoder: inout Encoder
        ) throws(WatParserError) {
            switch immediate {
            case .none:
                break

            case .type(let typeIndex):
                encoder.writeUnsignedLEB128(typeIndex)

            case .typeWithOptions(let typeIndex, let options):
                encoder.writeUnsignedLEB128(typeIndex)
                encodeCanonOptions(options, encoder: &encoder)

            case .typeWithAsyncFlag(let typeIndex, let isAsync):
                encoder.writeUnsignedLEB128(typeIndex)
                encoder.encodeFlag(isAsync)

            case .asyncFlag(let isAsync):
                encoder.encodeFlag(isAsync)

            case .cancellableFlag(let cancellable):
                encoder.encodeFlag(cancellable)

            case .cancellableWithMemory(let cancellable, let memoryIndex):
                encoder.encodeFlag(cancellable)
                encoder.writeUnsignedLEB128(memoryIndex)

            case .resultListWithOptions(let result, let options):
                try encodeResultList(result, encoder: &encoder)
                encodeCanonOptions(options, encoder: &encoder)

            case .context(let valueType, let slot):
                switch valueType {
                case .i32: encoder.encode(ValueType.i32)
                case .i64: encoder.encode(ValueType.i64)
                }
                encoder.writeUnsignedLEB128(slot)

            case .typeWithTable(let coreTypeIndex, let tableIndex):
                encoder.writeUnsignedLEB128(coreTypeIndex)
                encoder.writeUnsignedLEB128(tableIndex)
            }
        }

        private static func encodeStart(
            _ startDef: ComponentWatParser.StartDef, encoder: inout Encoder
        ) {
            // start ::= f:<funcidx> arg*:vec(<valueidx>) r:<u32>
            encoder.writeUnsignedLEB128(startDef.funcRef)
            encoder.writeUnsignedLEB128(UInt32(startDef.args.count))
            for index in startDef.args {
                encoder.writeUnsignedLEB128(index)
            }
            encoder.writeUnsignedLEB128(UInt32(startDef.resultCount))
        }

        private static func encodeComponentExternName(
            _ name: ComponentWatParser.ComponentExternName,
            encoder: inout Encoder
        ) {
            // `(interface "...")` and a bare string both encode as plain names: the name
            // string holds the interface path.
            encoder.append(NameVariant.plain)
            encoder.encode(name.string)
        }

        private static func encodeImport(
            _ importDef: ComponentWatParser.ImportDef,
            encoder: inout Encoder
        ) throws(WatParserError) {
            // Import name
            encodeComponentExternName(importDef.importName, encoder: &encoder)

            // Descriptor
            try encodeExternDesc(importDef.descriptor, encoder: &encoder)
        }

        private static func encodeExport(
            _ exportDef: ComponentWatParser.ExportDef,
            encoder: inout Encoder
        ) throws(WatParserError) {
            // Export name
            encodeComponentExternName(exportDef.exportName, encoder: &encoder)

            func encodeTypeAnnotation() throws(WatParserError) {
                if let annotation = exportDef.typeAnnotation {
                    encoder.append(OptionalMarker.present)
                    encoder.append(annotation.kind)
                    encoder.writeUnsignedLEB128(UInt32(annotation.typeIndex))
                } else {
                    encoder.append(OptionalMarker.absent)
                }
            }

            switch exportDef.descriptor {
            case .module(let index), .coreModule(let index):
                encodeSortIndex(.core(.module), index, encoder: &encoder)
            case .function(let index):
                encodeSortIndex(.func, index, encoder: &encoder)
            case .value(let index):
                encodeSortIndex(.value, index, encoder: &encoder)
            case .valueType(let type):
                encoder.encode(ComponentDefSort.value)
                try encodeValueType(type, encoder: &encoder)
            case .type(let index, _):
                encodeSortIndex(.type, index, encoder: &encoder)
            case .component(let index):
                encodeSortIndex(.component, index, encoder: &encoder)
            case .instance(let index):
                encodeSortIndex(.instance, index, encoder: &encoder)
            }
            try encodeTypeAnnotation()
        }

        private static func encodeExternDesc(
            _ desc: ComponentWatParser.ExternDesc,
            encoder: inout Encoder
        ) throws(WatParserError) {
            switch desc {
            case .module:
                throw WatParserError("An import cannot reference a core module by index", location: nil)
            case .coreModule(let index):
                encoder.append(ExternDescKind.coreModule)
                encoder.append(CoreDefSort.module)
                encoder.writeUnsignedLEB128(index)
            case .function(let index):
                encoder.append(ExternDescKind.function)
                encoder.writeUnsignedLEB128(index)
            case .value(let index):
                encoder.append(ExternDescKind.value)
                encoder.writeUnsignedLEB128(index)
            case .valueType(let type):
                encoder.append(ExternDescKind.value)
                try encodeValueType(type, encoder: &encoder)
            case .type(let index, let bound):
                encoder.append(ExternDescKind.type)
                if let bound {
                    encodeTypeBound(bound, encoder: &encoder)
                } else {
                    encoder.writeUnsignedLEB128(index)
                }
            case .component(let index):
                encoder.append(ExternDescKind.component)
                encoder.writeUnsignedLEB128(index)
            case .instance(let index):
                encoder.append(ExternDescKind.instance)
                encoder.writeUnsignedLEB128(index)
            }
        }

        // MARK: - Name Section

        private static func encodeNameSection(_ names: ComponentDebugNames, encoder: inout Encoder) {
            guard names.component != nil || names.maps.contains(where: { !$0.names.isEmpty }) else { return }
            encoder.section(id: 0) { encoder in
                encoder.encode("component-name")
                if let component = names.component {
                    encoder.section(id: 0) { encoder in
                        encoder.encode(String(component.dropFirst()))
                    }
                }
                for map in names.maps {
                    encoder.encodeSortNameMap(sort: map.sort, names: map.names)
                }
            }
        }
    }

    extension Encoder {
        fileprivate mutating func encode(_ sort: ComponentDefSort) {
            switch sort {
            case .core(let coreSort):
                append(ComponentSortOpcode.core)
                append(coreSort)
            case .func: append(ComponentSortOpcode.function)
            case .value: append(ComponentSortOpcode.value)
            case .type: append(ComponentSortOpcode.type)
            case .component: append(ComponentSortOpcode.component)
            case .instance: append(ComponentSortOpcode.instance)
            }
        }

        fileprivate mutating func encodeFlag(_ flag: Bool) {
            output.append(flag ? 0x01 : 0x00)
        }

        /// Encode a sort name map subsection (subsection id 1) for the component name section.
        /// Each block emits the sort followed by a vector of (index, name) pairs.
        fileprivate mutating func encodeSortNameMap(
            sort: ComponentDefSort,
            names: [(Int, String)]
        ) {
            guard !names.isEmpty else { return }
            section(id: 1) { encoder in
                encoder.encode(sort)
                encoder.encodeVector(names) { entry, encoder in
                    let (index, name) = entry
                    encoder.writeUnsignedLEB128(UInt(index))
                    encoder.encode(String(name.dropFirst()))
                }
            }
        }
    }

#endif
