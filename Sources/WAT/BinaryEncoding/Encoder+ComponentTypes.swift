#if ComponentModel
    import ComponentModel
    import WasmTypes

    extension Encoder {
        /// Writes a component function type, starting with its sync or async opcode.
        package mutating func encode(_ funcType: ComponentFuncType) throws(WatParserError) {
            append(funcType.isAsync ? DefinedTypeOpcode.funcAsync : DefinedTypeOpcode.funcSync)
            writeUnsignedLEB128(UInt32(funcType.params.count))
            for param in funcType.params {
                encode(param.name)
                try encode(param.type)
            }
            try encodeResultList(funcType.result)
        }

        package mutating func encodeResultList(_ result: ComponentDefValType?) throws(WatParserError) {
            if let result {
                append(ResultMarker.hasResult)
                try encode(result)
            } else {
                append(ResultMarker.namedResults)
                output.append(0x00)  // 0 named results = no result
            }
        }

        package mutating func encodeResourceType(destructor: UInt32?) {
            append(DefinedTypeOpcode.resourceSync)
            encode(ValueType.i32)
            if let destructor {
                append(OptionalMarker.present)
                writeUnsignedLEB128(destructor)
            } else {
                append(OptionalMarker.absent)
            }
        }

        /// Writes the binary form of a defined value type.
        ///
        /// - Throws: `WatParserError` for a `stream` with an `end` type. The binary format has no `end` type.
        package mutating func encode(_ valueType: ComponentDefValType) throws(WatParserError) {
            switch valueType {
            case .inlined(let inlined):
                encode(inlined)
            case .own(let typeIndex):
                append(CompositeValTypeOpcode.own)
                writeUnsignedLEB128(UInt32(typeIndex.rawValue))
            case .borrow(let typeIndex):
                append(CompositeValTypeOpcode.borrow)
                writeUnsignedLEB128(UInt32(typeIndex.rawValue))
            case .list(let elemType):
                append(CompositeValTypeOpcode.list)
                encode(elemType)
            case .record(let fields):
                append(CompositeValTypeOpcode.record)
                writeUnsignedLEB128(UInt32(fields.count))
                for field in fields {
                    encode(field.name)
                    encode(field.type)
                }
            case .variant(let cases):
                append(CompositeValTypeOpcode.variant)
                writeUnsignedLEB128(UInt32(cases.count))
                for caseField in cases {
                    encode(caseField.name)
                    encodeOptional(caseField.type)
                    append(OptionalMarker.absent)  // refines: none
                }
            case .tuple(let types):
                append(CompositeValTypeOpcode.tuple)
                writeUnsignedLEB128(UInt32(types.count))
                for type in types {
                    encode(type)
                }
            case .flags(let names):
                append(CompositeValTypeOpcode.flags)
                writeUnsignedLEB128(UInt32(names.count))
                for name in names {
                    encode(name)
                }
            case .`enum`(let names):
                append(CompositeValTypeOpcode.`enum`)
                writeUnsignedLEB128(UInt32(names.count))
                for name in names {
                    encode(name)
                }
            case .option(let innerType):
                append(CompositeValTypeOpcode.option)
                encode(innerType)
            case .result(let okType, let errType):
                append(CompositeValTypeOpcode.result)
                encodeOptional(okType)
                encodeOptional(errType)
            case .resource(let destructor):
                encodeResourceType(destructor: destructor?.rawValue)
            case .stream(let element, let end):
                guard end == nil else {
                    throw WatParserError("binary `stream` type cannot encode a WIT `end` type", location: nil)
                }
                append(CompositeValTypeOpcode.stream)
                encodeOptional(element)
            case .future(let element):
                append(CompositeValTypeOpcode.future)
                encodeOptional(element)
            }
        }

        package mutating func encode(_ valueType: ComponentValType) {
            switch valueType {
            case .primitive(let prim):
                append(prim)
            case .index(let typeIndex):
                // s33: a type index of 0x64 or more must not read as a primitive opcode.
                writeSignedLEB128(Int64(typeIndex.rawValue))
            }
        }

        private mutating func encodeOptional(_ valueType: ComponentValType?) {
            if let valueType {
                append(OptionalMarker.present)
                encode(valueType)
            } else {
                append(OptionalMarker.absent)
            }
        }

        package mutating func encode(_ sort: ComponentDefSort) {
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

        /// Writes an import or export name. An `(interface "...")` name is written like a plain one.
        package mutating func encodeExternName(_ name: String) {
            append(NameVariant.plain)
            encode(name)
        }

        package mutating func encodeSortIndex(_ sort: ComponentDefSort, _ index: UInt32) {
            encode(sort)
            writeUnsignedLEB128(index)
        }
    }
#endif
