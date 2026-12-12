#if ComponentModel
    import ComponentLinker
    import Testing

    @Suite
    struct WorldMetadataTests {

        private func makeWorld(_ witSource: String, worldName: String) throws -> ComponentTypeDecoder.DecodedWorld {
            let encoded = try encodeWorld(witSource, worldName: worldName)
            let coreModule = buildCoreModule(customSections: [
                (name: "component-type", bytes: encoded)
            ])
            return try ComponentTypeDecoder.decodeComponentTypeWorlds(from: coreModule)[0]
        }

        /// Without world2, wasm-tools fails: "module requires import interface test:world2/math".
        @Test
        func secondaryWorldImport() throws {
            let world1 = try makeWorld(
                """
                package test:world1;
                interface greet { get-value: func() -> s32; }
                world runner { import greet; export run: func(); }
                """, worldName: "runner")

            let world2 = try makeWorld(
                """
                package test:world2;
                interface math { add: func(a: s32, b: s32) -> s32; }
                world helper { import math; }
                """, worldName: "helper")

            let (imports, exports) = ComponentTypeDecoder.collectWorldMetadata([world1, world2])
            #expect(imports.count == 2)
            #expect(imports.contains("test:world1/greet"))
            #expect(imports.contains("test:world2/math"))
            #expect(exports.count == 1)
            #expect(exports[0] == "run")
        }

        @Test
        func threeWorldImports() throws {
            let world1 = try makeWorld(
                """
                package test:world1;
                interface a { x: func() -> s32; }
                world runner { import a; export run: func(); }
                """, worldName: "runner")

            let world2 = try makeWorld(
                """
                package test:world2;
                interface b { y: func(v: s32) -> s32; }
                world helper { import b; }
                """, worldName: "helper")

            let world3 = try makeWorld(
                """
                package test:world3;
                interface c { z: func(v: s32); }
                world logging { import c; }
                """, worldName: "logging")

            let (imports, exports) = ComponentTypeDecoder.collectWorldMetadata([world1, world2, world3])
            #expect(imports.count == 3)
            #expect(imports.contains("test:world1/a"))
            #expect(imports.contains("test:world2/b"))
            #expect(imports.contains("test:world3/c"))
            #expect(exports.count == 1)
            #expect(exports[0] == "run")
        }

        @Test
        func duplicateImport() throws {
            let world1 = try makeWorld(
                """
                package test:shared;
                interface iface { value: func() -> s32; }
                world runner { import iface; export run: func(); }
                """, worldName: "runner")

            let world2 = try makeWorld(
                """
                package test:shared;
                interface iface { value: func() -> s32; }
                world helper { import iface; }
                """, worldName: "helper")

            let (imports, _) = ComponentTypeDecoder.collectWorldMetadata([world1, world2])
            #expect(imports.count == 1)
            #expect(imports[0] == "test:shared/iface")
        }

        @Test
        func duplicateExport() throws {
            let world1 = try makeWorld(
                """
                package test:w1;
                world runner { export run: func(); }
                """, worldName: "runner")

            let world2 = try makeWorld(
                """
                package test:w2;
                world also-runner { export run: func(); }
                """, worldName: "also-runner")

            let (_, exports) = ComponentTypeDecoder.collectWorldMetadata([world1, world2])
            #expect(exports.count == 1)
            #expect(exports[0] == "run")
        }

        @Test
        func exportsFromMultipleWorlds() throws {
            let world1 = try makeWorld(
                """
                package test:w1;
                world runner { export run: func(); }
                """, worldName: "runner")

            let world2 = try makeWorld(
                """
                package test:w2;
                world initter { export init-fn: func(); }
                """, worldName: "initter")

            let (_, exports) = ComponentTypeDecoder.collectWorldMetadata([world1, world2])
            #expect(exports.count == 2)
            #expect(exports.contains("run"))
            #expect(exports.contains("init-fn"))
        }

        @Test
        func singleWorld() throws {
            let world = try makeWorld(
                """
                package test:single;
                interface svc { call: func() -> s32; }
                world w { import svc; export run: func(); }
                """, worldName: "w")

            let (imports, exports) = ComponentTypeDecoder.collectWorldMetadata([world])
            #expect(imports == ["test:single/svc"])
            #expect(exports == ["run"])
        }

        @Test
        func importOrder() throws {
            let world1 = try makeWorld(
                """
                package test:w1;
                interface a { x: func() -> s32; }
                interface b { y: func() -> s32; }
                world w { import a; import b; }
                """, worldName: "w")

            let world2 = try makeWorld(
                """
                package test:w2;
                interface c { z: func() -> s32; }
                world w { import c; }
                """, worldName: "w")

            let (imports, _) = ComponentTypeDecoder.collectWorldMetadata([world1, world2])
            #expect(imports.count == 3)
            #expect(imports[0] == "test:w1/a")
            #expect(imports[1] == "test:w1/b")
            #expect(imports[2] == "test:w2/c")
        }

        @Test
        func noWorlds() throws {
            let (imports, exports) = ComponentTypeDecoder.collectWorldMetadata([])
            #expect(imports.isEmpty)
            #expect(exports.isEmpty)
        }
    }
#endif
