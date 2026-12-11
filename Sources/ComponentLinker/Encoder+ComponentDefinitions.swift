#if ComponentModel
    import ComponentModel
    package import WAT
    import WasmParser
    import WasmTypes

    extension Encoder {
        package mutating func encode(_ typeDef: ComponentTypeDef) throws(WatParserError) {
            switch typeDef {
            case .definedValue(let valueType):
                try encode(valueType)
            case .function(let funcType):
                try encode(funcType)
            case .component(let componentType):
                output.append(DefinedTypeOpcode.componentType.rawValue)
                writeUnsignedLEB128(UInt32(componentType.declarations.count))
                for decl in componentType.declarations {
                    switch decl {
                    case .importDecl(let importDecl):
                        output.append(TypeDeclTag.import.rawValue)
                        encodeExternName(importDecl.name)
                        try encode(importDecl.externDesc)
                    case .instanceDecl(let instanceDecl):
                        try encode(instanceDecl)
                    }
                }
            case .instance(let instanceType):
                output.append(DefinedTypeOpcode.instanceType.rawValue)
                writeUnsignedLEB128(UInt32(instanceType.declarations.count))
                for decl in instanceType.declarations {
                    try encode(decl)
                }
            case .resource(let destructor):
                encodeResourceType(destructor: destructor)
            }
        }

        private mutating func encode(_ decl: InstanceDecl) throws(WatParserError) {
            switch decl {
            case .coreType(let coreType):
                output.append(TypeDeclTag.coreType.rawValue)
                try encode(coreType)
            case .type(let typeDef):
                output.append(TypeDeclTag.type.rawValue)
                try encode(typeDef)
            case .alias(let alias):
                output.append(TypeDeclTag.alias.rawValue)
                encode(alias)
            case .exportDecl(let exportDecl):
                output.append(TypeDeclTag.export.rawValue)
                encodeExternName(exportDecl.name)
                try encode(exportDecl.externDesc)
            }
        }

        private mutating func encode(_ coreType: CoreTypeDef) throws(WatParserError) {
            switch coreType {
            case .function(let functionType):
                encode(functionType)
            case .module(let moduleType):
                output.append(DefinedTypeOpcode.coreModule.rawValue)
                writeUnsignedLEB128(UInt32(moduleType.declarations.count))
                for decl in moduleType.declarations {
                    try encode(decl)
                }
            }
        }

        private mutating func encode(_ decl: CoreModuleDecl) throws(WatParserError) {
            switch decl {
            case .import(let coreImport):
                output.append(0x00)
                encode(coreImport)
            case .type(let coreType):
                output.append(0x01)
                switch coreType {
                case .function(let functionType):
                    encode(functionType)
                case .module:
                    throw WatParserError("a module type cannot be nested in a module type", location: nil)
                }
            case .alias(let alias):
                output.append(0x02)
                output.append(alias.sort.rawValue)
                switch alias.target {
                case .outer(let count, let index):
                    output.append(0x01)
                    writeUnsignedLEB128(count)
                    writeUnsignedLEB128(index)
                }
            case .exportDecl(let name, let descriptor):
                output.append(0x03)
                encode(name)
                encode(descriptor)
            }
        }

        private mutating func encode(_ desc: ComponentExternDesc) throws(WatParserError) {
            switch desc {
            case .coreModule(let typeIndex):
                output.append(ExternDescKind.coreModule.rawValue)
                output.append(CoreDefSort.module.rawValue)
                writeUnsignedLEB128(typeIndex)
            case .function(let typeIndex):
                output.append(ExternDescKind.function.rawValue)
                writeUnsignedLEB128(typeIndex)
            case .value(.eq(let valueIndex)):
                output.append(ExternDescKind.value.rawValue)
                output.append(0x00)
                writeUnsignedLEB128(valueIndex)
            case .value(.type(.inlined(let valueType))):
                output.append(ExternDescKind.value.rawValue)
                output.append(0x01)
                encode(valueType)
            case .value(.type):
                throw WatParserError("a value bound must be a primitive type or a type index", location: nil)
            case .type(.eq(let typeIndex)):
                output.append(ExternDescKind.type.rawValue)
                output.append(TypeBoundOpcode.eq.rawValue)
                writeUnsignedLEB128(typeIndex)
            case .type(.subResource):
                output.append(ExternDescKind.type.rawValue)
                output.append(TypeBoundOpcode.subResource.rawValue)
            case .component(let typeIndex):
                output.append(ExternDescKind.component.rawValue)
                writeUnsignedLEB128(typeIndex)
            case .instance(let typeIndex):
                output.append(ExternDescKind.instance.rawValue)
                writeUnsignedLEB128(typeIndex)
            }
        }

        package mutating func encode(_ alias: ComponentAlias) {
            encode(alias.sort)
            switch alias.target {
            case .export(let instanceIndex, let name):
                output.append(AliasTargetOpcode.export.rawValue)
                writeUnsignedLEB128(instanceIndex)
                encode(name)
            case .coreExport(let instanceIndex, let name):
                output.append(AliasTargetOpcode.coreExport.rawValue)
                writeUnsignedLEB128(instanceIndex)
                encode(name)
            case .outer(let count, let index):
                output.append(AliasTargetOpcode.outer.rawValue)
                writeUnsignedLEB128(count)
                writeUnsignedLEB128(index)
            }
        }

        package mutating func encode(_ instance: CoreInstanceDefinition) {
            switch instance {
            case .instantiate(let moduleIndex, let args):
                output.append(InstanceForm.instantiate.rawValue)
                writeUnsignedLEB128(moduleIndex)
                writeUnsignedLEB128(UInt32(args.count))
                for arg in args {
                    encode(arg.name)
                    output.append(CoreDefSort.instance.rawValue)
                    writeUnsignedLEB128(arg.instanceIndex)
                }
            case .exports(let exports):
                output.append(InstanceForm.inlineExports.rawValue)
                writeUnsignedLEB128(UInt32(exports.count))
                for export in exports {
                    encode(export.name)
                    output.append(export.sort.rawValue)
                    writeUnsignedLEB128(export.index)
                }
            }
        }

        package mutating func encode(_ instance: ComponentInstanceDefinition) {
            switch instance {
            case .instantiate(let componentIndex, let args):
                output.append(InstanceForm.instantiate.rawValue)
                writeUnsignedLEB128(componentIndex)
                writeUnsignedLEB128(UInt32(args.count))
                for arg in args {
                    encode(arg.name)
                    encodeSortIndex(arg.sort, arg.index)
                }
            case .exports(let exports):
                output.append(InstanceForm.inlineExports.rawValue)
                writeUnsignedLEB128(UInt32(exports.count))
                for export in exports {
                    encodeExternName(export.name)
                    encodeSortIndex(export.sort, export.index)
                }
            }
        }

        package mutating func encode(_ canon: CanonicalDefinition) throws(WatParserError) {
            switch canon {
            case .lift(let coreFuncIndex, let options, let typeIndex):
                output.append(CanonOpcode.lift.rawValue)
                output.append(CoreDefSort.func.rawValue)
                writeUnsignedLEB128(coreFuncIndex)
                encode(options)
                writeUnsignedLEB128(typeIndex)
            case .lower(let funcIndex, let options):
                output.append(CanonOpcode.lower.rawValue)
                output.append(CoreDefSort.func.rawValue)
                writeUnsignedLEB128(funcIndex)
                encode(options)
            case .resourceNew(let typeIndex):
                output.append(CanonOpcode.resourceNew.rawValue)
                writeUnsignedLEB128(typeIndex)
            case .resourceDrop(let typeIndex):
                output.append(CanonOpcode.resourceDrop.rawValue)
                writeUnsignedLEB128(typeIndex)
            case .resourceRep(let typeIndex):
                output.append(CanonOpcode.resourceRep.rawValue)
                writeUnsignedLEB128(typeIndex)
            case .asyncBuiltin(let builtin):
                output.append(builtin.opcode.rawValue)
                try encode(builtin.immediates)
            }
        }

        private mutating func encode(_ immediates: AsyncCanonicalImmediates) throws(WatParserError) {
            switch immediates {
            case .none:
                break
            case .type(let typeIndex):
                writeUnsignedLEB128(typeIndex)
            case .typeWithOptions(let typeIndex, let options):
                writeUnsignedLEB128(typeIndex)
                encode(options)
            case .typeWithAsyncFlag(let typeIndex, let isAsync):
                writeUnsignedLEB128(typeIndex)
                encodeFlag(isAsync)
            case .asyncFlag(let isAsync):
                encodeFlag(isAsync)
            case .cancellableFlag(let cancellable):
                encodeFlag(cancellable)
            case .cancellableWithMemory(let cancellable, let memoryIndex):
                encodeFlag(cancellable)
                writeUnsignedLEB128(memoryIndex)
            case .resultListWithOptions(let result, let options):
                try encodeResultList(result)
                encode(options)
            case .context(let valueType, let slot):
                switch valueType {
                case .i32: encode(ValueType.i32)
                case .i64: encode(ValueType.i64)
                }
                writeUnsignedLEB128(slot)
            case .typeWithTable(let coreTypeIndex, let tableIndex):
                writeUnsignedLEB128(coreTypeIndex)
                writeUnsignedLEB128(tableIndex)
            }
        }

        private mutating func encode(_ options: [CanonicalOption]) {
            writeUnsignedLEB128(UInt32(options.count))
            for option in options {
                switch option {
                case .utf8:
                    output.append(CanonOptionTag.stringEncodingUtf8.rawValue)
                case .utf16:
                    output.append(CanonOptionTag.stringEncodingUtf16.rawValue)
                case .latin1UTF16:
                    output.append(CanonOptionTag.stringEncodingLatin1Utf16.rawValue)
                case .memory(let memoryIndex):
                    output.append(CanonOptionTag.memory.rawValue)
                    writeUnsignedLEB128(memoryIndex)
                case .realloc(let funcIndex):
                    output.append(CanonOptionTag.realloc.rawValue)
                    writeUnsignedLEB128(funcIndex)
                case .postReturn(let funcIndex):
                    output.append(CanonOptionTag.postReturn.rawValue)
                    writeUnsignedLEB128(funcIndex)
                case .async:
                    output.append(CanonOptionTag.async.rawValue)
                case .callback(let funcIndex):
                    output.append(CanonOptionTag.callback.rawValue)
                    writeUnsignedLEB128(funcIndex)
                }
            }
        }

        package mutating func encode(_ importDef: ComponentImportDef) throws(WatParserError) {
            encodeExternName(importDef.name)
            try encode(importDef.externDesc)
        }

        package mutating func encode(_ exportDef: ComponentExportDef) throws(WatParserError) {
            encodeExternName(exportDef.name)
            encodeSortIndex(exportDef.sort, exportDef.index)
            if let externDesc = exportDef.externDesc {
                output.append(OptionalMarker.present.rawValue)
                try encode(externDesc)
            } else {
                output.append(OptionalMarker.absent.rawValue)
            }
        }
    }
#endif
