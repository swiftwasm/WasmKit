#if ComponentModel
    import ComponentLinker
    import ComponentModel
    import Testing
    import WAT
    import WasmParser
    import WasmTypes

    @Suite struct ComponentDefinitionEncodingTests {
        private let features: WasmFeatureSet = [.all, .componentModelAsync]

        private func reencode(_ bytes: [UInt8]) throws -> [UInt8] {
            var parser = ComponentParser(bytes: bytes, features: features)
            var writer = ComponentSectionWriter()
            while let payload = try parser.parseNext() {
                switch payload {
                case .header:
                    break
                case .customSection(let section):
                    var content = Encoder()
                    content.encode(section.name)
                    content.output.append(contentsOf: section.bytes)
                    writer.appendSection(.custom, bytes: content.output)
                case .coreModule(let module):
                    writer.appendSection(.coreModule, bytes: Array(module))
                case .component(let component):
                    writer.appendSection(.component, bytes: Array(component))
                case .coreInstanceSection(let instances):
                    for instance in instances { writer.appendEntry(.coreInstance) { $0.encode(instance) } }
                case .instanceSection(let instances):
                    for instance in instances { writer.appendEntry(.instance) { $0.encode(instance) } }
                case .aliasSection(let aliases):
                    for alias in aliases { writer.appendEntry(.alias) { $0.encode(alias) } }
                case .typeSection(let types):
                    for type in types { try writer.appendEntry(.type) { encoder throws(WatParserError) in try encoder.encode(type) } }
                case .canonSection(let canons):
                    for canon in canons { try writer.appendEntry(.canon) { encoder throws(WatParserError) in try encoder.encode(canon) } }
                case .importSection(let imports):
                    for entry in imports { try writer.appendEntry(.import) { encoder throws(WatParserError) in try encoder.encode(entry) } }
                case .exportSection(let exports):
                    for entry in exports { try writer.appendEntry(.export) { encoder throws(WatParserError) in try encoder.encode(entry) } }
                case .coreTypeSection, .startSection, .valueSection:
                    Issue.record("fixture has a section the componentizer never writes: \(payload)")
                }
            }
            return writer.finish().output
        }

        @Test func reencodeComponent() throws {
            let text = """
                (component
                  (core module $m
                    (func (export "f") (param i32) (result i32) local.get 0)
                    (memory (export "mem") 1)
                    (table (export "t") 1 funcref)
                    (func (export "realloc") (param i32 i32 i32 i32) (result i32) i32.const 0)
                    (func (export "dtor") (param i32)))
                  (core instance $i (instantiate $m))
                  (core instance $j (export "g" (func $i "f")) (export "t" (table $i "t")))
                  (core instance $k (instantiate $m (with "a" (instance $j))))
                  (alias core export $i "f" (core func $f))
                  (alias core export $i "mem" (core memory $mem))
                  (alias core export $i "realloc" (core func $realloc))
                  (alias core export $i "t" (core table $t))
                  (type $r (resource (rep i32)))
                  (type $rd (resource (rep i32) (dtor (func $i "dtor"))))
                  (type $rec (record (field "a" u32) (field "b" string)))
                  (type $var (variant (case "x" u8) (case "y")))
                  (type $l (list u8))
                  (type $tup (tuple u32 u64))
                  (type $fl (flags "p" "q"))
                  (type $e (enum "a" "b"))
                  (type $o (option u32))
                  (type $res (result u32 (error string)))
                  (type $own (own $r))
                  (type $borrow (borrow $r))
                  (type $st (stream u8))
                  (type $fu (future))
                  (type $ft (func (param "x" u32) (param "s" string) (result $rec)))
                  (type $async-ft (func async (param "x" u32)))
                  (type $it
                    (instance
                      (type $t0 (func))
                      (export "f" (func (type $t0)))
                      (export "r" (type $rr (sub resource)))
                      (export "e" (type (eq $rr)))
                      (core type (func (param i32) (result i64)))
                      (core type
                        (module
                          (import "a" "b" (func (param i32)))
                          (export "m" (memory 1))
                          (export "g" (global (mut i32)))
                          (export "tt" (table 2 externref))))
                      (alias outer 1 $rec (type))))
                  (type $ct (component (import "x" (func (type 0))) (export "y" (func (type 0)))))
                  (import "imp" (instance $ii (type $it)))
                  (import "fimp" (func $fi (type $ft)))
                  (import "cimp" (component (type $ct)))
                  (alias export $ii "f" (func $af))
                  (alias export $ii "r" (type $ar))
                  (canon lower (func $af) (core func $lowered))
                  (canon lower (func $fi) (memory $mem) (realloc $realloc) string-encoding=utf16 (core func $lowered2))
                  (canon lower (func $fi) (memory $mem) string-encoding=utf8 (core func $lowered-utf8))
                  (canon lower (func $fi) (memory $mem) string-encoding=latin1+utf16 (core func $lowered-latin1))
                  (canon thread.yield (core func $ty))
                  (canon resource.new $r (core func $rnew))
                  (canon resource.drop $r (core func $rdrop))
                  (canon resource.rep $r (core func $rrep))
                  (canon task.return (result u32) (core func $tr))
                  (canon task.return (core func $tr0))
                  (canon context.get i32 0 (core func $cg))
                  (canon context.get i64 0 (core func $cg64))
                  (canon stream.new $st (core func $sn))
                  (canon stream.read $st async (memory $mem) (core func $sr))
                  (canon stream.cancel-read $st (core func $scr))
                  (canon stream.cancel-read $st async (core func $scr-async))
                  (canon subtask.cancel async (core func $stc))
                  (canon subtask.cancel (core func $stc-sync))
                  (canon waitable-set.wait (memory $mem) (core func $ww))
                  (canon waitable-set.new (core func $wn))
                  (type $lift-ft (func (param "p" u32) (result u32)))
                  (canon lift (core func $f) (func $lifted (type $lift-ft)))
                  (canon lift (core func $f) async (func $lifted-async (type $lift-ft)))
                  (canon lift (core func $f) (post-return $realloc) (func $lifted-post (type $lift-ft)))
                  (canon lift (core func $f) async (callback $realloc) (func $lifted-callback (type $lift-ft)))
                  (component $inner
                    (import "x" (func))
                    (export "y" (func 0)))
                  (instance $ci (instantiate $inner (with "x" (func $af))))
                  (instance $inline (export "a" (func $lifted)) (export "b" (type $rec)))
                  (export "lifted" (func $lifted))
                  (export "typed" (func $lifted) (func (param "p" u32) (result u32)))
                  (export "inst" (instance $ci)))
                """
            let original = try wat2wasm(text, features: features)
            #expect(try reencode(original) == original)
        }

        private func parseFirstSection(
            _ write: (inout ComponentSectionWriter) throws(WatParserError) -> Void
        ) throws -> ComponentParsingPayload? {
            var writer = ComponentSectionWriter()
            try write(&writer)
            var parser = ComponentParser(bytes: writer.finish().output, features: features)
            _ = try parser.parseNext()
            return try parser.parseNext()
        }

        @Test func importDescriptors() throws {
            let imports = [
                ComponentImportDef(name: "v0", externDesc: .value(.eq(valueIndex: 42))),
                ComponentImportDef(name: "v1", externDesc: .value(.type(.primitive(.string)))),
                ComponentImportDef(name: "v2", externDesc: .value(.type(.indexed(ComponentTypeIndex(rawValue: 130))))),
                ComponentImportDef(name: "m", externDesc: .coreModule(typeIndex: 7)),
                ComponentImportDef(name: "r", externDesc: .type(.subResource)),
            ]
            let payload = try parseFirstSection { writer throws(WatParserError) in
                for entry in imports {
                    try writer.appendEntry(.import) { encoder throws(WatParserError) in try encoder.encode(entry) }
                }
            }
            guard case .importSection(let decoded)? = payload, decoded.count == 5 else {
                Issue.record("expected 5 imports, got \(String(describing: payload))")
                return
            }
            #expect(decoded.map(\.name) == ["v0", "v1", "v2", "m", "r"])
            guard case .value(.eq(let valueIndex)) = decoded[0].externDesc else {
                Issue.record("v0: \(decoded[0].externDesc)")
                return
            }
            #expect(valueIndex == 42)
            guard case .value(.type(.inlined(.primitive(.string)))) = decoded[1].externDesc else {
                Issue.record("v1: \(decoded[1].externDesc)")
                return
            }
            guard case .value(.type(.inlined(.index(let typeIndex)))) = decoded[2].externDesc else {
                Issue.record("v2: \(decoded[2].externDesc)")
                return
            }
            #expect(typeIndex.rawValue == 130)
            guard case .coreModule(let moduleTypeIndex) = decoded[3].externDesc else {
                Issue.record("m: \(decoded[3].externDesc)")
                return
            }
            #expect(moduleTypeIndex == 7)
            guard case .type(.subResource) = decoded[4].externDesc else {
                Issue.record("r: \(decoded[4].externDesc)")
                return
            }
        }

        @Test func compositeValueBound() {
            var encoder = Encoder()
            do throws(WatParserError) {
                try encoder.encode(ComponentImportDef(name: "v", externDesc: .value(.type(.list(.primitive(.u8))))))
                Issue.record("expected the encoder to reject a composite value bound")
            } catch {
                #expect(error.message == "a value bound must be a primitive type or a type index")
            }
        }

        @Test func nestedModuleType() {
            var encoder = Encoder()
            let nested = ComponentTypeDef.instance(
                InstanceTypeDecl(declarations: [
                    .coreType(
                        .module(
                            CoreModuleType(declarations: [
                                .type(.module(CoreModuleType(declarations: [])))
                            ])))
                ]))
            do throws(WatParserError) {
                try encoder.encode(nested)
                Issue.record("expected the encoder to reject a module type nested in a module type")
            } catch {
                #expect(error.message == "a module type cannot be nested in a module type")
            }
        }

        @Test func threadBuiltins() throws {
            let builtins: [AsyncCanonicalBuiltin] = [
                AsyncCanonicalBuiltin(opcode: .threadYield, immediates: .cancellableFlag(false)),
                AsyncCanonicalBuiltin(opcode: .threadNewIndirect, immediates: .typeWithTable(1, tableIndex: 2)),
            ]
            let payload = try parseFirstSection { writer throws(WatParserError) in
                for builtin in builtins {
                    try writer.appendEntry(.canon) { encoder throws(WatParserError) in
                        try encoder.encode(CanonicalDefinition.asyncBuiltin(builtin))
                    }
                }
            }
            guard case .canonSection(let decoded)? = payload, decoded.count == 2 else {
                Issue.record("expected 2 canon definitions, got \(String(describing: payload))")
                return
            }
            guard case .asyncBuiltin(let yield) = decoded[0], yield.opcode == .threadYield,
                case .cancellableFlag(false) = yield.immediates
            else {
                Issue.record("thread.yield: \(decoded[0])")
                return
            }
            guard case .asyncBuiltin(let newIndirect) = decoded[1], newIndirect.opcode == .threadNewIndirect,
                case .typeWithTable(1, tableIndex: 2) = newIndirect.immediates
            else {
                Issue.record("thread.new-indirect: \(decoded[1])")
                return
            }
        }
    }
#endif
