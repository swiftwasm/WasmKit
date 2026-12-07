#if canImport(JavaScriptCore)

    import JavaScriptCore

    package struct JSCModule: ~Copyable {
        let engine: JSCEngine
        let module: JSObjectRef

        init(engine: JSCEngine, module: JSObjectRef) {
            self.engine = engine
            self.module = module
            JSValueProtect(engine.context, module)
        }

        deinit {
            JSValueUnprotect(engine.context, module)
        }

        package consuming func instantiate() throws -> JSCInstance {
            let webAssembly = try engine.objectProperty(named: "WebAssembly", of: engine.global)
            let instanceConstructor = try engine.objectProperty(named: "Instance", of: webAssembly)

            var exception: JSValueRef?
            let instance = JSObjectCallAsConstructor(
                engine.context, instanceConstructor, 1, [module], &exception)
            if let exception { try engine.throwRaised(exception) }
            guard let instance else { throw JSCError(message: "WebAssembly.Instance returned null") }
            let exports = try engine.objectProperty(named: "exports", of: instance)
            return JSCInstance(engine: engine, instance: instance, exports: exports)
        }
    }

#endif
