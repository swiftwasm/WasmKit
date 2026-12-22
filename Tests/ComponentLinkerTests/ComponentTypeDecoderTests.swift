#if ComponentModel
    import ComponentLinker
    import ComponentModel
    import Testing
    import WasmParser

    @Suite
    struct ComponentTypeDecoderTests {

        @Test
        func roundTripSimpleWorld() throws {
            let encoded = try encodeWorld(
                """
                package test:simple;
                interface greet {
                    hello: func(name: string) -> string;
                }
                world greeter {
                    import greet;
                }
                """, worldName: "greeter")

            let coreModule = buildCoreModule(customSections: [
                (name: "component-type", bytes: encoded)
            ])

            let worlds = try ComponentTypeDecoder.decodeComponentTypeWorlds(from: coreModule)
            #expect(worlds.count == 1)
            #expect(worlds[0].name == "test:simple/greeter")
            #expect(worlds[0].encodingVersion == 4)
            #expect(worlds[0].importNames.count == 1)
            #expect(worlds[0].importNames[0] == "test:simple/greet")
        }

        @Test
        func multipleComponentTypeSections() throws {
            let encoded1 = try encodeWorld(
                """
                package test:one;
                world first {
                    import a: func();
                }
                """, worldName: "first")
            let encoded2 = try encodeWorld(
                """
                package test:two;
                world second {
                    import b: func();
                }
                """, worldName: "second")

            let coreModule = buildCoreModule(customSections: [
                (name: "component-type", bytes: encoded1),
                (name: "component-type:dep", bytes: encoded2),
            ])

            let worlds = try ComponentTypeDecoder.decodeComponentTypeWorlds(from: coreModule)
            #expect(worlds.count == 2)
            #expect(worlds[0].name == "test:one/first")
            #expect(worlds[1].name == "test:two/second")
        }

        @Test
        func noComponentTypeSection() throws {
            let coreModule = buildCoreModule(customSections: [
                (name: "name", bytes: [0x00])
            ])

            #expect(throws: ComponentTypeDecoder.Error.self) {
                try ComponentTypeDecoder.decodeComponentTypeWorlds(from: coreModule)
            }
        }

        @Test
        func importsAndExports() throws {
            let encoded = try encodeWorld(
                """
                package test:full;
                interface reader {
                    read: func() -> string;
                }
                interface writer {
                    write: func(data: string);
                }
                world io-world {
                    import reader;
                    export writer;
                }
                """, worldName: "io-world")

            let coreModule = buildCoreModule(customSections: [
                (name: "component-type", bytes: encoded)
            ])

            let worlds = try ComponentTypeDecoder.decodeComponentTypeWorlds(from: coreModule)
            #expect(worlds.count == 1)
            #expect(worlds[0].name == "test:full/io-world")
            #expect(worlds[0].importNames.count == 1)
            #expect(worlds[0].importNames[0] == "test:full/reader")
            #expect(worlds[0].exportNames.count == 1)
            #expect(worlds[0].exportNames[0] == "test:full/writer")
        }

        @Test
        func typeDeclImports() throws {
            let encoded = try encodeWorld(
                """
                package test:check;
                interface svc { call: func() -> s32; }
                world w { import svc; }
                """, worldName: "w")

            let coreModule = buildCoreModule(customSections: [
                (name: "component-type", bytes: encoded)
            ])

            let worlds = try ComponentTypeDecoder.decodeComponentTypeWorlds(from: coreModule)
            let decls = worlds[0].typeDecl.declarations

            let importDecls = decls.compactMap { decl -> ComponentImportDecl? in
                if case .importDecl(let imp) = decl { return imp }
                return nil
            }
            let typeDecls = decls.filter { decl in
                if case .instanceDecl(.type) = decl { return true }
                return false
            }
            #expect(importDecls.count == 1)
            #expect(importDecls[0].name == "test:check/svc")
            #expect(typeDecls.count >= 1)
        }

        @Test
        func multiByteTypeIndex() throws {
            // 68 bool types, then a function type returning type index 67 as two LEB128 bytes.
            var bytes: [UInt8] = []
            bytes.append(contentsOf: [0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00])

            var typePayload: [UInt8] = []
            appendLEB128(&typePayload, UInt32(69))
            for _ in 0..<68 {
                typePayload.append(0x7F)
            }
            typePayload.append(0x40)  // funcSync opcode
            typePayload.append(0x00)  // 0 params
            typePayload.append(0x00)  // result: single valtype
            typePayload.append(0xC3)
            typePayload.append(0x00)

            bytes.append(0x07)  // section ID: type
            appendLEB128(&bytes, UInt32(typePayload.count))
            bytes.append(contentsOf: typePayload)

            var parser = ComponentParser(bytes: bytes)
            var foundTypes = false
            while let payload = try parser.parseNext() {
                if case .typeSection(let types) = payload {
                    #expect(types.count == 69)
                    foundTypes = true
                }
            }
            #expect(foundTypes)
        }

        @Test
        func emptyCoreModule() throws {
            let module: [UInt8] = [0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00]
            #expect(throws: ComponentTypeDecoder.Error.self) {
                try ComponentTypeDecoder.decodeComponentTypeWorlds(from: module)
            }
        }

        @Test
        func truncatedEncodingVersion() throws {
            var encoded = try encodeWorld(
                """
                package test:simple;
                world w { import a: func(); }
                """, worldName: "w")
            let name = try #require(encoded.firstRange(of: Array("wit-component-encoding".utf8)))
            let version = name.upperBound
            try #require(Array(encoded[version..<version + 2]) == [0x04, 0x00])
            encoded[version] = 0x80
            encoded[version + 1] = 0x80

            let coreModule = buildCoreModule(customSections: [
                (name: "component-type", bytes: encoded)
            ])

            let error = try #require(throws: ComponentTypeDecoder.Error.self) {
                try ComponentTypeDecoder.decodeComponentTypeWorlds(from: coreModule)
            }
            #expect(error.description == "component-type section 'component-type' has a malformed wit-component-encoding version: Unexpected end of byte sequence. at offset 0x2")
        }
    }
#endif
