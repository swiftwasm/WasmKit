#if canImport(JavaScriptCore)

    import WasmParser
    import WasmTypes

    /// The imports and exports of a module, read from its binary.
    ///
    /// JavaScriptCore reports neither the type of an exported function nor the type a function
    /// import declares.
    struct JSCModuleInterface {
        enum Entity: Equatable {
            case function(FunctionType)
            case memory
            case table
            case global
            case tag

            var kind: String {
                switch self {
                case .function: "function"
                case .memory: "memory"
                case .table: "table"
                case .global: "global"
                case .tag: "tag"
                }
            }
        }

        struct Import {
            let module: String
            let name: String
            let entity: Entity

            static func quoted(module: String, name: String) -> String {
                "'\(module.asciiEscaped).\(name.asciiEscaped)'"
            }

            var quotedName: String { Self.quoted(module: module, name: name) }
        }

        let imports: [Import]
        let exports: [WasmName: Entity]

        init(parsing bytes: ArraySlice<UInt8>) throws(JSCError) {
            var types: [SubType] = []
            var imports: [WasmParser.Import] = []
            var functions: [TypeIndex] = []
            var exports: [Export] = []
            var parser = Parser(bytes: bytes, features: .all)
            do {
                // The sections after the export section declare nothing this type reads.
                parsing: while let payload = try parser.parseNext() {
                    switch payload {
                    case .typeSection(let groups): types = groups.flatMap(\.types)
                    case .importSection(let section): imports = section
                    case .functionSection(let section): functions = section
                    case .exportSection(let section):
                        exports = section
                        break parsing
                    case .startSection, .elementSection, .dataCount, .codeSection, .dataSection:
                        break parsing
                    default: continue
                    }
                }
            } catch {
                throw JSCError(message: "cannot read the module's imports and exports: \(error)")
            }

            func functionType(at index: TypeIndex) throws(JSCError) -> FunctionType {
                guard Int(index) < types.count, case .function(let type) = types[Int(index)].body else {
                    throw JSCError(message: "type index \(index) does not name a function type")
                }
                return type
            }

            var functionTypes: [FunctionType] = []
            var resolved: [Import] = []
            for entry in imports {
                let entity: Entity
                switch entry.descriptor {
                case .function(let index):
                    let type = try functionType(at: index)
                    functionTypes.append(type)
                    entity = .function(type)
                case .memory: entity = .memory
                case .table: entity = .table
                case .global: entity = .global
                case .tag: entity = .tag
                }
                resolved.append(Import(module: entry.module, name: entry.name, entity: entity))
            }
            for index in functions {
                functionTypes.append(try functionType(at: index))
            }

            var entities: [WasmName: Entity] = [:]
            for export in exports {
                let name = WasmName(export.name)
                switch export.descriptor {
                case .function(let index):
                    guard Int(index) < functionTypes.count else {
                        throw JSCError(message: "function index \(index) of '\(export.name.asciiEscaped)' is out of range")
                    }
                    entities[name] = .function(functionTypes[Int(index)])
                case .memory: entities[name] = .memory
                case .table: entities[name] = .table
                case .global: entities[name] = .global
                case .tag: entities[name] = .tag
                }
            }
            self.imports = resolved
            self.exports = entities
        }
    }

#endif
