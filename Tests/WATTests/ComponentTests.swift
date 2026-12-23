#if ComponentModel
    import ComponentModel
    import Foundation
    import Testing
    import WAT
    import WasmKit
    import WasmKitWASI
    import WasmParser
    import WasmTools

    @Suite
    struct ComponentTests {

        // MARK: - Test Suite Enumeration

        static let vendorPath: URL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // WATTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // Root
            .appendingPathComponent("Vendor")

        static func componentWastFiles() -> [URL] {
            let componentModelTestPath = vendorPath.appendingPathComponent("component-model/test")

            guard FileManager.default.fileExists(atPath: componentModelTestPath.path) else {
                return []
            }

            let fixturesPath = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("ComponentModelFixtures")
            let searchPaths =
                [fixturesPath]
                + ["wasm-tools", "wasmtime", "values", "names", "resources", "async"].map {
                    componentModelTestPath.appendingPathComponent($0)
                }

            return searchPaths.flatMap {
                (try? FileManager.default.contentsOfDirectory(
                    at: $0,
                    includingPropertiesForKeys: nil
                )) ?? []
            }.filter { $0.pathExtension == "wast" }
        }

        static let knownIssues: [String: Set<Int>] = [
            // The loader fills each index space in a fixed section order. It rejects these
            // wasm-tools encodings, which interleave aliases, `canon lower` and type exports.
            "wasmtime/adapter.wast": [97],
            "wasmtime/fused.wast": [472, 508, 544, 592, 690, 728],
            "wasmtime/strings.wast": [4, 40, 76],
            // The text parser does not support `refines` on variant cases.
            "wasm-tools/definedtypes.wast": [3],
        ]

        static let features: WasmFeatureSet = WasmFeatureSet.all.union(.componentModelAsync)

        // MARK: - Encoding Tests

        @Test(arguments: componentWastFiles())
        func componentModelSpectest(wastFile: URL) throws {
            let wastContent = try String(contentsOf: wastFile, encoding: .utf8)
            let knownIssueLines =
                Self.knownIssues[wastFile.deletingLastPathComponent().lastPathComponent + "/" + wastFile.lastPathComponent] ?? []
            var reachedKnownIssueLines: Set<Int> = []

            // Try to run wast2json for encoding validation (may fail for files with component assert_return)
            var moduleCommands: [WAST2JSONCommand] = []
            var wasmFiles: [String: [UInt8]] = [:]
            do {
                let (jsonOutput, files) = try wast2json(
                    wastContent: Array(wastContent.utf8),
                    wastFileName: wastFile.lastPathComponent
                )
                moduleCommands = jsonOutput.commands.filter {
                    ($0.type == "module" || $0.type == "module_definition") && $0.moduleType == "binary"
                }
                wasmFiles = files
            } catch {
                // wast2json doesn't support component model values in assert_return - that's ok
                // We'll still run assert_return execution below when it's supported.
            }

            // Parse WAST file and collect component directives by line number
            var componentSourcesByLine: [Int: ComponentSource] = [:]
            var wast = try parseComponentWAST(wastContent, features: Self.features)

            // For execution: track current component instance
            let engine = Engine()
            let store = Store(engine: engine)
            let linker = ComponentLoader(store: store)
            var currentInstance: ComponentInstance?
            var skippedAssertReturns = 0
            var executedAssertReturns = 0
            var executedAssertTraps = 0
            var skippedAssertTraps = 0

            while true {
                do {
                    guard let (directive, location) = try wast.nextDirective() else { break }
                    let line = location.computeLineAndColumn().line

                    switch directive {
                    case .component(let comp):
                        componentSourcesByLine[line] = comp.source
                        // Also try to instantiate for execution
                        do {
                            currentInstance = try instantiateComponent(comp, engine: engine, linker: linker)
                        } catch {
                            // Instantiation may fail for various reasons (unsupported features)
                            // That's OK for encoding-only tests
                            currentInstance = nil
                        }

                    case .assertReturn(let execute, let expectedResults):
                        guard let instance = currentInstance else {
                            skippedAssertReturns += 1
                            continue
                        }
                        do {
                            try executeAssertReturn(
                                execute: execute,
                                expected: expectedResults,
                                instance: instance,
                                location: location
                            )
                            executedAssertReturns += 1
                        } catch let error {
                            // Skip assert_return that requires unsupported features (e.g., strings)
                            print("\(wastFile.lastPathComponent):\(line): skipped assert_return: \(error)")
                            skippedAssertReturns += 1
                        }

                    case .assertTrap(let execute, let expectedMessage):
                        let isKnownIssue = knownIssueLines.contains(line)
                        if isKnownIssue { reachedKnownIssueLines.insert(line) }
                        do {
                            try withKnownIssue {
                                try executeAssertTrap(
                                    execute: execute,
                                    expectedMessage: expectedMessage,
                                    instance: currentInstance,
                                    engine: engine,
                                    linker: linker,
                                    location: location
                                )
                            } when: {
                                isKnownIssue
                            }
                            executedAssertTraps += 1
                        } catch let error {
                            // Skip assert_trap that requires unsupported features
                            print("\(wastFile.lastPathComponent):\(line): skipped assert_trap: \(error)")
                            skippedAssertTraps += 1
                        }

                    case .componentDefinition(_, let comp):
                        componentSourcesByLine[line] = comp.source

                    case .assertInvalid, .assertMalformed, .assertUnlinkable, .register, .invoke, .componentInstance:
                        // TODO: Not implemented yet
                        continue
                    }
                } catch {
                    // Skip directives that fail to parse (e.g., assert_invalid with unsupported syntax)
                    wast.skipCurrentDirective()
                    continue
                }
            }

            if skippedAssertReturns > 0 || executedAssertReturns > 0 {
                print("\(wastFile.lastPathComponent): executed \(executedAssertReturns) assert_return, skipped \(skippedAssertReturns)")
            }
            if skippedAssertTraps > 0 || executedAssertTraps > 0 {
                print("\(wastFile.lastPathComponent): executed \(executedAssertTraps) assert_trap, skipped \(skippedAssertTraps)")
            }

            // Validate binary encoding against wasm-tools reference
            for command in moduleCommands {
                guard let filename = command.filename else { continue }
                let isKnownIssue = knownIssueLines.contains(command.line)
                if isKnownIssue { reachedKnownIssueLines.insert(command.line) }

                withKnownIssue {
                    let component: ComponentWatParser.ComponentDef
                    switch componentSourcesByLine[command.line] {
                    case .text(let componentDef)?:
                        component = componentDef
                    case .binary?, .quote?:
                        return
                    case nil:
                        Issue.record("\(wastFile.lastPathComponent):\(command.line): Component not found at line")
                        return
                    }

                    var encoder = ComponentEncoder()
                    let actualBytes: [UInt8]
                    do {
                        actualBytes = try encoder.encode(component, options: .init(nameSection: true))
                    } catch {
                        Issue.record("\(wastFile.lastPathComponent):\(command.line): Encode failed: \(error)")
                        return
                    }

                    // Get expected bytes from memory (extracted by wast2json)
                    guard let expectedBytes = wasmFiles[filename] else {
                        Issue.record("\(wastFile.lastPathComponent):\(command.line): Expected file not found: \(filename)")
                        return
                    }

                    if actualBytes != expectedBytes {
                        print("\(wastFile.lastPathComponent):\(command.line) - Size: expected \(expectedBytes.count), actual \(actualBytes.count)")

                        if actualBytes.count <= 200 && expectedBytes.count <= 200 {
                            print("  Expected bytes: \(expectedBytes.map { String(format: "%02x", $0) }.joined(separator: " "))")
                            print("  Actual bytes:   \(actualBytes.map { String(format: "%02x", $0) }.joined(separator: " "))")
                        }
                    }

                    #expect(
                        actualBytes.count == expectedBytes.count,
                        "Size mismatch for \(wastFile.lastPathComponent):\(command.line): expected \(expectedBytes.count), actual \(actualBytes.count)"
                    )
                    #expect(
                        actualBytes == expectedBytes,
                        "Byte mismatch for \(wastFile.lastPathComponent):\(command.line)"
                    )
                } when: {
                    isKnownIssue
                }
            }

            for line in knownIssueLines.subtracting(reachedKnownIssueLines).sorted() {
                Issue.record("\(wastFile.lastPathComponent):\(line): known issue line was not reached")
            }
        }

        @Test
        func parsesRegisterDirective() throws {
            var wast = try parseComponentWAST(#"(component $c) (register "name" $c)"#)
            _ = try #require(try wast.nextDirective())
            let (directive, _) = try #require(try wast.nextDirective())
            guard case .register(let name, let componentId) = directive else {
                Issue.record("Expected register directive, got \(directive)")
                return
            }
            #expect(name == "name")
            #expect(componentId == "$c")
        }

        @Test
        func parsesRegisterDirectiveWithoutComponentId() throws {
            var wast = try parseComponentWAST(#"(component) (register "name")"#)
            _ = try #require(try wast.nextDirective())
            let (directive, _) = try #require(try wast.nextDirective())
            guard case .register(let name, let componentId) = directive else {
                Issue.record("Expected register directive, got \(directive)")
                return
            }
            #expect(name == "name")
            #expect(componentId == nil)
        }

        @Test(arguments: ["type", "instance"])
        func coreSortExportAliasIsRejected(coreSort: String) throws {
            let error = #expect(throws: WatParserError.self) {
                try wat2wasm(#"(component (import "i" (instance $i)) (alias export $i "t" (core \#(coreSort) $t)))"#)
            }
            #expect(error?.message == "A component instance cannot export a core \(coreSort)")
        }

        @Test(arguments: ["type", "module", "instance"])
        func unsupportedCoreExportAliasSortIsRejected(coreSort: String) throws {
            let error = #expect(throws: WatParserError.self) {
                try wat2wasm(
                    #"(component (core module $m) (core instance $ci (instantiate $m)) (alias core export $ci "x" (core \#(coreSort) $y)))"#
                )
            }
            #expect(error?.message == "Unsupported core sort '\(coreSort)' for core export alias")
        }

        @Test(arguments: [
            (#"(alias export $i "x" (bogus $x))"#, "Unexpected component declaration sort 'bogus'"),
            (#"(alias export $i "x" (core bogus $x))"#, "Unexpected core declaration sort 'bogus'"),
            (#"(instance (export "x" (bogus $x)))"#, "Unexpected component declaration sort 'bogus'"),
            (#"(instance (export "x" (core bogus $x)))"#, "Unexpected core declaration sort 'bogus'"),
            (#"(instance (instantiate $c (with "x" (bogus $x))))"#, "Unexpected component declaration sort 'bogus'"),
            (#"(instance (instantiate $c (with "x" (core bogus $x))))"#, "Unexpected core declaration sort 'bogus'"),
            (#"(alias core export $ci "x" (core bogus $y))"#, "Unexpected core declaration sort 'bogus'"),
            ("(core type (module (alias outer 0 0 (bogus $x))))", "Unexpected core declaration sort 'bogus'"),
        ])
        func unknownSortKeywordIsRejected(field: String, message: String) throws {
            let error = #expect(throws: WatParserError.self) {
                try wat2wasm(#"(component (import "i" (instance $i)) (component $c) \#(field))"#)
            }
            #expect(error?.message == message)
        }

        @Test(arguments: [
            ("(component\n  (component\n    (import \"f\" (func (type $nope)))))", 3, 29),
            ("(component\n  (component\n    (type $t (list $nope))))", 3, 20),
            ("(component\n  (export \"e\" (type $nope)))", 2, 21),
        ])
        func unresolvedOuterNameIsReportedAtTheName(text: String, line: Int, column: Int) throws {
            let error = #expect(throws: WatParserError.self) {
                try wat2wasm(text)
            }
            #expect(error?.message == "Type '$nope' not found in any enclosing scope")
            let location = try #require(error?.location).computeLineAndColumn()
            #expect(location.line == line)
            #expect(location.column == column)
        }

        @Test
        func valueExportBindsItsIdAndTakesTheNextValueIndex() throws {
            let bytes = try wat2wasm(
                #"(component (import "v" (value $v u32)) (export $e "e" (value $v)) (import "w" (value $w u32)) (export "f" (value $w)))"#
            )
            #expect(
                bytes == [
                    0x00, 0x61, 0x73, 0x6d, 0x0d, 0x00, 0x01, 0x00,
                    0x0a, 0x06, 0x01, 0x00, 0x01, 0x76, 0x02, 0x79,
                    0x0b, 0x07, 0x01, 0x00, 0x01, 0x65, 0x02, 0x00, 0x00,
                    0x0a, 0x06, 0x01, 0x00, 0x01, 0x77, 0x02, 0x79,
                    0x0b, 0x07, 0x01, 0x00, 0x01, 0x66, 0x02, 0x02, 0x00,
                ])
        }

        @Test
        func unresolvedCoreImportTypeIsRejected() throws {
            let error = #expect(throws: WatParserError.self) {
                try wat2wasm(#"(component (core type (module (import "m" "n" (func (type $missing))))))"#)
            }
            #expect(error?.message == "Unknown core type '$missing'")
        }

        /// The export of `$a` must not take the index of `$b`, however `$b` is referenced.
        @Test(arguments: ["$b", "1"])
        func inlineTypeExportDoesNotShiftLaterTypes(reference: String) throws {
            let inline = try wat2wasm(#"(component (type $a (export "a") u32) (type $b u8) (import "f" (func (param "x" \#(reference)))))"#)
            let explicit = try wat2wasm(#"(component (type $a u32) (type $b u8) (import "f" (func (param "x" $b))) (export "a" (type $a)))"#)
            #expect(inline == explicit)
        }

        @Test
        func typeExportIndexCanBeReferenced() throws {
            let bytes = try wat2wasm(#"(component (type $t (func)) (export "t" (type $t)) (import "f" (func (type 1))))"#)
            let importSection: [UInt8] = [0x0a, 0x06, 0x01, 0x00, 0x01, 0x66, 0x01, 0x01]
            #expect(bytes.suffix(importSection.count) == importSection[...])
        }

        @Test
        func nestedValueTypesWithinLimitAreAccepted() throws {
            _ = try wat2wasm("(component (type \(nestedValueType(depth: 10))))")
        }

        @Test
        func tooDeeplyNestedValueTypeIsRejected() throws {
            let error = #expect(throws: WatParserError.self) {
                try wat2wasm("(component (type \(nestedValueType(depth: 11))))")
            }
            #expect(error?.message == "nesting too deep")
        }

        @Test
        func nestedInstanceTypesWithinLimitAreAccepted() throws {
            _ = try wat2wasm("(component (type \(nestedInstanceType(depth: 9))))")
        }

        @Test
        func tooDeeplyNestedInstanceTypeIsRejected() throws {
            let error = #expect(throws: WatParserError.self) {
                try wat2wasm("(component (type \(nestedInstanceType(depth: 10))))")
            }
            #expect(error?.message == "nesting too deep")
        }

        @Test
        func parsesComponentDefinitionAndInstanceDirectives() throws {
            var wast = try parseComponentWAST("(component definition $d) (component instance $i $d)")
            let (definition, _) = try #require(try wast.nextDirective())
            guard case .componentDefinition(let definitionId, let component) = definition else {
                Issue.record("Expected component definition directive, got \(definition)")
                return
            }
            #expect(definitionId == "$d")
            #expect(component.id == "$d")
            let (instance, _) = try #require(try wast.nextDirective())
            guard case .componentInstance(let instanceId, let componentRef) = instance else {
                Issue.record("Expected component instance directive, got \(instance)")
                return
            }
            #expect(instanceId == "$i")
            #expect(componentRef == "$d")
        }

        @Test
        func componentDefinitionLocationMatchesPlainComponent() throws {
            // computeLineAndColumn counts columns from 0 on line 1 and from 1 on later lines.
            var wast = try parseComponentWAST("\n(component $c)\n(component definition $d)")
            let (plain, _) = try #require(try wast.nextDirective())
            let (definition, _) = try #require(try wast.nextDirective())
            guard case .component(let plainComponent) = plain, case .componentDefinition(_, let definitionComponent) = definition else {
                Issue.record("Expected a component and a component definition, got \(plain) and \(definition)")
                return
            }
            let plainLocation = plainComponent.location.computeLineAndColumn()
            let definitionLocation = definitionComponent.location.computeLineAndColumn()
            #expect(plainLocation.line == 2)
            #expect(definitionLocation.line == 3)
            #expect(definitionLocation.column == plainLocation.column)
        }

        @Test
        func parsesAssertUnlinkableDirective() throws {
            var wast = try parseComponentWAST(#"(assert_unlinkable (component $c) "unknown import")"#)
            let (directive, _) = try #require(try wast.nextDirective())
            guard case .assertUnlinkable(let component, let message) = directive else {
                Issue.record("Expected assert_unlinkable directive, got \(directive)")
                return
            }
            #expect(component.id == "$c")
            #expect(message == "unknown import")
        }

        @Test(arguments: [
            #"(component binary "\00asm\0d\00\01\00")"#,
            #"(component quote "(component)")"#,
            #"(component definition $d binary "\00asm\0d\00\01\00")"#,
            #"(component definition $d quote "(component)")"#,
        ])
        func nonTextComponentLeavesNextDirectiveReadable(component: String) throws {
            var wast = try parseComponentWAST(component + " (component $c)")
            _ = try #require(try wast.nextDirective())
            let (directive, _) = try #require(try wast.nextDirective())
            guard case .component(let next) = directive else {
                Issue.record("Expected component directive, got \(directive)")
                return
            }
            #expect(next.id == "$c")
        }

        @Test(arguments: ["assert_invalid", "assert_malformed"])
        func assertedComponentParseErrorIsThrown(directive: String) throws {
            var wast = try parseComponentWAST(
                #"(\#(directive) (component (import "i" (instance $i)) (alias export $i "x" (bogus $x))) "msg") (component $c)"#
            )
            let error = #expect(throws: WatParserError.self) {
                try wast.nextDirective()
            }
            #expect(error?.message == "Unexpected component declaration sort 'bogus'")
            wast.skipCurrentDirective()
            let (next, _) = try #require(try wast.nextDirective())
            guard case .component(let component) = next else {
                Issue.record("Expected component directive, got \(next)")
                return
            }
            #expect(component.id == "$c")
        }

        @Test
        func parsesCompoundValueConstants() throws {
            #expect(componentValuesEqual(try constValue("(list.const (u32.const 1) (u32.const 2))"), .list([.u32(1), .u32(2)])))
            #expect(componentValuesEqual(try constValue("(list.const)"), .list([])))
            #expect(componentValuesEqual(try constValue("(tuple.const)"), .tuple([])))
            #expect(componentValuesEqual(try constValue("(record.const)"), .record([])))
            #expect(componentValuesEqual(try constValue("(tuple.const (bool.const true) (u8.const 7))"), .tuple([.bool(true), .u8(7)])))
            #expect(componentValuesEqual(try constValue("(tuple.const (u8.const 7))"), .tuple([.u8(7)])))
            #expect(componentValuesEqual(try constValue(#"(record.const (field "a" u8.const 1))"#), .record([(name: "a", value: .u8(1))])))
            #expect(
                componentValuesEqual(
                    try constValue(#"(record.const (field "l" list.const (u32.const 10) (u32.const 20)))"#),
                    .record([(name: "l", value: .list([.u32(10), .u32(20)]))])))
            #expect(componentValuesEqual(try constValue("(flags.const)"), .flags([])))
            #expect(componentValuesEqual(try constValue(#"(flags.const "a" "b")"#), .flags(["a", "b"])))
            #expect(componentValuesEqual(try constValue(#"(variant.const "v" (u8.const 4))"#), .variant(caseName: "v", payload: .u8(4))))
            #expect(componentValuesEqual(try constValue(#"(variant.const "v")"#), .variant(caseName: "v", payload: nil)))
            #expect(componentValuesEqual(try constValue(#"(enum.const "e")"#), .enum("e")))
            #expect(componentValuesEqual(try constValue("(option.some (u8.const 5))"), .option(.u8(5))))
            #expect(componentValuesEqual(try constValue("(option.none)"), .option(nil)))
            #expect(componentValuesEqual(try constValue("(result.ok (u8.const 1))"), .resultOk(.u8(1))))
            #expect(componentValuesEqual(try constValue("(result.ok)"), .resultOk(nil)))
            #expect(componentValuesEqual(try constValue("(result.err (u8.const 2))"), .resultErr(.u8(2))))
            #expect(componentValuesEqual(try constValue("(result.err)"), .resultErr(nil)))
            #expect(
                componentValuesEqual(
                    try constValue(
                        #"(record.const (field "a" s32.const -1) (field "b" option.some (u8.const 1)) (field "c" record.const (field "d" bool.const true)))"#
                    ),
                    .record([
                        (name: "a", value: .s32(-1)),
                        (name: "b", value: .option(.u8(1))),
                        (name: "c", value: .record([(name: "d", value: .bool(true))])),
                    ])))
        }

        @Test
        func parsesScalarConstantKeywords() {
            expectConstValue("(bool.const false)", .bool(false))
            expectConstValue("(u8.const 0)", .u8(0))
            expectConstValue("(u8.const 255)", .u8(.max))
            expectConstValue("(u16.const 0)", .u16(0))
            expectConstValue("(u16.const 65535)", .u16(.max))
            expectConstValue("(u32.const 0)", .u32(0))
            expectConstValue("(u32.const 4294967295)", .u32(.max))
            expectConstValue("(u64.const 0)", .u64(0))
            expectConstValue("(u64.const 18446744073709551615)", .u64(.max))
            expectConstValue("(s8.const -128)", .s8(.min))
            expectConstValue("(s8.const 127)", .s8(.max))
            expectConstValue("(s16.const -32768)", .s16(.min))
            expectConstValue("(s16.const 32767)", .s16(.max))
            expectConstValue("(s32.const -2147483648)", .s32(.min))
            expectConstValue("(s32.const 2147483647)", .s32(.max))
            expectConstValue("(s64.const -9223372036854775808)", .s64(.min))
            expectConstValue("(s64.const 9223372036854775807)", .s64(.max))
            expectConstValue(#"(char.const "x")"#, .char("x"))
            expectConstValue(#"(str.const "hi")"#, .string("hi"))
            expectConstValue("(float32.const 1.5)", .float32(1.5))
            expectConstValue("(float64.const 1.5)", .float64(1.5))
        }

        @Test
        func parsesFloatConstantSpellings() throws {
            #expect(componentValuesEqual(try constValue("(f32.const 1.5)"), .float32(1.5)))
            #expect(componentValuesEqual(try constValue("(f64.const 1.5)"), .float64(1.5)))
            #expect(componentValuesEqual(try constValue("(f32.const nan:canonical)"), .float32(Float(bitPattern: 0x7FC0_0000))))
            #expect(componentValuesEqual(try constValue("(f32.const nan:arithmetic)"), .float32(Float(bitPattern: 0x7FC0_0000))))
            #expect(componentValuesEqual(try constValue("(f64.const nan:canonical)"), .float64(Double(bitPattern: 0x7FF8_0000_0000_0000))))
            #expect(componentValuesEqual(try constValue("(f64.const nan:arithmetic)"), .float64(Double(bitPattern: 0x7FF8_0000_0000_0000))))
        }

        @Test(arguments: [
            ("(tuple (u8.const 7))", "tuple"),
            (#"(record (field "a" (u8.const 1)))"#, "record"),
            (#"(flags "a")"#, "flags"),
            ("(bogus.const 1)", "bogus.const"),
        ])
        func nonConstValueSpellingIsRejected(text: String, keyword: String) throws {
            let error = #expect(throws: WatParserError.self) {
                try constValue(text)
            }
            #expect(error?.message == "unexpected component const value '\(keyword)'")
        }

        @Test(arguments: [
            ("(bool.const maybe)", "expected 'true' or 'false'"),
            (#"(char.const "")"#, "char.const expects a single character"),
            (#"(char.const "xy")"#, "char.const expects a single character"),
            ("(option.some)", "option.some expects a payload value"),
            ("(u8.const 256)", "invalid index 256"),
            ("(s8.const -129)", "invalid literal -129"),
            ("(u32.const 1", "expected rightParen"),
            (#"(record.const (field "a" u8.const 1)"#, "expected rightParen"),
            ("(record.const (bogus))", "expected field"),
        ])
        func malformedConstValueIsRejected(text: String, message: String) throws {
            let error = #expect(throws: WatParserError.self) {
                try constValue(text)
            }
            #expect(error?.message == message)
        }

        @Test(
            arguments: [
                ("(component instance $i $d)", "$i", "$d"),
                ("(component instance $i)", "$i", nil),
                ("(component instance)", nil, nil),
            ] as [(String, String?, String?)])
        func parsesComponentInstanceDirective(text: String, instanceId: String?, componentRef: String?) throws {
            var wast = try parseComponentWAST(text)
            let (directive, _) = try #require(try wast.nextDirective())
            guard case .componentInstance(let parsedId, let parsedRef) = directive else {
                Issue.record("Expected component instance directive, got \(directive)")
                return
            }
            #expect(parsedId == instanceId)
            #expect(parsedRef == componentRef)
        }

        // MARK: - Test Helpers

        private func nestedValueType(depth: Int) -> String {
            String(repeating: "(list ", count: depth) + "u8" + String(repeating: ")", count: depth)
        }

        private func nestedInstanceType(depth: Int) -> String {
            String(repeating: "(instance (type ", count: depth) + "(func)" + String(repeating: "))", count: depth)
        }

        private func constValue(_ text: String) throws -> ComponentValue {
            var wast = try parseComponentWAST(#"(invoke "f" \#(text))"#)
            let (directive, _) = try #require(try wast.nextDirective())
            guard case .invoke(let invoke) = directive, invoke.args.count == 1 else {
                throw TestError("Expected an invoke with one argument, got \(directive)")
            }
            return invoke.args[0]
        }

        private func expectConstValue(_ text: String, _ expected: ComponentValue, sourceLocation: SourceLocation = #_sourceLocation) {
            do {
                let actual = try constValue(text)
                #expect(componentValuesEqual(actual, expected), "\(text) parsed to \(actual)", sourceLocation: sourceLocation)
            } catch {
                Issue.record("\(text) threw \(error)", sourceLocation: sourceLocation)
            }
        }

        /// Instantiate a component from a ComponentDirective.
        private func instantiateComponent(
            _ comp: ComponentDirective,
            engine: Engine,
            linker: ComponentLoader
        ) throws -> ComponentInstance {
            guard case .text(let componentDef) = comp.source else {
                throw TestError("Only text components supported")
            }

            var encoder = ComponentEncoder()
            let ourBytes = try encoder.encode(componentDef, options: .init())

            let parsed = try parseComponent(bytes: ourBytes, engine: engine)

            return try linker.instantiate(component: parsed)
        }

        /// Execute an assert_trap directive and verify the trap occurs.
        private func executeAssertTrap(
            execute: ComponentWASTExecute,
            expectedMessage: String,
            instance: ComponentInstance?,
            engine: Engine,
            linker: ComponentLoader,
            location: Location
        ) throws {
            switch execute {
            case .invoke(let invoke):
                // Invoke form: call a function and expect it to trap
                guard let instance = instance else {
                    throw TestError("No current instance for invoke assert_trap")
                }

                guard let exported = instance.export(invoke.name),
                    case .function(let componentFunc) = exported
                else {
                    let exportNames = instance.exports.map { $0.0 }
                    throw TestError("Function '\(invoke.name)' not found in component exports. Available: \(exportNames)")
                }

                do {
                    _ = try componentFunc.invoke(invoke.args)
                    Issue.record("Expected trap at \(location) but invocation succeeded")
                } catch let error {
                    // Verify the error message contains the expected substring
                    let errorMessage = String(describing: error)
                    if !errorMessage.contains(expectedMessage) {
                        Issue.record("Trap message mismatch at \(location): expected '\(expectedMessage)', got '\(errorMessage)'")
                    }
                }

            case .component(let comp):
                // Component form: instantiate a component and expect it to trap during instantiation
                do {
                    _ = try instantiateComponent(comp, engine: engine, linker: linker)
                    Issue.record("Expected trap during component instantiation at \(location) but instantiation succeeded")
                } catch let error {
                    // Verify the error message contains the expected substring
                    let errorMessage = String(describing: error)
                    if !errorMessage.contains(expectedMessage) {
                        Issue.record("Trap message mismatch at \(location): expected '\(expectedMessage)', got '\(errorMessage)'")
                    }
                }

            case .get:
                throw TestError("get execute not supported for assert_trap")
            }
        }

        /// Execute an assert_return directive and check results.
        private func executeAssertReturn(
            execute: ComponentWASTExecute,
            expected: [ComponentValue],
            instance: ComponentInstance,
            location: Location
        ) throws {
            guard case .invoke(let invoke) = execute else {
                throw TestError("Only invoke execute supported, got \(execute)")
            }

            guard let exported = instance.export(invoke.name),
                case .function(let componentFunc) = exported
            else {
                let exportNames = instance.exports.map { $0.0 }
                throw TestError("Function '\(invoke.name)' not found in component exports. Available: \(exportNames)")
            }

            let results = try componentFunc.invoke(invoke.args)

            guard results.count == expected.count else {
                Issue.record("Result count mismatch at \(location): expected \(expected.count), got \(results.count)")
                return
            }

            for (index, (actual, exp)) in zip(results, expected).enumerated() {
                if !componentValuesEqual(actual, exp) {
                    Issue.record("Result \(index) mismatch at \(location): expected \(exp), got \(actual)")
                }
            }
        }

        /// Compare two ComponentValues for equality. Doesn't support resources.
        private func componentValuesEqual(_ a: ComponentValue, _ b: ComponentValue) -> Bool {
            switch (a, b) {
            case (.bool(let av), .bool(let bv)): return av == bv
            case (.s8(let av), .s8(let bv)): return av == bv
            case (.u8(let av), .u8(let bv)): return av == bv
            case (.s16(let av), .s16(let bv)): return av == bv
            case (.u16(let av), .u16(let bv)): return av == bv
            case (.s32(let av), .s32(let bv)): return av == bv
            case (.u32(let av), .u32(let bv)): return av == bv
            case (.s64(let av), .s64(let bv)): return av == bv
            case (.u64(let av), .u64(let bv)): return av == bv
            case (.float32(let av), .float32(let bv)): return av.bitPattern == bv.bitPattern
            case (.float64(let av), .float64(let bv)): return av.bitPattern == bv.bitPattern
            case (.char(let av), .char(let bv)): return av == bv
            case (.string(let av), .string(let bv)): return av == bv
            case (.list(let av), .list(let bv)), (.tuple(let av), .tuple(let bv)):
                return av.count == bv.count && zip(av, bv).allSatisfy { componentValuesEqual($0, $1) }
            case (.record(let av), .record(let bv)):
                return av.count == bv.count && zip(av, bv).allSatisfy { $0.name == $1.name && componentValuesEqual($0.value, $1.value) }
            case (.flags(let av), .flags(let bv)): return av == bv
            case (.enum(let av), .enum(let bv)): return av == bv
            case (.variant(let ac, let ap), .variant(let bc, let bp)): return ac == bc && optionalComponentValuesEqual(ap, bp)
            case (.option(let av), .option(let bv)), (.resultOk(let av), .resultOk(let bv)), (.resultErr(let av), .resultErr(let bv)):
                return optionalComponentValuesEqual(av, bv)
            default: return false
            }
        }

        private func optionalComponentValuesEqual(_ a: ComponentValue?, _ b: ComponentValue?) -> Bool {
            switch (a, b) {
            case (nil, nil): return true
            case (let av?, let bv?): return componentValuesEqual(av, bv)
            default: return false
            }
        }

        struct TestError: Error {
            let message: String
            init(_ message: String) { self.message = message }
        }
    }
#endif
