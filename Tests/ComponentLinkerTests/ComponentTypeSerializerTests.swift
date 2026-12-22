#if ComponentModel
    import ComponentLinker
    import ComponentModel
    import Testing
    import WAT
    import WasmParser
    import WasmTools
    import WIT

    @Suite
    struct ComponentTypeSerializerTests {

        // MARK: - Helpers

        /// Encode a world and return the raw bytes.
        private func encode(
            _ witSource: String,
            worldName: String,
            encodingVersion: UInt32 = 4
        ) throws -> [UInt8] {
            let ctx = try buildContext(witSource)
            return try ComponentTypeSerializer.encodeComponentType(
                context: ctx, worldName: worldName, encodingVersion: encodingVersion
            )
        }

        /// Parse serializer output through ComponentParser, returning all payloads.
        private func parseOutput(_ bytes: [UInt8]) throws -> [ComponentParsingPayload] {
            var parser = ComponentParser(bytes: bytes)
            var payloads: [ComponentParsingPayload] = []
            while let payload = try parser.parseNext() {
                payloads.append(payload)
            }
            return payloads
        }

        /// Extract the type section's [ComponentTypeDef] from parsed payloads.
        private func typeSection(from payloads: [ComponentParsingPayload]) -> [ComponentTypeDef]? {
            for payload in payloads {
                if case .typeSection(let types) = payload {
                    return types
                }
            }
            return nil
        }

        /// Extract the export section's [ComponentExportDef] from parsed payloads.
        private func exportSection(from payloads: [ComponentParsingPayload]) -> [ComponentExportDef]? {
            for payload in payloads {
                if case .exportSection(let exports) = payload {
                    return exports
                }
            }
            return nil
        }

        /// Extract custom sections from parsed payloads.
        private func customSections(from payloads: [ComponentParsingPayload]) -> [CustomSection] {
            payloads.compactMap {
                if case .customSection(let cs) = $0 { return cs }
                return nil
            }
        }

        /// Navigate to the inner componenttype declarations (the world's body).
        private func innerWorldDecls(from payloads: [ComponentParsingPayload]) throws -> [ComponentOrInstanceDecl] {
            let types = try #require(typeSection(from: payloads))
            #expect(types.count >= 1)

            for typeList in payloads.compactMap({ p -> [ComponentTypeDef]? in
                if case .typeSection(let ts) = p { return ts }
                return nil
            }) {
                for typeDef in typeList {
                    guard case .component(let outerDecl) = typeDef else { continue }
                    for decl in outerDecl.declarations {
                        if case .instanceDecl(.type(.component(let innerDecl))) = decl {
                            return innerDecl.declarations
                        }
                    }
                }
            }
            return []
        }

        /// Extract instance decls from ComponentOrInstanceDecl array.
        private func instanceDecls(_ decls: [ComponentOrInstanceDecl]) -> [InstanceDecl] {
            decls.compactMap {
                if case .instanceDecl(let d) = $0 { return d }
                return nil
            }
        }

        /// Extract import decls from ComponentOrInstanceDecl array.
        private func importDecls(_ decls: [ComponentOrInstanceDecl]) -> [ComponentImportDecl] {
            decls.compactMap {
                if case .importDecl(let d) = $0 { return d }
                return nil
            }
        }

        // MARK: - Basic structure tests

        @Test func emptyWorldStructure() throws {
            let bytes = try encode(
                """
                package test:pkg;
                world empty {}
                """, worldName: "empty")

            let payloads = try parseOutput(bytes)

            // Should have header, custom section, type section, export section
            #expect(payloads.count == 4)

            // Custom section: wit-component-encoding with default version 4
            let customs = customSections(from: payloads)
            #expect(customs.count == 1)
            #expect(customs[0].name == "wit-component-encoding")
            #expect(customs[0].bytes.first == 4)

            // Export section: world name with type sort at index 0
            let exports = try #require(exportSection(from: payloads))
            #expect(exports.count == 1)
            #expect(exports[0].name == "empty")
            if case .type = exports[0].sort {
            } else {
                Issue.record("Expected type sort, got \(exports[0].sort)")
            }
            #expect(exports[0].index == 0)

            // Type section: 1 outer componenttype with 2 declarations
            let types = try #require(typeSection(from: payloads))
            #expect(types.count == 1)
            guard case .component(let outerDecl) = types[0] else {
                Issue.record("Expected componenttype")
                return
            }
            #expect(outerDecl.declarations.count == 2)

            // Inner componenttype should have 0 declarations
            let decls = try innerWorldDecls(from: payloads)
            #expect(decls.isEmpty)

            // Custom encoding version: verify non-default version
            let v5Bytes = try encode(
                """
                package test:pkg;
                world empty {}
                """, worldName: "empty", encodingVersion: 5)
            let v5Payloads = try parseOutput(v5Bytes)
            let v5Customs = customSections(from: v5Payloads)
            #expect(v5Customs[0].name == "wit-component-encoding")
            #expect(v5Customs[0].bytes.first == 5)
        }

        @Test func encodingFailedEquality() throws {
            let error = ComponentTypeSerializer.Error.encodingFailed(WatParserError("a", location: nil))
            #expect(error == .encodingFailed(WatParserError("a", location: nil)))
            #expect(error != .encodingFailed(WatParserError("b", location: nil)))
            let located = try #require(throws: WatParserError.self) { try parseWAT("(module") }
            #expect(located.location != nil)
            #expect(ComponentTypeSerializer.Error.encodingFailed(located) != .encodingFailed(WatParserError(located.message, location: nil)))
        }

        @Test func worldNotFoundError() throws {
            let ctx = try buildContext(
                """
                package test:pkg;
                world my-world {}
                """)
            #expect(throws: ComponentTypeSerializer.Error.worldNotFound(name: "nonexistent", reason: .diagnostic(.cannotFindWorld(of: "nonexistent", textRange: nil)))) {
                try ComponentTypeSerializer.encodeComponentType(context: ctx, worldName: "nonexistent")
            }
        }

        @Test func missingImport() throws {
            let ctx = try buildContext(
                """
                package foo:bar;
                world w { import missing; }
                """)
            #expect(throws: ComponentTypeSerializer.Error.lookupFailed(.diagnostic(.cannotFindInterface(of: "missing", textRange: nil)))) {
                try ComponentTypeSerializer.encodeComponentType(context: ctx, worldName: "w")
            }
        }

        @Test func missingIncludePackage() throws {
            let ctx = try buildContext(
                """
                package foo:bar;
                world w { include wasi:io/imports@0.2.10; }
                """)
            #expect {
                try ComponentTypeSerializer.encodeComponentType(context: ctx, worldName: "w")
            } throws: { error in
                guard case ComponentTypeSerializer.Error.lookupFailed(.diagnostic(let diagnostic)) = error else { return false }
                return diagnostic.message == "No such package 'wasi:io@0.2.10'"
            }
        }

        @Test func missingIncludedWorld() throws {
            let ctx = try buildContext(
                """
                package foo:bar;
                world w { include missing; }
                """)
            #expect(throws: ComponentTypeSerializer.Error.lookupFailed(.diagnostic(.cannotFindWorld(of: "missing", textRange: nil)))) {
                try ComponentTypeSerializer.encodeComponentType(context: ctx, worldName: "w")
            }
        }

        @Test func undefinedUsedName() throws {
            let ctx = try buildContext(
                """
                package foo:bar;
                interface a { type x = u32; }
                interface b { use a.{t}; }
                world w { import b; }
                """)
            #expect(throws: ComponentTypeSerializer.Error.lookupFailed(.diagnostic(.cannotFindType(of: "t", textRange: nil)))) {
                try ComponentTypeSerializer.encodeComponentType(context: ctx, worldName: "w")
            }
        }

        @Test func useCycle() throws {
            let ctx = try buildContext(
                """
                package foo:bar;
                interface a { use b.{t}; }
                interface b { use a.{t}; }
                world w { import a; }
                """)
            #expect {
                try ComponentTypeSerializer.encodeComponentType(context: ctx, worldName: "w")
            } throws: { error in
                guard case ComponentTypeSerializer.Error.lookupFailed(.cycle(let requests)) = error else { return false }
                return requests.contains { $0.contains("TypeNameLookupRequest") }
            }
        }

        @Test func exportMissingUseSource() throws {
            let ctx = try buildContext(
                """
                package foo:bar;
                interface b { type t = u32; use missing.{t}; f: func() -> t; }
                world w { export b; }
                """)
            #expect(throws: ComponentTypeSerializer.Error.lookupFailed(.diagnostic(.cannotFindInterface(of: "missing", textRange: nil)))) {
                try ComponentTypeSerializer.encodeComponentType(context: ctx, worldName: "w")
            }
        }

        @Test func twoMissingInterfaces() throws {
            let ctx = try buildContext(
                """
                package foo:bar;
                interface b { use gone.{t}; }
                world w { import missing; import b; }
                """)
            #expect(throws: ComponentTypeSerializer.Error.lookupFailed(.diagnostic(.cannotFindInterface(of: "missing", textRange: nil)))) {
                try ComponentTypeSerializer.encodeComponentType(context: ctx, worldName: "w")
            }
        }

        // MARK: - Function export tests

        @Test func worldWithExportedFunction() throws {
            let bytes = try encode(
                """
                package test:pkg;
                world my-world {
                    export do-stuff: func(name: string) -> string;
                }
                """, worldName: "my-world")

            let payloads = try parseOutput(bytes)
            let decls = try innerWorldDecls(from: payloads)

            // 2 decls: functype + export
            #expect(decls.count == 2)

            // Decl 0: type -> functype
            let iDecls = instanceDecls(decls)
            let typeDecls = iDecls.compactMap { d -> ComponentFuncType? in
                if case .type(.function(let ft)) = d { return ft }
                return nil
            }
            #expect(typeDecls.count == 1)
            let ft = typeDecls[0]
            #expect(ft.params.count == 1)
            #expect(ft.params[0].name == "name")
            #expect(ft.params[0].type == .primitive(.string))
            #expect(ft.result == .primitive(.string))

            // Decl 1: export -> "do-stuff" -> function(0)
            let exportDecls = iDecls.compactMap { d -> ComponentExportDecl? in
                if case .exportDecl(let e) = d { return e }
                return nil
            }
            #expect(exportDecls.count == 1)
            #expect(exportDecls[0].name == "do-stuff")
            if case .function(let typeIdx) = exportDecls[0].externDesc {
                #expect(typeIdx == 0)
            } else {
                Issue.record("Expected function extern desc")
            }
        }

        @Test func worldWithImportedFunction() throws {
            let bytes = try encode(
                """
                package test:pkg;
                world my-world {
                    import greet: func(name: string) -> string;
                }
                """, worldName: "my-world")

            let payloads = try parseOutput(bytes)
            let decls = try innerWorldDecls(from: payloads)

            // 2 decls: functype + import
            #expect(decls.count == 2)

            // Should have an import decl
            let imports = importDecls(decls)
            #expect(imports.count == 1)
            #expect(imports[0].name == "greet")
            if case .function(let typeIdx) = imports[0].externDesc {
                #expect(typeIdx == 0)
            } else {
                Issue.record("Expected function extern desc")
            }
        }

        @Test func worldWithVoidFunction() throws {
            let bytes = try encode(
                """
                package test:pkg;
                world my-world {
                    export noop: func();
                }
                """, worldName: "my-world")

            let payloads = try parseOutput(bytes)
            let decls = try innerWorldDecls(from: payloads)

            let iDecls = instanceDecls(decls)
            let funcTypes = iDecls.compactMap { d -> ComponentFuncType? in
                if case .type(.function(let ft)) = d { return ft }
                return nil
            }
            #expect(funcTypes.count == 1)
            #expect(funcTypes[0].params.isEmpty)
            #expect(funcTypes[0].result == nil, "void function should have nil result")
        }

        // MARK: - Interface import/export tests

        @Test func worldWithInlineInterface() throws {
            let ctx = try buildContext(
                """
                package test:pkg;
                world my-world {
                    export my-iface: interface {
                        do-stuff: func(x: u32) -> u32;
                    }
                }
                """)
            let enriched = try ComponentTypeSerializer.injectComponentTypeSection(
                coreModule: buildCoreModule(customSections: []),
                context: ctx, worldName: "my-world"
            )
            let decoded = try ComponentTypeDecoder.decodeComponentTypeWorlds(from: enriched)
            #expect(decoded.count == 1)
            #expect(decoded[0].name == "test:pkg/my-world")
            #expect(decoded[0].exportNames.contains("my-iface"))
        }

        @Test func streamFutureWorld() throws {
            let ctx = try buildContext(
                """
                package test:streams;
                interface api {
                    sink: func(data: stream<u8>) -> future<u32>;
                    tick: func() -> future;
                    bulk: func(xs: stream<list<u8>>);
                }
                world w { import api; export run: func(); }
                """)
            let enriched = try ComponentTypeSerializer.injectComponentTypeSection(
                coreModule: buildCoreModule(customSections: []),
                context: ctx, worldName: "w"
            )
            let decoded = try ComponentTypeDecoder.decodeComponentTypeWorlds(from: enriched)
            #expect(decoded.count == 1)
            #expect(decoded[0].name == "test:streams/w")
            #expect(decoded[0].importNames.contains("test:streams/api"))
            #expect(decoded[0].exportNames.contains("run"))
        }

        @Test func worldWithNamedInterfaceImport() throws {
            let bytes = try encode(
                """
                package test:pkg;
                interface my-iface {
                    do-stuff: func(x: u32) -> string;
                }
                world my-world {
                    import my-iface;
                }
                """, worldName: "my-world")

            let payloads = try parseOutput(bytes)
            let decls = try innerWorldDecls(from: payloads)

            // Should have import with FQ name
            let imports = importDecls(decls)
            #expect(imports.count == 1)
            #expect(imports[0].name == "test:pkg/my-iface")
            if case .instance(let typeIdx) = imports[0].externDesc {
                #expect(typeIdx == 0)
            } else {
                Issue.record("Expected instance extern desc, got \(imports[0].externDesc)")
            }
        }

        @Test func worldWithNamedInterfaceExport() throws {
            let bytes = try encode(
                """
                package test:pkg;
                interface my-iface {
                    do-stuff: func(x: u32) -> string;
                }
                world my-world {
                    export my-iface;
                }
                """, worldName: "my-world")

            let payloads = try parseOutput(bytes)
            let decls = try innerWorldDecls(from: payloads)

            let iDecls = instanceDecls(decls)
            let exports = iDecls.compactMap { d -> ComponentExportDecl? in
                if case .exportDecl(let e) = d { return e }
                return nil
            }
            #expect(exports.count == 1)
            #expect(exports[0].name == "test:pkg/my-iface")
            if case .instance(let typeIdx) = exports[0].externDesc {
                #expect(typeIdx == 0)
            } else {
                Issue.record("Expected instance extern desc, got \(exports[0].externDesc)")
            }
        }

        // MARK: - Composite type tests

        @Test func interfaceWithRecordType() throws {
            let bytes = try encode(
                """
                package test:pkg;
                world my-world {
                    export my-iface: interface {
                        record point {
                            x: s32,
                            y: s32,
                        }
                        get-origin: func() -> point;
                    }
                }
                """, worldName: "my-world")

            let payloads = try parseOutput(bytes)
            let decls = try innerWorldDecls(from: payloads)
            let iDecls = instanceDecls(decls)

            // Find instancetype
            var instanceTypes: [InstanceTypeDecl] = []
            for d in iDecls {
                if case .type(.instance(let it)) = d { instanceTypes.append(it) }
            }
            let it = try #require(instanceTypes.first)

            // Find record type def
            var records: [ComponentDefValType] = []
            for d in it.declarations {
                if case .type(.definedValue(let vt)) = d {
                    if case .record = vt { records.append(vt) }
                }
            }
            #expect(records.count == 1)
            guard case .record(let fields) = records[0] else {
                Issue.record("Expected record")
                return
            }
            #expect(fields.count == 2)
            #expect(fields[0].name == "x")
            #expect(fields[1].name == "y")
            #expect(fields[0].type == .primitive(.s32))
            #expect(fields[1].type == .primitive(.s32))
        }

        @Test func interfaceWithEnumType() throws {
            let bytes = try encode(
                """
                package test:pkg;
                world my-world {
                    export my-iface: interface {
                        enum color {
                            red,
                            green,
                            blue,
                        }
                        get-color: func() -> color;
                    }
                }
                """, worldName: "my-world")

            let payloads = try parseOutput(bytes)
            let decls = try innerWorldDecls(from: payloads)
            let iDecls = instanceDecls(decls)

            var instanceTypes: [InstanceTypeDecl] = []
            for d in iDecls {
                if case .type(.instance(let it)) = d { instanceTypes.append(it) }
            }
            let it = try #require(instanceTypes.first)

            // Find enum type def
            for d in it.declarations {
                if case .type(.definedValue(let vt)) = d {
                    if case .enum(let labels) = vt {
                        #expect(labels == ["red", "green", "blue"])
                        return
                    }
                }
            }
            Issue.record("No enum type def found in instance declarations")
        }

        @Test func interfaceWithFlagsType() throws {
            let bytes = try encode(
                """
                package test:pkg;
                world my-world {
                    export my-iface: interface {
                        flags permissions {
                            read,
                            write,
                            execute,
                        }
                        check-perms: func() -> permissions;
                    }
                }
                """, worldName: "my-world")

            let payloads = try parseOutput(bytes)
            let decls = try innerWorldDecls(from: payloads)
            let iDecls = instanceDecls(decls)

            var instanceTypes: [InstanceTypeDecl] = []
            for d in iDecls {
                if case .type(.instance(let it)) = d { instanceTypes.append(it) }
            }
            let it = try #require(instanceTypes.first)

            for d in it.declarations {
                if case .type(.definedValue(let vt)) = d {
                    if case .flags(let labels) = vt {
                        #expect(labels == ["read", "write", "execute"])
                        return
                    }
                }
            }
            Issue.record("No flags type def found in instance declarations")
        }

        @Test func interfaceWithVariantType() throws {
            let bytes = try encode(
                """
                package test:pkg;
                world my-world {
                    export my-iface: interface {
                        variant filter {
                            all,
                            none,
                            some(string),
                        }
                        apply-filter: func(f: filter) -> string;
                    }
                }
                """, worldName: "my-world")

            let payloads = try parseOutput(bytes)
            let decls = try innerWorldDecls(from: payloads)
            let iDecls = instanceDecls(decls)

            var instanceTypes: [InstanceTypeDecl] = []
            for d in iDecls {
                if case .type(.instance(let it)) = d { instanceTypes.append(it) }
            }
            let it = try #require(instanceTypes.first)

            for d in it.declarations {
                if case .type(.definedValue(let vt)) = d {
                    if case .variant(let cases) = vt {
                        #expect(cases.count == 3)
                        #expect(cases[0].name == "all")
                        #expect(cases[0].type == nil)
                        #expect(cases[1].name == "none")
                        #expect(cases[1].type == nil)
                        #expect(cases[2].name == "some")
                        #expect(cases[2].type != nil, "some should have a payload type")
                        return
                    }
                }
            }
            Issue.record("No variant type def found in instance declarations")
        }

        // MARK: - Inline composite valtype tests (byte-level)
        //
        // The parser's parseValType in functype params only handles primitives and
        // type indices, not inline composite types. These tests verify the serializer
        // produces the correct bytes for inline composites using targeted byte checks.

        @Test func functionWithListParam() throws {
            let bytes = try encode(
                """
                package test:pkg;
                world my-world {
                    export sum: func(values: list<u32>) -> u32;
                }
                """, worldName: "my-world")

            // Verify the functype contains: list opcode (0x70) followed by u32 opcode (0x79)
            let listU32Sequence: [UInt8] = [0x70, 0x79]
            #expect(
                containsSubsequence(bytes, listU32Sequence),
                "Should contain list<u32> encoding (0x70, 0x79)")
        }

        @Test func functionWithOptionParam() throws {
            let bytes = try encode(
                """
                package test:pkg;
                world my-world {
                    export maybe-greet: func(name: option<string>) -> string;
                }
                """, worldName: "my-world")

            // option opcode (0x6B) followed by string opcode (0x73)
            let optionStringSequence: [UInt8] = [0x6B, 0x73]
            #expect(
                containsSubsequence(bytes, optionStringSequence),
                "Should contain option<string> encoding (0x6B, 0x73)")
        }

        @Test func functionWithResultParam() throws {
            let bytes = try encode(
                """
                package test:pkg;
                world my-world {
                    export try-parse: func(input: string) -> result<u32, string>;
                }
                """, worldName: "my-world")

            // result opcode (0x6A) + ok present (0x01) + u32 (0x79) + err present (0x01) + string (0x73)
            let resultSequence: [UInt8] = [0x6A, 0x01, 0x79, 0x01, 0x73]
            #expect(
                containsSubsequence(bytes, resultSequence),
                "Should contain result<u32, string> encoding")
        }

        @Test func functionWithTupleParam() throws {
            let bytes = try encode(
                """
                package test:pkg;
                world my-world {
                    export swap: func(pair: tuple<u32, u64>) -> tuple<u64, u32>;
                }
                """, worldName: "my-world")

            // tuple opcode (0x6F) + count(2) + u32(0x79) + u64(0x77)
            let tupleSequence: [UInt8] = [0x6F, 0x02, 0x79, 0x77]
            #expect(
                containsSubsequence(bytes, tupleSequence),
                "Should contain tuple<u32, u64> encoding")
        }

        /// Check if `bytes` contains the given subsequence.
        private func containsSubsequence(_ bytes: [UInt8], _ sub: [UInt8]) -> Bool {
            guard sub.count <= bytes.count else { return false }
            for i in 0...(bytes.count - sub.count) {
                if bytes[i..<(i + sub.count)].elementsEqual(sub) {
                    return true
                }
            }
            return false
        }

        // MARK: - Multiple imports and exports

        @Test func worldWithMultipleExterns() throws {
            let bytes = try encode(
                """
                package test:pkg;
                world my-world {
                    import log: func(msg: string);
                    export greet: func(name: string) -> string;
                    export add: func(a: u32, b: u32) -> u32;
                }
                """, worldName: "my-world")

            let payloads = try parseOutput(bytes)
            let decls = try innerWorldDecls(from: payloads)

            // 6 decls: 3 functions × 2 (type + import/export)
            #expect(decls.count == 6)

            let imports = importDecls(decls)
            #expect(imports.count == 1)
            #expect(imports[0].name == "log")

            let iDecls = instanceDecls(decls)
            let exports = iDecls.compactMap { d -> ComponentExportDecl? in
                if case .exportDecl(let e) = d { return e }
                return nil
            }
            #expect(exports.count == 2)
            #expect(exports[0].name == "greet")
            #expect(exports[1].name == "add")
        }

        // MARK: - Fully-qualified name tests

        @Test func outerComponentTypeExportsFullyQualifiedName() throws {
            let bytes = try encode(
                """
                package myns:mypkg;
                world my-world {
                    export greet: func(name: string) -> string;
                }
                """, worldName: "my-world")

            let payloads = try parseOutput(bytes)
            let types = try #require(typeSection(from: payloads))
            guard case .component(let outerDecl) = types[0] else {
                Issue.record("Expected outer componenttype")
                return
            }

            // Decl 1 should be export with FQ name
            #expect(outerDecl.declarations.count == 2)
            guard case .instanceDecl(.exportDecl(let exportDecl)) = outerDecl.declarations[1] else {
                Issue.record("Expected export decl in outer[1], got \(outerDecl.declarations[1])")
                return
            }
            #expect(exportDecl.name == "myns:mypkg/my-world")
            if case .component(let typeIdx) = exportDecl.externDesc {
                #expect(typeIdx == 0)
            } else {
                Issue.record("Expected component extern desc, got \(exportDecl.externDesc)")
            }
        }

        // MARK: - All primitive types

        @Test func allPrimitiveTypes() throws {
            let bytes = try encode(
                """
                package test:pkg;
                world my-world {
                    export test-bool: func(v: bool) -> bool;
                    export test-u8: func(v: u8) -> u8;
                    export test-u16: func(v: u16) -> u16;
                    export test-u32: func(v: u32) -> u32;
                    export test-u64: func(v: u64) -> u64;
                    export test-s8: func(v: s8) -> s8;
                    export test-s16: func(v: s16) -> s16;
                    export test-s32: func(v: s32) -> s32;
                    export test-s64: func(v: s64) -> s64;
                    export test-f32: func(v: f32) -> f32;
                    export test-f64: func(v: f64) -> f64;
                    export test-char: func(v: char) -> char;
                    export test-string: func(v: string) -> string;
                }
                """, worldName: "my-world")

            let payloads = try parseOutput(bytes)
            let decls = try innerWorldDecls(from: payloads)

            // Extract all functypes
            let iDecls = instanceDecls(decls)
            let funcTypes = iDecls.compactMap { d -> ComponentFuncType? in
                if case .type(.function(let ft)) = d { return ft }
                return nil
            }
            #expect(funcTypes.count == 13)

            // Each function has 1 param and 1 result, both the same primitive type
            let expectedTypes: [ComponentDefValType] = [
                .primitive(.bool), .primitive(.u8), .primitive(.u16), .primitive(.u32), .primitive(.u64),
                .primitive(.s8), .primitive(.s16), .primitive(.s32), .primitive(.s64),
                .primitive(.float32), .primitive(.float64), .primitive(.char), .primitive(.string),
            ]
            for (i, expected) in expectedTypes.enumerated() {
                #expect(funcTypes[i].params.count == 1)
                #expect(funcTypes[i].params[0].name == "v")
                #expect(
                    funcTypes[i].params[0].type == expected,
                    "Function \(i) param type should be \(expected), got \(funcTypes[i].params[0].type)")
                #expect(
                    funcTypes[i].result == expected,
                    "Function \(i) result should be \(expected), got \(String(describing: funcTypes[i].result))")
            }
        }

        // MARK: - Named type reference within interface

        @Test func interfaceTypeReferenceInFunction() throws {
            let ctx = try buildContext(
                """
                package test:pkg;
                world my-world {
                    export my-iface: interface {
                        record point {
                            x: s32,
                            y: s32,
                        }
                        record line {
                            start: point,
                            end: point,
                        }
                        get-line: func() -> line;
                    }
                }
                """)
            let enriched = try ComponentTypeSerializer.injectComponentTypeSection(
                coreModule: buildCoreModule(customSections: []),
                context: ctx, worldName: "my-world"
            )
            let decoded = try ComponentTypeDecoder.decodeComponentTypeWorlds(from: enriched)
            #expect(decoded.count == 1)
            #expect(decoded[0].exportNames.contains("my-iface"))
        }

        // MARK: - Use, include and resource tests

        @Test func useInInterface() throws {
            let ctx = try buildContext(
                """
                package test:pkg;
                interface types {
                    type my-id = u32;
                }
                interface consumer {
                    use types.{my-id};
                    get-id: func() -> my-id;
                }
                world my-world {
                    import types;
                    import consumer;
                    export run: func();
                }
                """)
            let enriched = try ComponentTypeSerializer.injectComponentTypeSection(
                coreModule: buildCoreModule(customSections: []),
                context: ctx, worldName: "my-world"
            )
            let decoded = try ComponentTypeDecoder.decodeComponentTypeWorlds(from: enriched)
            #expect(decoded.count == 1)
            #expect(decoded[0].importNames == ["test:pkg/types", "test:pkg/consumer"])
            #expect(decoded[0].exportNames == ["run"])
        }

        @Test func useInWorld() throws {
            let ctx = try buildContext(
                """
                package test:pkg;
                interface types {
                    type my-id = u32;
                }
                world my-world {
                    use types.{my-id};
                }
                """)
            let lines = try worldDeclarationLines(ctx, world: "my-world")
            #expect(
                lines == [
                    "type instance",
                    "import test:pkg/types instance type 0",
                    "alias export 0 my-id",
                    "import my-id type eq 1",
                ])
        }

        @Test func renamedWorldUse() throws {
            let ctx = try buildContext(
                """
                package test:pkg;
                interface types {
                    type my-id = u32;
                }
                world my-world {
                    use types.{my-id as id2};
                }
                """)
            let lines = try worldDeclarationLines(ctx, world: "my-world")
            #expect(
                lines == [
                    "type instance",
                    "import test:pkg/types instance type 0",
                    "alias export 0 my-id",
                    "import id2 type eq 1",
                ])
        }

        @Test func worldUseInFunction() throws {
            let ctx = try buildContext(
                """
                package test:pkg;
                interface types {
                    type my-id = u32;
                }
                world my-world {
                    import types;
                    use types.{my-id};
                    export f: func(x: my-id);
                }
                """)
            let lines = try worldDeclarationLines(ctx, world: "my-world")
            #expect(
                lines == [
                    "type instance",
                    "import test:pkg/types instance type 0",
                    "alias export 0 my-id",
                    "import my-id type eq 1",
                    "type func(x: 2)",
                    "export f func type 3",
                ])
        }

        @Test func worldUseInAlias() throws {
            let ctx = try buildContext(
                """
                package test:pkg;
                interface types {
                    type my-id = u32;
                }
                interface other {
                    g: func();
                }
                world my-world {
                    import other;
                    use types.{my-id};
                    type local = list<my-id>;
                    export f: func() -> local;
                }
                """)
            let lines = try worldDeclarationLines(ctx, world: "my-world")
            #expect(
                lines == [
                    "type instance",
                    "import test:pkg/other instance type 0",
                    "type instance",
                    "import test:pkg/types instance type 1",
                    "alias export 1 my-id",
                    "import my-id type eq 2",
                    "type list 3",
                    "import local type eq 4",
                    "type func() -> 5",
                    "export f func type 6",
                ])
        }

        @Test func multipleWorldUses() throws {
            let ctx = try buildContext(
                """
                package test:pkg;
                interface types {
                    resource r;
                    type a = u8;
                    type b = u16;
                }
                world my-world {
                    use types.{r, a};
                    use types.{b};
                    export f: func(x: borrow<r>, y: a, z: b);
                }
                """)
            let lines = try worldDeclarationLines(ctx, world: "my-world")
            #expect(
                lines == [
                    "type instance",
                    "import test:pkg/types instance type 0",
                    "alias export 0 r",
                    "import r type eq 1",
                    "alias export 0 a",
                    "import a type eq 3",
                    "alias export 0 b",
                    "import b type eq 5",
                    "type borrow 2",
                    "type func(x: 7, y: 4, z: 6)",
                    "export f func type 8",
                ])
        }

        @Test func worldUseResource() throws {
            let ctx = try buildContext(
                """
                package test:pkg;
                interface types {
                    resource r;
                }
                world my-world {
                    use types.{r};
                    export f: func(x: borrow<r>) -> r;
                }
                """)
            let lines = try worldDeclarationLines(ctx, world: "my-world")
            #expect(
                lines == [
                    "type instance",
                    "import test:pkg/types instance type 0",
                    "alias export 0 r",
                    "import r type eq 1",
                    "type borrow 2",
                    "type own 2",
                    "type func(x: 3) -> 4",
                    "export f func type 5",
                ])
        }

        @Test func worldTypeComposites() throws {
            let source = """
                package test:pkg;
                interface types { resource r; }
                world my-world {
                    use types.{r};
                    type x = list<r>;
                    type y = list<tuple<u8, u8>>;
                    type z = option<r>;
                    export f: func(a: x, b: y, c: z);
                    export g: func(a: list<r>, b: option<r>);
                }
                """
            let lines = try worldDeclarationLines(buildContext(source), world: "my-world")
            #expect(
                lines == [
                    "type instance",
                    "import test:pkg/types instance type 0",
                    "alias export 0 r",
                    "import r type eq 1",
                    "type own 2",
                    "type list 3",
                    "import x type eq 4",
                    "type tuple u8 u8",
                    "type list 6",
                    "import y type eq 7",
                    "type option 3",
                    "import z type eq 9",
                    "type func(a: 5, b: 8, c: 10)",
                    "export f func type 11",
                    "type list 3",
                    "type option 3",
                    "type func(a: 12, b: 13)",
                    "export g func type 14",
                ])
            let payload = try ComponentTypeSerializer.encodeComponentType(
                context: buildContext(source), worldName: "my-world", producersVersion: "0.244.0")
            #expect(payload == (try referencePayload(source)))
            let result = try runWasmTools(
                args: ["validate", "--features", "all", "/payload.wasm"],
                inputFiles: [WasmToolsInputFile(guestPath: "/payload.wasm", content: payload)])
            #expect(result.exitCode == 0, Comment(rawValue: result.stderrString))
        }

        @Test func duplicateUseAndType() throws {
            let ctx = try buildContext(
                """
                package test:pkg;
                interface types {
                    type a = u8;
                }
                world my-world {
                    use types.{a};
                    type a = u16;
                }
                """)
            #expect(throws: ComponentTypeSerializer.Error.invalidWIT("name 'a' is defined more than once")) {
                try worldDeclarationLines(ctx, world: "my-world")
            }
        }

        @Test func duplicateWorldUse() throws {
            let ctx = try buildContext(
                """
                package test:pkg;
                interface types {
                    type a = u8;
                }
                world my-world {
                    use types.{a};
                    use types.{a};
                }
                """)
            #expect(throws: ComponentTypeSerializer.Error.invalidWIT("name 'a' is defined more than once")) {
                try worldDeclarationLines(ctx, world: "my-world")
            }
        }

        @Test func fileAliasWorldUse() throws {
            let ctx = try buildContext(
                """
                package foo:bar;
                use x as y;
                interface x { type t = u8; }
                world my-world { use y.{t}; export f: func() -> t; }
                """)
            let lines = try worldDeclarationLines(ctx, world: "my-world")
            #expect(
                lines == [
                    "type instance",
                    "import foo:bar/x instance type 0",
                    "alias export 0 t",
                    "import t type eq 1",
                    "type func() -> 2",
                    "export f func type 3",
                ])
        }

        @Test func fileAliasWorldImport() throws {
            let ctx = try buildContext(
                """
                package foo:bar;
                use x as y;
                interface x { type t = u8; }
                world my-world { import y; }
                """)
            let lines = try worldDeclarationLines(ctx, world: "my-world")
            #expect(lines == ["type instance", "import foo:bar/x instance type 0"])
        }

        @Test func sharedWorldUseAlias() throws {
            let ctx = try buildContext(
                """
                package test:pkg;
                interface types {
                    type my-id = u32;
                }
                interface other {
                    use types.{my-id};
                    g: func(x: my-id);
                }
                world my-world {
                    use types.{my-id};
                    import other;
                    export f: func(x: my-id);
                }
                """)
            let lines = try worldDeclarationLines(ctx, world: "my-world")
            #expect(
                lines == [
                    "type instance",
                    "import test:pkg/types instance type 0",
                    "alias export 0 my-id",
                    "type instance",
                    "import test:pkg/other instance type 2",
                    "import my-id type eq 1",
                    "type func(x: 3)",
                    "export f func type 4",
                ])
        }

        @Test func includeInWorld() throws {
            let ctx = try buildContext(
                """
                package test:pkg;
                world base {
                    export log: func(msg: string);
                }
                world my-world {
                    include base;
                }
                """)
            let enriched = try ComponentTypeSerializer.injectComponentTypeSection(
                coreModule: buildCoreModule(customSections: []),
                context: ctx, worldName: "my-world"
            )
            let decoded = try ComponentTypeDecoder.decodeComponentTypeWorlds(from: enriched)
            #expect(decoded.count == 1)
            #expect(decoded[0].importNames == [])
            #expect(decoded[0].exportNames == ["log"])
        }

        @Test func resourceType() throws {
            let ctx = try buildContext(
                """
                package test:pkg;
                world my-world {
                    export my-iface: interface {
                        resource blob;
                    }
                }
                """)
            let enriched = try ComponentTypeSerializer.injectComponentTypeSection(
                coreModule: buildCoreModule(customSections: []),
                context: ctx, worldName: "my-world"
            )
            let decoded = try ComponentTypeDecoder.decodeComponentTypeWorlds(from: enriched)
            #expect(decoded.count == 1)
            #expect(decoded[0].exportNames == ["my-iface"])
            let resourceNames = decoded[0].typeDecl.declarations.flatMap { decl -> [String] in
                guard case .instanceDecl(.type(.instance(let instance))) = decl else { return [] }
                return instance.declarations.compactMap {
                    guard case .exportDecl(let export) = $0, case .type(.subResource) = export.externDesc else {
                        return nil
                    }
                    return export.name
                }
            }
            #expect(resourceNames == ["blob"])
        }

        @Test func missingImportPackage() throws {
            let ctx = try buildContext(
                """
                package test:pkg;
                world my-world {
                    import other:stuff/something;
                }
                """)
            #expect {
                try ComponentTypeSerializer.encodeComponentType(context: ctx, worldName: "my-world")
            } throws: { error in
                guard case ComponentTypeSerializer.Error.lookupFailed(.diagnostic(let diagnostic)) = error else { return false }
                return diagnostic.message == "No such package 'other:stuff'"
            }
        }

        // MARK: - Type index correctness

        @Test func typeIndexOrderingInInterface() throws {
            let bytes = try encode(
                """
                package test:pkg;
                world my-world {
                    export my-iface: interface {
                        record point {
                            x: s32,
                            y: s32,
                        }
                        enum color {
                            red,
                            green,
                            blue,
                        }
                        flags perms {
                            read,
                            write,
                        }
                        get-point: func() -> point;
                        get-color: func() -> color;
                    }
                }
                """, worldName: "my-world")

            let payloads = try parseOutput(bytes)
            let decls = try innerWorldDecls(from: payloads)
            let iDecls = instanceDecls(decls)

            var instanceTypes: [InstanceTypeDecl] = []
            for d in iDecls {
                if case .type(.instance(let it)) = d { instanceTypes.append(it) }
            }
            let it = try #require(instanceTypes.first)

            var typeDefsByIndex: [Int: ComponentTypeDef] = [:]
            var exportsByName: [String: ComponentExportDecl] = [:]
            var funcTypesByName: [String: ComponentFuncType] = [:]
            var typeIndex = 0

            for d in it.declarations {
                switch d {
                case .type(let td):
                    typeDefsByIndex[typeIndex] = td
                    typeIndex += 1
                case .exportDecl(let e):
                    exportsByName[e.name] = e
                    // Exports with type bounds also consume a type index
                    if case .type = e.externDesc {
                        typeIndex += 1
                    }
                    if case .function(let funcTypeIdx) = e.externDesc {
                        if let ft = typeDefsByIndex[Int(funcTypeIdx)] {
                            if case .function(let funcType) = ft {
                                funcTypesByName[e.name] = funcType
                            }
                        }
                    }
                default: break
                }
            }

            #expect(exportsByName.count == 5, "Expected 5 exports (point, color, perms, get-point, get-color)")
            #expect(exportsByName["point"] != nil)
            #expect(exportsByName["color"] != nil)
            #expect(exportsByName["perms"] != nil)
            #expect(exportsByName["get-point"] != nil)
            #expect(exportsByName["get-color"] != nil)

            // Verify get-point's return type resolves to a record (point)
            if let ft = funcTypesByName["get-point"],
                case .inlined(.index(_)) = ft.result
            {
                let pointExport = exportsByName["point"]
                if case .type(let bound) = pointExport?.externDesc,
                    case .eq(let eqIdx) = bound
                {
                    if let def = typeDefsByIndex[Int(eqIdx)] {
                        if case .definedValue(.record) = def {
                        } else {
                            Issue.record("Expected record at definition index \(eqIdx), got \(def)")
                        }
                    }
                }
            } else {
                Issue.record("Expected indexed result for get-point")
            }

            // Verify get-color's return type resolves to an enum (color)
            if let ft = funcTypesByName["get-color"],
                case .inlined(.index(_)) = ft.result
            {
                let colorExport = exportsByName["color"]
                if case .type(let bound) = colorExport?.externDesc,
                    case .eq(let eqIdx) = bound
                {
                    if let def = typeDefsByIndex[Int(eqIdx)] {
                        if case .definedValue(.enum) = def {
                        } else {
                            Issue.record("Expected enum at definition index \(eqIdx), got \(def)")
                        }
                    }
                }
            } else {
                Issue.record("Expected indexed result for get-color")
            }
        }

        @Test func worldLevelTypeDefinition() throws {
            let bytes = try encode(
                """
                package test:pkg;
                world my-world {
                    type my-id = u32;
                    export get-id: func() -> my-id;
                }
                """, worldName: "my-world")

            let payloads = try parseOutput(bytes)
            let decls = try innerWorldDecls(from: payloads)

            // World-level `type my-id = u32` becomes:
            //   (type (;0;) u32)
            //   (import "my-id" (type (;1;) (eq 0)))
            //   (type (;2;) (func (result 1)))
            //   (export (;0;) "get-id" (func (type 2)))
            #expect(decls.count == 4)

            if case .instanceDecl(.type(.definedValue(let vt))) = decls[0] {
                #expect(vt == .primitive(.u32), "type my-id = u32 should produce u32 defined value")
            } else {
                Issue.record("Expected defined value type for my-id, got \(decls[0])")
            }

            if case .importDecl(let imp) = decls[1] {
                #expect(imp.name == "my-id")
                if case .type(let bound) = imp.externDesc {
                    if case .eq(let idx) = bound {
                        #expect(idx == 0, "my-id import should reference type index 0")
                    } else {
                        Issue.record("Expected eq bound")
                    }
                } else {
                    Issue.record("Expected type extern desc")
                }
            } else {
                Issue.record("Expected import decl for my-id, got \(decls[1])")
            }
        }

        // MARK: - Structural edge cases

        @Test func emptyInterface() throws {
            let bytes = try encode(
                """
                package test:pkg;
                world my-world {
                    export empty: interface {}
                }
                """, worldName: "my-world")

            let payloads = try parseOutput(bytes)
            let decls = try innerWorldDecls(from: payloads)
            let iDecls = instanceDecls(decls)

            // Find instancetype
            var instanceTypes: [InstanceTypeDecl] = []
            for d in iDecls {
                if case .type(.instance(let it)) = d { instanceTypes.append(it) }
            }
            #expect(instanceTypes.count == 1)
            #expect(instanceTypes[0].declarations.isEmpty, "Empty interface should have 0 declarations")
        }

        @Test func multipleWorldsSelectsCorrect() throws {
            let wit = """
                package test:pkg;
                world alpha {
                    export greet: func() -> string;
                }
                world beta {
                    export count: func() -> u32;
                }
                """

            // Encode alpha
            let alphaBytes = try encode(wit, worldName: "alpha")
            let alphaPayloads = try parseOutput(alphaBytes)
            let alphaExports = try #require(exportSection(from: alphaPayloads))
            #expect(alphaExports[0].name == "alpha")

            let alphaTypes = try #require(typeSection(from: alphaPayloads))
            guard case .component(let alphaOuter) = alphaTypes[0] else {
                Issue.record("Expected componenttype")
                return
            }
            guard case .instanceDecl(.exportDecl(let alphaExportDecl)) = alphaOuter.declarations[1] else {
                Issue.record("Expected export decl")
                return
            }
            #expect(alphaExportDecl.name == "test:pkg/alpha")

            // Encode beta
            let betaBytes = try encode(wit, worldName: "beta")
            let betaPayloads = try parseOutput(betaBytes)
            let betaExports = try #require(exportSection(from: betaPayloads))
            #expect(betaExports[0].name == "beta")

            let betaTypes = try #require(typeSection(from: betaPayloads))
            guard case .component(let betaOuter) = betaTypes[0] else {
                Issue.record("Expected componenttype")
                return
            }
            guard case .instanceDecl(.exportDecl(let betaExportDecl)) = betaOuter.declarations[1] else {
                Issue.record("Expected export decl")
                return
            }
            #expect(betaExportDecl.name == "test:pkg/beta")
        }

        @Test func deeplyNestedCompositeType() throws {
            let bytes = try encode(
                """
                package test:pkg;
                world my-world {
                    export deep: func(v: list<option<result<u32, string>>>);
                }
                """, worldName: "my-world")

            // wasm-tools emits:
            //   type 0: result u32 (error string)
            //   type 1: option (type 0)
            //   type 2: list (type 1)
            //   type 3: func (param "v" (type 2))
            //   export "deep" (func (type 3))

            // result(0x6A) ok-present(0x01) u32(0x79) err-present(0x01) string(0x73)
            let resultSequence: [UInt8] = [0x6A, 0x01, 0x79, 0x01, 0x73]
            #expect(
                containsSubsequence(bytes, resultSequence),
                "Should contain result<u32, string> encoding")

            let payloads = try parseOutput(bytes)
            let decls = try innerWorldDecls(from: payloads)
            let exports = decls.compactMap { decl -> String? in
                if case .instanceDecl(.exportDecl(let exp)) = decl { return exp.name }
                return nil
            }
            #expect(exports.contains("deep"), "Should have an export named 'deep'")
        }

        @Test func functionMultipleParams() throws {
            let ctx = try buildContext(
                """
                package test:pkg;
                world my-world {
                    export multi: func(a: u32, b: string, c: bool) -> u64;
                }
                """)
            let enriched = try ComponentTypeSerializer.injectComponentTypeSection(
                coreModule: buildCoreModule(customSections: []),
                context: ctx, worldName: "my-world"
            )
            let decoded = try ComponentTypeDecoder.decodeComponentTypeWorlds(from: enriched)
            #expect(decoded.count == 1)
            #expect(decoded[0].exportNames.contains("multi"))
        }

        @Test func typeIndexAbove100() throws {
            // 51 records put rec50's export at index 101 (0x65), inside the primitive opcode range [0x64, 0x7F].
            // As an s33 it encodes as [0xE5, 0x00].
            var fields = ""
            for i in 0..<51 {
                fields += "    record rec\(i) { val: u32 }\n"
            }
            let wit = """
                package test:pkg;
                interface big {
                \(fields)
                    do-something: func(input: rec50) -> rec0;
                }
                world my-world {
                    import big;
                }
                """
            let bytes = try encode(wit, worldName: "my-world")
            let payloads = try parseOutput(bytes)

            let worldDecls = try innerWorldDecls(from: payloads)
            #expect(!worldDecls.isEmpty, "world should have declarations")

            var instanceTypeDecl: InstanceTypeDecl?
            for decl in worldDecls {
                if case .instanceDecl(.type(.instance(let itd))) = decl {
                    instanceTypeDecl = itd
                    break
                }
            }
            let instDecl = try #require(instanceTypeDecl, "instance type not found in world declarations")

            // 51 records * (type + export) + func type + func export
            #expect(instDecl.declarations.count == 104)

            let funcTypes = instDecl.declarations.compactMap { decl -> ComponentFuncType? in
                if case .type(.function(let ft)) = decl { return ft }
                return nil
            }
            let ft = try #require(funcTypes.first, "function type not found in instance")
            #expect(ft.params.count == 1)
            #expect(ft.params[0].name == "input")
            // rec50's export index = 2*50 + 1 = 101
            #expect(
                ft.params[0].type == .inlined(.index(ComponentTypeIndex(rawValue: 101))),
                "param type should reference rec50 at index 101, got \(ft.params[0].type)")
            #expect(
                ft.result == .inlined(.index(ComponentTypeIndex(rawValue: 1))),
                "result type should reference rec0 at index 1, got \(String(describing: ft.result))")

            let funcExports = instDecl.declarations.compactMap { decl -> ComponentExportDecl? in
                if case .exportDecl(let e) = decl { return e }
                return nil
            }
            let doSomething = try #require(funcExports.first { $0.name == "do-something" })
            if case .function(let funcTypeIdx) = doSomething.externDesc {
                // after the 102 record type indices
                #expect(funcTypeIdx == 102, "function type index should be 102, got \(funcTypeIdx)")
            } else {
                Issue.record("Expected function extern desc for 'do-something'")
            }
        }

        @Test func ownAndBorrowHandles() throws {
            let ctx = try buildContext(
                """
                package test:res;
                interface api {
                    resource handle;
                    get-handle: func() -> own<handle>;
                    use-handle: func(h: borrow<handle>) -> string;
                    take: func(h: handle);
                }
                world test {
                    import api;
                    export run: func();
                }
                """)
            let enriched = try ComponentTypeSerializer.injectComponentTypeSection(
                coreModule: buildCoreModule(customSections: []),
                context: ctx, worldName: "test"
            )
            let decoded = try ComponentTypeDecoder.decodeComponentTypeWorlds(from: enriched)
            #expect(decoded.count == 1)
            #expect(decoded[0].importNames == ["test:res/api"])
            #expect(decoded[0].exportNames == ["run"])

            var instanceTypes: [InstanceTypeDecl] = []
            for case .type(.instance(let it)) in instanceDecls(decoded[0].typeDecl.declarations) {
                instanceTypes.append(it)
            }
            #expect(instanceTypes.count == 1)
            let api = try #require(instanceTypes.first)

            var apiTypes: [ComponentTypeDef?] = []
            var resourceIndex: Int?
            var funcTypes: [String: ComponentFuncType] = [:]
            for decl in api.declarations {
                switch decl {
                case .type(let td):
                    apiTypes.append(td)
                case .exportDecl(let exp):
                    switch exp.externDesc {
                    case .type(let bound):
                        if case .subResource = bound, exp.name == "handle" { resourceIndex = apiTypes.count }
                        apiTypes.append(nil)
                    case .function(let idx):
                        if apiTypes.indices.contains(Int(idx)), case .function(let ft) = apiTypes[Int(idx)] {
                            funcTypes[exp.name] = ft
                        }
                    default: break
                    }
                default: break
                }
            }
            let resource = try ComponentTypeIndex(rawValue: #require(resourceIndex))

            func definedType(_ type: ComponentDefValType?) -> ComponentDefValType? {
                guard case .inlined(.index(let idx)) = type, apiTypes.indices.contains(Int(idx.rawValue)),
                    case .definedValue(let def) = apiTypes[Int(idx.rawValue)]
                else { return nil }
                return def
            }
            #expect(definedType(funcTypes["get-handle"]?.result) == .own(resource))
            #expect(definedType(funcTypes["use-handle"]?.params.first?.type) == .borrow(resource))
            #expect(definedType(funcTypes["take"]?.params.first?.type) == .own(resource))
        }

        @Test func crossPackageImport() throws {
            let depSource = try SourceFileSyntax.parse(
                """
                package other:lib;
                interface api {
                    greet: func(name: string) -> string;
                }
                """, fileName: "dep.wit")
            let worldSource = try SourceFileSyntax.parse(
                """
                package test:main;
                world test {
                    import other:lib/api;
                    export run: func();
                }
                """, fileName: "main.wit")
            let resolver = PackageResolver()
            _ = try resolver.register(packageSources: [depSource])
            let mainPkg = try resolver.register(packageSources: [worldSource])
            let ctx = SemanticsContext(rootPackage: mainPkg, packageResolver: resolver)

            let enriched = try ComponentTypeSerializer.injectComponentTypeSection(
                coreModule: buildCoreModule(customSections: []),
                context: ctx, worldName: "test"
            )
            let decoded = try ComponentTypeDecoder.decodeComponentTypeWorlds(from: enriched)
            #expect(decoded.count == 1)
            #expect(decoded[0].importNames == ["other:lib/api"])
            #expect(decoded[0].exportNames == ["run"])
        }

        @Test func includedWorldImports() throws {
            let ctx = try buildContext(
                """
                package test:inc;
                interface greeter {
                    greet: func(name: string) -> string;
                }
                world base {
                    import greeter;
                }
                world app {
                    include base;
                    export run: func();
                }
                """)
            let enriched = try ComponentTypeSerializer.injectComponentTypeSection(
                coreModule: buildCoreModule(customSections: []),
                context: ctx, worldName: "app"
            )
            let decoded = try ComponentTypeDecoder.decodeComponentTypeWorlds(from: enriched)
            #expect(decoded.count == 1)
            #expect(decoded[0].name == "test:inc/app")
            #expect(decoded[0].importNames == ["test:inc/greeter"])
            #expect(decoded[0].exportNames == ["run"])
        }

        @Test func crossInterfaceUse() throws {
            let ctx = try buildContext(
                """
                package test:use-test;
                interface types {
                    record point { x: u32, y: u32 }
                }
                interface api {
                    use types.{point};
                    get-point: func() -> point;
                }
                world test {
                    import types;
                    import api;
                    export run: func();
                }
                """)
            let enriched = try ComponentTypeSerializer.injectComponentTypeSection(
                coreModule: buildCoreModule(customSections: []),
                context: ctx, worldName: "test"
            )
            let decoded = try ComponentTypeDecoder.decodeComponentTypeWorlds(from: enriched)
            #expect(decoded.count == 1)
            #expect(Set(decoded[0].importNames) == Set(["test:use-test/types", "test:use-test/api"]))
            #expect(decoded[0].exportNames == ["run"])
        }

        @Test func implicitInterfaceImport() throws {
            let ctx = try buildContext(
                """
                package test:dep;
                interface types {
                    record point { x: u32, y: u32 }
                }
                interface api {
                    use types.{point};
                    get-point: func() -> point;
                }
                world test {
                    import api;
                    export run: func();
                }
                """)
            let enriched = try ComponentTypeSerializer.injectComponentTypeSection(
                coreModule: buildCoreModule(customSections: []),
                context: ctx, worldName: "test"
            )
            let decoded = try ComponentTypeDecoder.decodeComponentTypeWorlds(from: enriched)
            #expect(decoded.count == 1)
            #expect(Set(decoded[0].importNames) == Set(["test:dep/types", "test:dep/api"]))
            #expect(decoded[0].exportNames == ["run"])
        }

        @Test func resourceMethods() throws {
            let ctx = try buildContext(
                """
                package test:methods;
                interface api {
                    resource handle {
                        constructor(value: u32);
                        get: func() -> u32;
                        set: func(value: u32);
                    }
                }
                world test {
                    import api;
                    export run: func();
                }
                """)
            let enriched = try ComponentTypeSerializer.injectComponentTypeSection(
                coreModule: buildCoreModule(customSections: []),
                context: ctx, worldName: "test"
            )
            let decoded = try ComponentTypeDecoder.decodeComponentTypeWorlds(from: enriched)
            #expect(decoded.count == 1)
            #expect(decoded[0].importNames == ["test:methods/api"])

            let ctBytes = try ComponentTypeSerializer.encodeComponentType(
                context: ctx, worldName: "test"
            )
            let encoded = String(decoding: ctBytes, as: UTF8.self)
            #expect(encoded.contains("[constructor]handle"), "Missing constructor export")
            #expect(encoded.contains("[method]handle.get"), "Missing method get export")
            #expect(encoded.contains("[method]handle.set"), "Missing method set export")
        }

        @Test func multiPackageInclude() throws {
            let ioSource = try SourceFileSyntax.parse(
                """
                package dep:io;
                interface error {
                    resource error {
                        to-debug-string: func() -> string;
                    }
                }
                interface poll {
                    resource pollable {
                        ready: func() -> bool;
                    }
                }
                interface streams {
                    use error.{error};
                    use poll.{pollable};
                    variant stream-error {
                        last-operation-failed(error),
                        closed,
                    }
                    resource input-stream {
                        read: func(len: u64) -> result<list<u8>, stream-error>;
                        subscribe: func() -> pollable;
                    }
                    resource output-stream;
                }
                world imports {
                    import error;
                    import poll;
                    import streams;
                }
                """, fileName: "io.wit")
            let clocksSource = try SourceFileSyntax.parse(
                """
                package dep:clocks;
                interface wall-clock {
                    record datetime { seconds: u64, nanoseconds: u32 }
                    now: func() -> datetime;
                }
                interface monotonic-clock {
                    use dep:io/poll.{pollable};
                    type instant = u64;
                    now: func() -> instant;
                    subscribe-instant: func(when: instant) -> pollable;
                }
                world imports {
                    import wall-clock;
                    import monotonic-clock;
                }
                """, fileName: "clocks.wit")
            let fsSource = try SourceFileSyntax.parse(
                """
                package dep:fs;
                interface types {
                    use dep:io/streams.{input-stream};
                    use dep:clocks/wall-clock.{datetime};
                    type filesize = u64;
                    type link-count = u64;
                    enum descriptor-type { unknown, directory, regular-file }
                    flags descriptor-flags { read, write }
                    flags path-flags { symlink-follow }
                    record descriptor-stat {
                        %type: descriptor-type,
                        link-count: link-count,
                        size: filesize,
                        data-access-timestamp: option<datetime>,
                    }
                    enum error-code { access, not-found, exist }
                    resource descriptor {
                        read-via-stream: func(offset: filesize) -> result<input-stream, error-code>;
                        stat: func() -> result<descriptor-stat, error-code>;
                        get-type: func() -> result<descriptor-type, error-code>;
                    }
                    resource directory-entry-stream {
                        read-directory-entry: func() -> result<option<string>, error-code>;
                    }
                }
                interface preopens {
                    use types.{descriptor};
                    get-directories: func() -> list<tuple<descriptor, string>>;
                }
                world imports {
                    import types;
                    import preopens;
                }
                """, fileName: "fs.wit")
            let socketsSource = try SourceFileSyntax.parse(
                """
                package dep:sockets;
                interface network {
                    use dep:io/error.{error};
                    resource network;
                    enum error-code { unknown, access-denied, not-supported }
                    enum ip-address-family { ipv4, ipv6 }
                }
                interface tcp {
                    use dep:io/streams.{input-stream, output-stream};
                    use dep:io/poll.{pollable};
                    use network.{network, error-code};
                    resource tcp-socket {
                        start-bind: func(network: borrow<network>) -> result<_, error-code>;
                        finish-bind: func() -> result<_, error-code>;
                        start-connect: func(network: borrow<network>) -> result<_, error-code>;
                        finish-connect: func() -> result<tuple<input-stream, output-stream>, error-code>;
                        subscribe: func() -> pollable;
                    }
                }
                interface tcp-create-socket {
                    use network.{error-code};
                    use tcp.{tcp-socket};
                    create-tcp-socket: func() -> result<tcp-socket, error-code>;
                }
                world imports {
                    import network;
                    import tcp;
                    import tcp-create-socket;
                }
                """, fileName: "sockets.wit")
            let cliSource = try SourceFileSyntax.parse(
                """
                package dep:cli;
                interface environment {
                    get-environment: func() -> list<tuple<string, string>>;
                    get-arguments: func() -> list<string>;
                    initial-cwd: func() -> option<string>;
                }
                interface exit {
                    exit: func(status: result);
                }
                interface stdin {
                    use dep:io/streams.{input-stream};
                    get-stdin: func() -> input-stream;
                }
                interface stdout {
                    use dep:io/streams.{output-stream};
                    get-stdout: func() -> output-stream;
                }
                interface stderr {
                    use dep:io/streams.{output-stream};
                    get-stderr: func() -> output-stream;
                }
                interface run {
                    run: func() -> result;
                }
                world cli-imports {
                    import environment;
                    import exit;
                    import stdin;
                    import stdout;
                    import stderr;
                }
                world command {
                    include dep:io/imports;
                    include dep:clocks/imports;
                    include dep:random/imports;
                    include dep:fs/imports;
                    include dep:sockets/imports;
                    include cli-imports;
                    export run;
                }
                """, fileName: "cli.wit")
            let randomSource = try SourceFileSyntax.parse(
                """
                package dep:random;
                interface random {
                    get-random-bytes: func(len: u64) -> list<u8>;
                    get-random-u64: func() -> u64;
                }
                interface insecure {
                    get-insecure-random-bytes: func(len: u64) -> list<u8>;
                }
                interface insecure-seed {
                    insecure-seed: func() -> tuple<u64, u64>;
                }
                world imports {
                    import random;
                    import insecure;
                    import insecure-seed;
                }
                """, fileName: "random.wit")
            let resolver = PackageResolver()
            _ = try resolver.register(packageSources: [ioSource])
            _ = try resolver.register(packageSources: [clocksSource])
            _ = try resolver.register(packageSources: [fsSource])
            _ = try resolver.register(packageSources: [socketsSource])
            _ = try resolver.register(packageSources: [randomSource])
            let mainPkg = try resolver.register(packageSources: [cliSource])
            let ctx = SemanticsContext(rootPackage: mainPkg, packageResolver: resolver)

            let enriched = try ComponentTypeSerializer.injectComponentTypeSection(
                coreModule: buildCoreModule(customSections: []),
                context: ctx, worldName: "command"
            )
            let decoded = try ComponentTypeDecoder.decodeComponentTypeWorlds(from: enriched)
            #expect(decoded.count == 1)
            #expect(
                decoded[0].importNames.sorted() == [
                    "dep:cli/environment",
                    "dep:cli/exit",
                    "dep:cli/stderr",
                    "dep:cli/stdin",
                    "dep:cli/stdout",
                    "dep:clocks/monotonic-clock",
                    "dep:clocks/wall-clock",
                    "dep:fs/preopens",
                    "dep:fs/types",
                    "dep:io/error",
                    "dep:io/poll",
                    "dep:io/streams",
                    "dep:random/insecure",
                    "dep:random/insecure-seed",
                    "dep:random/random",
                    "dep:sockets/network",
                    "dep:sockets/tcp",
                    "dep:sockets/tcp-create-socket",
                ])
            #expect(decoded[0].exportNames == ["dep:cli/run"])
        }

        @Test(arguments: memberOrderCases)
        func instanceMemberOrder(_ testCase: MemberOrderCase) throws {
            let ctx = try buildContext("package test:pkg;\n\(testCase.interfaces)\nworld my-world { import i; }\n")
            #expect(try instanceExports(ctx, world: "my-world") == testCase.exports)
        }

        @Test(arguments: [
            ("record a { f: b }\nrecord b { g: a }", "b"),
            ("record a { f: a }", "a"),
            ("record x { f: y }\nrecord y { f: z }\nrecord z { f: list<z> }", "y"),
        ])
        func typeCycle(body: String, name: String) throws {
            let ctx = try buildContext("package test:pkg;\ninterface i {\n\(body)\n}\nworld my-world { import i; }\n")
            #expect(throws: ComponentTypeSerializer.Error.invalidWIT("type `\(name)` depends on itself")) {
                try ComponentTypeSerializer.encodeComponentType(context: ctx, worldName: "my-world")
            }
        }
    }

    struct MemberOrderCase: Sendable, CustomTestStringConvertible {
        let name: String
        let interfaces: String
        let exports: [[String]]
        var testDescription: String { name }
    }

    let memberOrderCases: [MemberOrderCase] = [
        MemberOrderCase(
            name: "a1",
            interfaces: """
                interface i {
                  f1: func();
                  record r1 { x: u32 }
                  resource res1;
                  type t1 = u32;
                  variant v1 { a, b(u32) }
                  flags fl1 { a, b }
                  enum e1 { a, b }
                  f2: func();
                  type t2 = string;
                }
                """,
            exports: [["r1", "res1", "t1", "v1", "fl1", "e1", "t2", "f1", "f2"]]),
        MemberOrderCase(
            name: "a2",
            interfaces: """
                interface i {
                  enum e1 { a, b }
                  resource res1;
                  type t1 = u32;
                  flags fl1 { a }
                  f1: func();
                  record r1 { x: u32 }
                  variant v1 { a }
                }
                """,
            exports: [["e1", "res1", "t1", "fl1", "r1", "v1", "f1"]]),
        MemberOrderCase(
            name: "a3",
            interfaces: """
                interface i {
                  type a = u32;
                  record r1 { x: later }
                  type b = u8;
                  type later = string;
                }
                """,
            exports: [["a", "b", "later", "r1"]]),
        MemberOrderCase(
            name: "a4",
            interfaces: """
                interface i {
                  type a = u32;
                  variant v1 { x(later), y }
                  type b = u8;
                  record later { z: later2 }
                  type c = u16;
                  enum later2 { p, q }
                }
                """,
            exports: [["a", "b", "c", "later2", "later", "v1"]]),
        MemberOrderCase(
            name: "a5",
            interfaces: """
                interface i {
                  type a = u32;
                  f1: func(x: c);
                  type b = u8;
                  f2: func();
                  type c = string;
                }
                """,
            exports: [["a", "b", "c", "f1", "f2"]]),
        MemberOrderCase(
            name: "a6",
            interfaces: """
                interface i {
                  type a = u32;
                  resource res {
                    constructor(x: t);
                    m: func(y: later);
                    s: static func() -> u32;
                  }
                  f0: func();
                  type later = u32;
                  type t = u8;
                }
                """,
            exports: [["a", "res", "later", "t", "[constructor]res", "[method]res.m", "[static]res.s", "f0"]]),
        MemberOrderCase(
            name: "a7",
            interfaces: """
                interface dep { type d1 = u32; type d2 = u8; type d3 = u16; }
                interface i {
                  type t1 = u32;
                  use dep.{d1};
                  f: func(x: d1, y: d2);
                  use dep.{d2};
                  type t2 = u8;
                  use dep.{d3};
                }
                """,
            exports: [["d1", "d2", "d3"], ["d1", "d2", "d3", "t1", "t2", "f"]]),
        MemberOrderCase(
            name: "a8",
            interfaces: """
                interface i {
                  f-before: func();
                  resource res {
                    constructor();
                    m1: func();
                    s1: static func();
                    m2: func();
                  }
                  f-after: func();
                  type t = u32;
                  resource res2 { m3: func(); }
                  f-last: func();
                }
                """,
            exports: [
                [
                    "res", "t", "res2", "[constructor]res", "[method]res.m1", "[static]res.s1", "[method]res.m2",
                    "[method]res2.m3", "f-before", "f-after", "f-last",
                ]
            ]),
        MemberOrderCase(
            name: "a9",
            interfaces: """
                interface i {
                  record r { x: res2 }
                  resource res1 { m: func(a: res2); }
                  resource res2;
                  type t = res1;
                }
                """,
            exports: [["res1", "res2", "r", "t", "[method]res1.m"]]),
        MemberOrderCase(
            name: "a10",
            interfaces: """
                interface i {
                  type p = u32;
                  record q { x: p }
                  record r { y: s }
                  type s = u8;
                  type u = u16;
                  record w { a: r }
                }
                """,
            exports: [["p", "q", "s", "r", "u", "w"]]),
        MemberOrderCase(
            name: "a11",
            interfaces: """
                interface i {
                  record x { a: m, b: n }
                  type k = u8;
                  type n = u32;
                  record y { c: x }
                  type l = u16;
                  type m = string;
                  type o = u64;
                }
                """,
            exports: [["k", "n", "l", "m", "x", "y", "o"]]),
        MemberOrderCase(
            name: "a12",
            interfaces: """
                interface dep1 { type x1 = u32; type z1 = u8; }
                interface dep2 { type y2 = u16; }
                interface i {
                  type t0 = u32;
                  use dep1.{x1};
                  use dep2.{y2};
                  use dep1.{z1};
                  f: func(a: x1, b: y2, c: z1);
                }
                """,
            exports: [["x1", "z1"], ["y2"], ["x1", "y2", "z1", "t0", "f"]]),
        MemberOrderCase(
            name: "a13",
            interfaces: """
                interface dep1 { type x1 = u32; }
                interface dep2 { type y2 = u16; }
                interface i {
                  type t0 = u32;
                  use dep2.{y2};
                  f: func(a: x1, b: y2);
                  use dep1.{x1};
                }
                """,
            exports: [["y2"], ["x1"], ["y2", "x1", "t0", "f"]]),
        MemberOrderCase(
            name: "q5",
            interfaces: """
                interface i {
                  record a { f: b }
                  record b { x: u8 }
                }
                """,
            exports: [["b", "a"]]),
    ]

#endif
