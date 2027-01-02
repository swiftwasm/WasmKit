#if canImport(JavaScriptCore)

    import WasmTypes

    /// The host functions and memories that satisfy a module's imports, by module and name.
    public struct JSCImports {
        enum Definition {
            case function(type: FunctionType, body: JSCHostFunction.Body)
            case memory(JSCMemory)

            var kind: String {
                switch self {
                case .function: "function"
                case .memory: "memory"
                }
            }
        }

        struct Name: Hashable {
            let module: WasmName
            let name: WasmName

            init(module: String, name: String) {
                self.module = WasmName(module)
                self.name = WasmName(name)
            }
        }

        var definitions: [Name: Definition] = [:]

        public init() {}

        /// Defines a host function that runs `body` when the instance calls the import
        /// `module`.`name`, replacing an earlier definition of that name.
        ///
        /// Instantiation refuses the definition when `type` differs from the type the module
        /// declares for the import.
        ///
        /// The instance retains `body`. A `body` capturing the instance strongly makes a reference
        /// cycle, and neither the instance nor its engine is ever freed. Reach the instance through
        /// ``JSCCaller/instance`` instead.
        public mutating func define(
            module: String, name: String, type: FunctionType,
            body: @escaping (JSCCaller, [Value]) throws -> [Value]
        ) {
            definitions[Name(module: module, name: name)] = .function(type: type, body: body)
        }

        /// Satisfies the import `module`.`name` with `memory`, replacing an earlier definition of
        /// that name.
        ///
        /// A client cannot create a memory. `memory` comes from ``JSCInstance/memory(named:)``. A
        /// module importing its memory needs another instance of the same engine exporting one.
        public mutating func define(module: String, name: String, memory: JSCMemory) {
            definitions[Name(module: module, name: name)] = .memory(memory)
        }
    }

#endif
