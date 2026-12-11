#if ComponentModel
    import ComponentLinker
    import WIT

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
#endif
