#if os(Linux) && arch(x86_64) && canImport(Foundation)
    import Foundation
    import Glibc
    import Testing
    import WAT
    import _CWasmKit
    @testable import WasmKit

    @Suite struct MixedAOTCallTests {
        @Test func catalogInstructionEncodingPreservesKeyIdentity() throws {
            let key = ContinuationCatalogKey(
                parameters: [], results: ["uint32_t"], locals: [], instructions: [0, 1, 0x7f, 0x80, 0xff], entryOffset: 4)
            let encoder = JSONEncoder()
            let legacy = try encoder.encode(key)
            encoder.userInfo[ContinuationCatalogKey.compactEncoding] = true
            let compact = try encoder.encode(key)
            let decoder = JSONDecoder()
            #expect(try decoder.decode(ContinuationCatalogKey.self, from: legacy) == key)
            #expect(try decoder.decode(ContinuationCatalogKey.self, from: compact) == key)
            var malformed = try #require(JSONSerialization.jsonObject(with: compact) as? [String: Any])
            malformed["instructions"] = "0g"
            let data = try JSONSerialization.data(withJSONObject: malformed)
            #expect(throws: DecodingError.self) { try decoder.decode(ContinuationCatalogKey.self, from: data) }
        }

        @Test func indexedCatalogRequiresFullKeyEquality() throws {
            let module = try parseWasm(
                bytes: wat2wasm(
                    """
                    (module
                        (func (export "add") (param i32 i32) (result i32)
                            local.get 0 local.get 1 i32.add)
                        (func (export "sub") (param i32 i32) (result i32)
                            local.get 0 local.get 1 i32.sub))
                    """))
            var source = ""
            let add = try CEmitter(module: module).emitCatalogCandidate(0, symbolPrefix: "wk_continuation") { source += $0 }
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .direct)))
            try withLibrary(source: source, store: store) { path, _ in
                var requests: [UInt64] = []
                let catalog = try ContinuationCatalog(
                    path: path, formatVersion: CEmitter.continuationFormatVersion,
                    possibleBodySizes: Set(add.originalBodySizes)
                ) { hash in
                    // Simulate a bucket that contains both a valid match and a
                    // false positive, independent of the hash function used.
                    if let hash { requests.append(hash) }
                    return [add]
                }
                let result = try module.instantiate(store: store, imports: [:], lazyCatalog: catalog)
                let addFunction = try #require(result.instance.exports[function: "add"])
                let subFunction = try #require(result.instance.exports[function: "sub"])
                #expect(requests.isEmpty)
                #expect(try addFunction([.i32(9), .i32(4)]) == [.i32(13)])
                #expect(try subFunction([.i32(9), .i32(4)]) == [.i32(5)])
                #expect(requests.count == 2)
                #expect(result.activation.installed == 1)
            }
        }

        enum Path: CaseIterable {
            case interpretedToNative
            case nativeToInterpreted
            case typedNative
        }

        @Test(arguments: Path.allCases)
        func linkedFunctionsShareSlots(path: Path) throws {
            let nativeIndex = path == .interpretedToNative ? 0 : 1
            let module = try parseWasm(
                bytes: wat2wasm(
                    """
                    (module
                      (func $sub (export "sub") (param i64 i64) (result i64)
                        local.get 0 local.get 1 i64.sub)
                      (func (export "outer") (param i64 i64 i64) (result i64)
                        local.get 0 local.get 1 call $sub
                        local.get 2 i64.add))
                    """))
            let configuration = EngineConfiguration(threadingModel: .direct)
            let store = Store(engine: Engine(configuration: configuration))
            let instance = try module.instantiate(store: store)
            let outer = try #require(instance.exports[function: "outer"])
            #expect(try outer([.i64(37), .i64(12), .i64(5)]) == [.i64(30)])

            var source = ""
            let (calls, _, _, _) = try CEmitter(module: module).emitContinuationFunction(
                nativeIndex, typedCallees: path == .typedNative ? [0] : []
            ) { source += $0 }
            #expect(calls.count == (path == .interpretedToNative ? 0 : 1))
            #expect(calls.first?.isTyped == (path == .interpretedToNative ? nil : path == .typedNative))
            try withLibrary(source: source, store: store) { _, library in
                let entry = try #require(dlsym(library, "wk_continuation_entry"))
                var slots = [UInt64(UInt(bitPattern: entry))]
                var segment = 0
                for site in calls {
                    guard case .direct(let call) = site else {
                        Issue.record("expected a direct call")
                        return
                    }
                    let resume: CodeSlot
                    if call.isTyped {
                        resume = 0
                    } else {
                        segment += 1
                        let symbol = try #require(dlsym(library, "wk_continuation_resume_\(segment)"))
                        resume = UInt64(UInt(bitPattern: symbol))
                    }
                    slots += try call.link(in: instance, resume: resume)
                }
                slots.append(store.engine.crossInstanceReturnSlot)
                let function = instance.handle.functions[nativeIndex].wasm
                let original = try function.ensureCompiled(store: StoreRef(store))
                // Install the stream only while its trusted test library is loaded.
                let stream = store.allocator.iseqAllocator.allocateInstructions(capacity: slots.count)
                _ = stream.initialize(fromContentsOf: slots)
                function.withValue {
                    $0.code = .compiled(
                        InstructionSequence(
                            instructions: stream, maxStackHeight: original.maxStackHeight,
                            frameInit: (original.frameInitAnchor, original.frameInitOffset),
                            entryOffset: original.entryOffset, parameterSlotCount: original.parameterSlotCount))
                }
                defer { function.withValue { $0.code = .compiled(original) } }
                #expect(instance.handle.functions[nativeIndex].compiledIseq()?.instructions[0] == stream[0])
                #expect(try outer([.i64(37), .i64(12), .i64(5)]) == [.i64(30)])
                #expect(try outer([.i64(12), .i64(37), .i64(5)]) == [.i64(0 &- 20)])
                let sub = try #require(instance.exports[function: "sub"])
                #expect(try sub([.i64(37), .i64(12)]) == [.i64(25)])
            }
        }

        @Test func standaloneResumeCarriesOperandsAcrossCopiedSegments() throws {
            let increments = String(repeating: "call $inc\n", count: 9)
            let module = try parseWasm(
                bytes: wat2wasm(
                    """
                    (module
                        (func $dec (param i32) (result i32) local.get 0 i32.const 1 i32.sub)
                        (func $inc (param i32) (result i32) local.get 0 i32.const 1 i32.add)
                        (func (export "outer") (param i32) (result i32)
                            i32.const 13
                            loop $again
                                local.get 0 call $dec local.tee 0 br_if $again
                            end
                            \(increments)))
                    """))
            let emitter = try CEmitter(module: module)
            var source = ""
            let entry = try emitter.emitCatalogCandidate(
                2, symbolPrefix: "wk_continuation", bindLiterals: true, splitClosedResumes: true
            ) { source += $0 }
            let wrappers = source.components(separatedBy: "WASMKIT_TC_CC void wk_continuation_resume_").dropFirst()
            let branchBack = try #require(wrappers.first)
            let closed = try #require(wrappers.dropFirst().first)
            #expect(!branchBack.contains("return wk_continuation_body("))
            #expect(branchBack.contains("goto L1;"))
            #expect(branchBack.contains("L1:;"))
            #expect(!closed.contains("return wk_continuation_body("))

            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .direct)))
            try withLibrary(source: source, store: store) { path, _ in
                let catalog = try ContinuationCatalog(
                    path: path, formatVersion: CEmitter.continuationFormatVersion, entries: [entry])
                let activated = try module.instantiate(store: store, imports: [:], catalog: catalog)
                #expect(activated.nativeFunctionCount == 1)
                let outer = try #require(activated.instance.exports[function: "outer"])
                #expect(try outer([.i32(1)]) == [.i32(22)])
                #expect(try outer([.i32(3)]) == [.i32(22)])
            }
        }

        @Test func standaloneResumeSeparatesIndependentBranchGroups() throws {
            let increments = String(repeating: "call $inc\n", count: 7)
            let branchGroup = """
                block $done
                    block $third
                        block $second
                            block $first
                                local.get 0 br_table $first $second $third $done
                            end
                            local.get 0 call $inc local.set 0
                        end
                        local.get 0 call $inc local.set 0
                    end
                    local.get 0 call $inc local.set 0
                end
                """
            let module = try parseWasm(
                bytes: wat2wasm(
                    """
                    (module
                        (func $inc (param i32) (result i32) local.get 0 i32.const 1 i32.add)
                        (func (export "outer") (param i32) (result i32)
                            \(branchGroup)
                            local.get 0 call $inc local.set 0
                            \(branchGroup)
                            local.get 0 \(increments)))
                    """))
            var source = ""
            let entry = try CEmitter(module: module).emitCatalogCandidate(
                1, symbolPrefix: "wk_continuation", splitClosedResumes: true
            ) { source += $0 }
            let entryBody = try #require(source.components(separatedBy: "WASMKIT_TC_CC void wk_continuation_entry(").last)
            let wrapper = try #require(entryBody.components(separatedBy: "WASMKIT_TC_CC void wk_continuation_resume_").first)
            #expect(wrapper.contains("return wk_continuation_body("))
            let groups = source.components(separatedBy: "static WASMKIT_TC_CC void wk_continuation_body_group_1(")
            #expect(groups.count == 2)
            #expect(!(try #require(groups.first)).contains("case 4: goto WK_RESUME_4;"))
            #expect((try #require(groups.last)).contains("case 4: goto WK_RESUME_4;"))
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .direct)))
            try withLibrary(source: source, store: store) { path, _ in
                let catalog = try ContinuationCatalog(
                    path: path, formatVersion: CEmitter.continuationFormatVersion, entries: [entry])
                let bound = try module.instantiate(store: store, imports: [:], catalog: catalog)
                #expect(bound.nativeFunctionCount == 1)
                let outer = try #require(bound.instance.exports[function: "outer"])
                for input: UInt32 in 0..<4 {
                    #expect(try outer([.i32(input)]) == [.i32(11)])
                }
                #expect(try outer([.i32(4)]) == [.i32(12)])
            }
        }

        @Test func catalogMatchesRenumberedDependenciesAcrossInstances() throws {
            func makeModule(prefix: String, operation: String) throws -> Module {
                try parseWasm(
                    bytes: wat2wasm(
                        """
                        (module
                            \(prefix)
                            (func $sub (param i64 i64) (result i64)
                                local.get 0 local.get 1 \(operation))
                            (func (export "outer") (param i64 i64 i64) (result i64)
                                local.get 0 local.get 1 call $sub
                                local.get 2 i64.add))
                        """))
            }
            let training = try makeModule(prefix: "", operation: "i64.sub")
            // Renumber the callee past the one-byte function-index range.
            let padding = String(repeating: "(func)\n", count: 130)
            let renumbered = try makeModule(prefix: padding, operation: "i64.sub")
            let changed = try makeModule(prefix: padding, operation: "i64.add")
            var source = ""
            let emitter = try CEmitter(module: training)
            var eligibility: [UInt32: Bool] = [:]
            let leaves = try emitter.inlineableContinuationCallees(of: 1, eligibility: &eligibility)
            #expect(leaves == [0])
            let candidate = try emitter.emitCatalogCandidate(
                1, symbolPrefix: "wk_continuation", typedCallees: leaves
            ) { source += $0 }
            let generic = try emitter.emitCatalogCandidate(1, symbolPrefix: "wk_generic") { source += $0 }
            #expect(candidate.hasTypedCalls)
            #expect(!generic.hasTypedCalls)
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .direct)))
            try withLibrary(source: source, store: store) { path, _ in
                let catalog = try ContinuationCatalog(
                    path: path, formatVersion: CEmitter.continuationFormatVersion, entries: [candidate])
                let first = try training.instantiate(store: store, imports: [:], catalog: catalog)
                let second = try renumbered.instantiate(store: store, imports: [:], catalog: catalog)
                let fallback = try changed.instantiate(store: store, imports: [:], catalog: catalog)
                #expect(first.nativeFunctionCount == 1)
                #expect(second.nativeFunctionCount == 1)
                #expect(fallback.nativeFunctionCount == 0)
                #expect(fallback.catalogFallbackCount == 1)
                let firstEntry = try #require(first.instance.handle.functions[1].compiledIseq()?.instructions[0])
                #expect(second.instance.handle.functions[131].compiledIseq()?.instructions[0] == firstEntry)
                let firstOuter = try #require(first.instance.exports[function: "outer"])
                let secondOuter = try #require(second.instance.exports[function: "outer"])
                let fallbackOuter = try #require(fallback.instance.exports[function: "outer"])
                #expect(try firstOuter([.i64(37), .i64(12), .i64(5)]) == [.i64(30)])
                #expect(try secondOuter([.i64(37), .i64(12), .i64(6)]) == [.i64(31)])
                #expect(try fallbackOuter([.i64(37), .i64(12), .i64(5)]) == [.i64(54)])

                let withGeneric = try ContinuationCatalog(
                    path: path, formatVersion: CEmitter.continuationFormatVersion, entries: [candidate, generic])
                let genericFallback = try changed.instantiate(store: store, imports: [:], lazyCatalog: withGeneric)
                let genericOuter = try #require(genericFallback.instance.exports[function: "outer"])
                #expect(try genericOuter([.i64(37), .i64(12), .i64(5)]) == [.i64(54)])
                #expect(genericFallback.activation.installed == 1)
            }
        }

        @Test(arguments: [1, 17])
        func catalogUsesTheTargetsFrameLayoutForInterpretedCallees(localCount: Int) throws {
            func makeModule(locals: String, body: String) throws -> Module {
                try parseWasm(
                    bytes: wat2wasm(
                        """
                        (module
                          (func $inner (param i32) (result i32) \(locals) \(body))
                          (func (export "outer") (param i32 i32) (result i32)
                            local.get 1 local.get 0 call $inner i32.add))
                        """))
            }
            let donor = try makeModule(locals: "", body: "local.get 0")
            let locals = String(repeating: "i32 ", count: localCount)
            let target = try makeModule(locals: "(local \(locals))", body: "local.get 0 local.get 1 i32.add i32.const 1 i32.add")
            var source = ""
            let entry = try CEmitter(module: donor).emitCatalogCandidate(1, symbolPrefix: "wk_continuation") { source += $0 }
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .direct)))
            try withLibrary(source: source, store: store) { path, _ in
                let catalog = try ContinuationCatalog(path: path, formatVersion: CEmitter.continuationFormatVersion, entries: [entry])
                let accelerated = try target.instantiate(store: store, imports: [:], catalog: catalog)
                #expect(accelerated.nativeFunctionCount == 1)
                let callee = try #require(accelerated.instance.handle.functions[0].compiledIseq())
                let donorCode = donor.functions[0]
                let donorOffset = StackLayout.entryOffset(type: donorCode.type, localSlotCount: 0, codeSize: donorCode.code.expression.count)
                #expect(callee.entryOffset != donorOffset)
                #expect(callee.hasSmallFrameInit == (localCount == 1))
                let caller = try #require(accelerated.instance.handle.functions[1].compiledIseq())
                #expect((caller.instructions[4] == .max) == (localCount == 17))
                let call = try #require(accelerated.instance.exports[function: "outer"])
                #expect(try call([.i32(4), .i32(5)]) == [.i32(10)])
            }
        }

        @Test func catalogRelinksGlobalsWithoutSharingTheirValues() throws {
            func makeModule(prefix: String, initial: Int, unusedType: String) throws -> Module {
                try parseWasm(
                    bytes: wat2wasm(
                        """
                        (module
                          \(prefix)
                          (global $value (mut i32) (i32.const \(initial)))
                          (global $unused \(unusedType) (\(unusedType).const 0))
                          (func $identity (param i32) (result i32) local.get 0)
                          (func (export "update") (param i32) (result i32)
                            global.get $value local.get 0 i32.add call $identity
                            global.set $value global.get $value)
                          (func (export "discard") (result i32)
                            global.get $unused drop i32.const 17))
                        """))
            }
            let training = try makeModule(prefix: "", initial: 6, unusedType: "i32")
            let target = try makeModule(prefix: "(global i64 (i64.const 0))", initial: 41, unusedType: "i64")
            let emitter = try CEmitter(module: training)
            var source = ""
            let update = try emitter.emitCatalogCandidate(1, symbolPrefix: "wk_continuation") { source += $0 }
            let discard = try emitter.emitCatalogCandidate(2, symbolPrefix: "wk_discard") { source += $0 }
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .direct)))
            try withLibrary(source: source, store: store) { path, _ in
                let catalog = try ContinuationCatalog(
                    path: path, formatVersion: CEmitter.continuationFormatVersion, entries: [update, discard])
                let first = try target.instantiate(store: store, imports: [:], lazyCatalog: catalog)
                let second = try target.instantiate(store: store, imports: [:], catalog: catalog)
                #expect(second.nativeFunctionCount == 1)
                #expect(second.catalogFallbackCount == 1)
                let firstUpdate = try #require(first.instance.exports[function: "update"])
                let secondUpdate = try #require(second.instance.exports[function: "update"])
                let firstDiscard = try #require(first.instance.exports[function: "discard"])
                #expect(try firstUpdate([.i32(2)]) == [.i32(43)])
                #expect(try firstUpdate([.i32(1)]) == [.i32(44)])
                #expect(try secondUpdate([.i32(1)]) == [.i32(42)])
                #expect(try firstDiscard([]) == [.i32(17)])
                #expect(first.activation.installed == 1)
                #expect(first.activation.rejected == 1)
            }
        }

        @Test(arguments: [false, true])
        func lazyCatalogOnlyBindsEnteredFunctions(nativeRegions: Bool) throws {
            let module = try parseWasm(
                bytes: wat2wasm(
                    """
                    (module
                      (memory 1)
                      (func $load (param i32) (result i32) local.get 0 i32.load8_u)
                      (func $unused (param i32) (result i32) local.get 0 i32.const 9 i32.add)
                      (func (export "outer") (param i32 i32) (result i32)
                        local.get 0 local.get 1 i32.store8
                        local.get 0 call $load
                        local.get 0 call $load i32.add)
                      (func (export "writePair") (param i32 i32 i32)
                        local.get 0 local.get 1 i32.store
                        local.get 0 local.get 2 i32.store offset=4))
                    """))
            let emitter = try CEmitter(module: module)
            var source = ""
            let entries = try ["wk_continuation", "wk_unused", "wk_outer"].enumerated().map { index, name in
                try emitter.emitCatalogCandidate(index, symbolPrefix: name) { source += $0 }
            }
            var configuration = EngineConfiguration(threadingModel: .direct)
            configuration.nativeRegions = nativeRegions
            let store = Store(engine: Engine(configuration: configuration))
            try withLibrary(source: source, store: store) { path, _ in
                let catalog = try ContinuationCatalog(path: path, formatVersion: CEmitter.continuationFormatVersion, entries: entries)
                let accelerated = try module.instantiate(store: store, imports: [:], lazyCatalog: catalog)
                #expect(accelerated.activation.installed == 0)
                #expect(accelerated.instance.handle.functions[0].compiledIseq() == nil)
                let call = try #require(accelerated.instance.exports[function: "outer"])
                #expect(try call([.i32(65535), .i32(5)]) == [.i32(10)])
                let inner = try #require(accelerated.instance.handle.functions[0].compiledIseq())
                let outer = try #require(accelerated.instance.handle.functions[2].compiledIseq())
                #expect(outer.instructions[4] == UInt64(UInt(bitPattern: inner.baseAddress)))
                #expect(store.pendingCatalogCalls.isEmpty)
                #expect(try call([.i32(65535), .i32(7)]) == [.i32(14)])
                #expect(throws: Trap.self) { try call([.i32(65536), .i32(7)]) }
                let writePair = try #require(accelerated.instance.exports[function: "writePair"])
                _ = try writePair([.i32(65528), .i32(17), .i32(23)])
                let writer = try #require(accelerated.instance.handle.functions[3].compiledIseq())
                let pairHead = Instruction.nativeI32StorePair(.init(pointer: .zero, value: .zero, offset: 0))
                    .headSlot(threadingModel: .direct)
                #expect(writer.instructions.contains(pairHead) == nativeRegions)
                #expect(try call([.i32(65535), .i32(9)]) == [.i32(18)])
                #expect(accelerated.activation.installed == 2)
                #expect(accelerated.instance.handle.functions[1].compiledIseq() == nil)
            }
        }

        @Test func catalogLinksCallsBetweenNativeEntries() throws {
            let module = try parseWasm(
                bytes: wat2wasm(
                    """
                    (module
                      (func $add (param i32 i32) (result i32) local.get 0 local.get 1 i32.add)
                      (func (export "outer") (param i32 i32 i32) (result i32)
                        local.get 0 local.get 1 call $add local.get 2 i32.add))
                    """))
            let emitter = try CEmitter(module: module)
            var source = ""
            let first = try emitter.emitCatalogCandidate(0, symbolPrefix: "wk_continuation") { source += $0 }
            let second = try emitter.emitCatalogCandidate(1, symbolPrefix: "wk_outer") { source += $0 }
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .direct)))
            try withLibrary(source: source, store: store) { path, _ in
                let catalog = try ContinuationCatalog(path: path, formatVersion: CEmitter.continuationFormatVersion, entries: [first, second])
                let accelerated = try module.instantiate(store: store, imports: [:], catalog: catalog)
                #expect(accelerated.nativeFunctionCount == 2)
                let inner = try #require(accelerated.instance.handle.functions[0].compiledIseq())
                let outer = try #require(accelerated.instance.handle.functions[1].compiledIseq())
                #expect(inner.frameInit.isEmpty)
                #expect(outer.instructions[3] == UInt64(UInt(bitPattern: inner.baseAddress)))
                let call = try #require(accelerated.instance.exports[function: "outer"])
                #expect(try call([.i32(4), .i32(5), .i32(6)]) == [.i32(15)])
            }
        }

        @Test func catalogResumesCallsAcrossBranchesAndLoops() throws {
            let module = try parseWasm(
                bytes: wat2wasm(
                    """
                    (module
                      (memory 1)
                      (func $increment (param i32) (result i32) local.get 0 i32.const 1 i32.add)
                      (func $double (param i32) (result i32) local.get 0 local.get 0 i32.add)
                      (func (export "outer") (param i32 i32) (result i32) (local i32)
                        block
                          loop
                            local.get 0 i32.eqz br_if 1
                            local.get 2 call $increment local.set 2
                            local.get 0 i32.const 1 i32.sub local.set 0
                            br 0
                          end
                        end
                        local.get 1 local.get 2 i32.store8
                        local.get 1 i32.load8_u
                        if (result i32)
                          i32.const 10 local.get 2 call $increment call $double i32.add
                        else
                          i32.const 17
                        end))
                    """))
            var source = ""
            let entry = try CEmitter(module: module).emitCatalogCandidate(2, symbolPrefix: "wk_continuation", typedCallees: [1]) { source += $0 }
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .direct)))
            try withLibrary(source: source, store: store) { path, _ in
                let catalog = try ContinuationCatalog(path: path, formatVersion: CEmitter.continuationFormatVersion, entries: [entry])
                let accelerated = try module.instantiate(store: store, imports: [:], catalog: catalog)
                #expect(accelerated.nativeFunctionCount == 1)
                for instance in [try module.instantiate(store: store), accelerated.instance] {
                    let call = try #require(instance.exports[function: "outer"])
                    #expect(try call([.i32(0), .i32(65535)]) == [.i32(17)])
                    #expect(try call([.i32(4), .i32(65535)]) == [.i32(20)])
                    #expect(throws: Trap.self) { try call([.i32(4), .i32(65536)]) }
                }
            }
        }

        @Test func catalogMemoryAccessUsesGuestStateAndTraps() throws {
            let module = try parseWasm(
                bytes: wat2wasm(
                    """
                    (module
                      (memory 1)
                      (func $identity (param i32) (result i32) (local i32)
                        local.get 0 local.get 1 i32.add)
                      (func (export "readOrWrite") (param i32 i32 i32) (result i32)
                        local.get 2
                        if
                          local.get 0 local.get 1 i32.store8
                        end
                        local.get 0 i32.load8_s)
                      (func (export "writeThenRead") (param i32 i32 i32) (result i32)
                        local.get 0 local.get 1 i32.store8
                        local.get 2 call $identity i32.load8_u)
                      (func (export "largeOffset") (param i32) (result i32)
                        local.get 0 i32.load8_u offset=4294967295)
                      (func (export "copy") (param i32 i32 i32)
                        local.get 0 local.get 1 local.get 2 memory.copy)
                      (func (export "fill") (param i32 i32 i32)
                        local.get 0 local.get 1 local.get 2 memory.fill))
                    """))
            let emitter = try CEmitter(module: module)
            var source = ""
            let entries = try (1...5).map { index in
                try emitter.emitCatalogCandidate(index, symbolPrefix: index == 1 ? "wk_continuation" : "wk_memory_\(index)") { source += $0 }
            }
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .direct)))
            try withLibrary(source: source, store: store) { path, _ in
                let catalog = try ContinuationCatalog(path: path, formatVersion: CEmitter.continuationFormatVersion, entries: entries)
                let accelerated = try module.instantiate(store: store, imports: [:], catalog: catalog)
                #expect(accelerated.nativeFunctionCount == 5)
                let callee = try #require(accelerated.instance.handle.functions[0].compiledIseq())
                #expect(!callee.frameInit.isEmpty)
                for instance in [try module.instantiate(store: store), accelerated.instance] {
                    let access = try #require(instance.exports[function: "readOrWrite"])
                    let resumed = try #require(instance.exports[function: "writeThenRead"])
                    let largeOffset = try #require(instance.exports[function: "largeOffset"])
                    let copy = try #require(instance.exports[function: "copy"])
                    let fill = try #require(instance.exports[function: "fill"])
                    #expect(try access([.i32(65535), .i32(255), .i32(1)]) == [.i32(.max)])
                    #expect(try resumed([.i32(6), .i32(17), .i32(65535)]) == [.i32(255)])
                    #expect(throws: Trap.self) { try resumed([.i32(6), .i32(33), .i32(65536)]) }
                    #expect(try access([.i32(6), .i32(0), .i32(0)]) == [.i32(33)])
                    #expect(throws: Trap.self) { try largeOffset([.i32(1)]) }
                    _ = try fill([.i32(7), .i32(258), .i32(2)])
                    _ = try copy([.i32(7), .i32(6), .i32(2)])
                    #expect(try access([.i32(8), .i32(0), .i32(0)]) == [.i32(2)])
                    _ = try copy([.i32(65536), .i32(65536), .i32(0)])
                    #expect(throws: Trap.self) { try copy([.i32(65537), .i32(0), .i32(0)]) }
                    #expect(throws: Trap.self) { try fill([.i32(65535), .i32(0), .i32(2)]) }
                    #expect(try access([.i32(65535), .i32(0), .i32(0)]) == [.i32(.max)])
                }
            }
        }

        @Test func catalogLeafInitializesLocalsWithoutCopyingAFrameImage() throws {
            let module = try parseWasm(
                bytes: wat2wasm(
                    """
                    (module
                      (global (mut i64) (i64.const 0))
                      (func (export "leaf") (result i64)
                        i64.const 1099511627776 global.set 0 global.get 0)
                      (func (export "readLocal") (result i64) (local i64)
                        local.get 0
                        i64.const 1099511627776 local.set 0))
                    """))
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .direct)))
            let interpreted = try module.instantiate(store: store)
            let interpretedLeaf = try #require(interpreted.exports[function: "leaf"])
            #expect(try interpretedLeaf([]) == [.i64(1 << 40)])
            let leafFrame = try #require(interpreted.handle.functions[0].compiledIseq())
            #expect(!leafFrame.frameInit.isEmpty)
            var source = ""
            let emitter = try CEmitter(module: module)
            let leaf = try emitter.emitCatalogCandidate(0, symbolPrefix: "wk_continuation") { source += $0 }
            let local = try emitter.emitCatalogCandidate(1, symbolPrefix: "wk_local") { source += $0 }
            try withLibrary(source: source, store: store) { path, _ in
                let catalog = try ContinuationCatalog(path: path, formatVersion: CEmitter.continuationFormatVersion, entries: [leaf, local])
                let result = try module.instantiate(store: store, imports: [:], lazyCatalog: catalog)
                let nativeLeaf = try #require(result.instance.exports[function: "leaf"])
                let readLocal = try #require(result.instance.exports[function: "readLocal"])
                #expect(try nativeLeaf([]) == [.i64(1 << 40)])
                #expect(try readLocal([]) == [.i64(0)])
                #expect(try readLocal([]) == [.i64(0)])
                let installedLeaf = try #require(result.instance.handle.functions[0].compiledIseq())
                let installedLocal = try #require(result.instance.handle.functions[1].compiledIseq())
                #expect(result.activation.installed == 2)
                #expect(installedLeaf.frameInit.isEmpty)
                #expect(installedLeaf.entryOffset == leafFrame.entryOffset)
                #expect(installedLocal.frameInit.isEmpty)
            }
        }

        @Test func catalogBindsIntegerLiteralsAndTheTargetFrame() throws {
            func guest(i32: Int, i64: Int64, operation: String = "i64.add") throws -> Module {
                let padding = String(repeating: "i32.const \(i32) drop\n", count: 45)
                let calleePadding = String(repeating: "nop\n", count: i32 == 1 ? 0 : 160)
                return try parseWasm(
                    bytes: wat2wasm(
                        """
                        (module
                          (func $id (param i64) (result i64) (local i64 i64 i64 i64 i64)
                            \(calleePadding)
                            local.get 0 local.get 5 i64.add
                            local.get 0 local.set 5)
                          (func (export "run") (param i64 i32) (result i64) (local i64)
                            \(padding)
                            local.get 0 i64.const \(i64) \(operation) call $id
                            local.set 2
                            local.get 2 local.get 1 i32.const \(i32) i32.add
                            i64.extend_i32_u i64.add call $id))
                        """))
            }
            let donor = try guest(i32: 1, i64: 1)
            let target = try guest(i32: -1000, i64: 1 << 40)
            let changed = try guest(i32: -1000, i64: 1 << 40, operation: "i64.sub")
            let donorKey = try ContinuationCatalogKey.describe(donor.functions[1]).key
            let targetKey = try ContinuationCatalogKey.describe(target.functions[1]).key
            #expect(donorKey.entryOffset != targetKey.entryOffset)
            var source = ""
            let entry = try CEmitter(module: donor).emitCatalogCandidate(1, symbolPrefix: "wk_continuation", bindLiterals: true) { source += $0 }
            #expect(!source.contains("wk_continuation_body"))
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .direct)))
            try withLibrary(source: source, store: store) { path, _ in
                let catalog = try ContinuationCatalog(path: path, formatVersion: CEmitter.continuationFormatVersion, entries: [entry])
                let accelerated = try target.instantiate(store: store, imports: [:], lazyCatalog: catalog)
                let originalLiterals = try donor.instantiate(store: store, imports: [:], lazyCatalog: catalog)
                let fallback = try changed.instantiate(store: store, imports: [:], lazyCatalog: catalog)
                let first = try #require(accelerated.instance.exports[function: "run"])
                let original = try #require(originalLiterals.instance.exports[function: "run"])
                let second = try #require(fallback.instance.exports[function: "run"])
                let reference = try #require(changed.instantiate(store: store).exports[function: "run"])
                #expect(try first([.i64(5), .i32(1001)]) == [.i64((1 << 40) + 6)])
                let callerSequence = try #require(accelerated.instance.handle.functions[1].compiledIseq())
                let calleeSequence = try #require(accelerated.instance.handle.functions[0].compiledIseq())
                #expect(calleeSequence.frameInit.count == 5)
                let callHead = 4 + (entry.literalCount ?? 0)
                #expect(callerSequence.instructions[callHead] == CodeSlot(UInt(bitPattern: calleeSequence.baseAddress)))
                #expect(try original([.i64(5), .i32(1001)]) == [.i64(1008)])
                #expect(try first([.i64(5), .i32(1001)]) == [.i64((1 << 40) + 6)])
                #expect(try second([.i64(5), .i32(1001)]) == reference([.i64(5), .i32(1001)]))
                #expect(accelerated.activation.installed == 1)
                #expect(originalLiterals.activation.installed == 1)
                #expect(fallback.activation.installed == 0)
            }
        }

        @Test func catalogIndirectCallUsesTheTargetTableAndTraps() throws {
            func guest(extraType: String, addend: Int) throws -> Module {
                try parseWasm(
                    bytes: wat2wasm(
                        """
                        (module
                          \(extraType)
                          (type $signature (func (param i32) (result i32)))
                          (table 3 funcref)
                          (elem (i32.const 0) $match $mismatch)
                          (func $match (type $signature) local.get 0 i32.const \(addend) i32.add)
                          (func $mismatch (param i64) (result i64) local.get 0)
                          (func (export "dispatch") (param i32) (result i32)
                            i32.const 42
                            local.get 0 i32.const 4 i32.xor
                            call_indirect (type $signature)
                            i32.const 2 i32.add))
                        """))
            }
            let training = try guest(extraType: "", addend: 1)
            let target = try guest(extraType: "(type (func (param f32)))", addend: 3)
            var source = ""
            let entry = try CEmitter(module: training).emitCatalogCandidate(2, symbolPrefix: "wk_continuation") { source += $0 }
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .direct)))
            try withLibrary(source: source, store: store) { path, _ in
                let catalog = try ContinuationCatalog(path: path, formatVersion: CEmitter.continuationFormatVersion, entries: [entry])
                let result = try target.instantiate(store: store, imports: [:], lazyCatalog: catalog)
                let dispatch = try #require(result.instance.exports[function: "dispatch"])
                let reference = try #require(target.instantiate(store: store).exports[function: "dispatch"])
                #expect(try dispatch([.i32(4)]) == [.i32(47)])
                #expect(result.activation.installed == 1)
                for index in UInt32(5)...7 {
                    let expected = try #require(#expect(throws: Trap.self) { try reference([.i32(index)]) })
                    let actual = try #require(#expect(throws: Trap.self) { try dispatch([.i32(index)]) })
                    #expect(expected.reason.description == actual.reason.description)
                }
            }
        }

        @Test(arguments: [false, true])
        func catalogUnreachableAfterResumePreservesGuestEffects(splitClosedResumes: Bool) throws {
            let module = try parseWasm(
                bytes: wat2wasm(
                    """
                    (module
                      (memory (export "memory") 1)
                      (func $identity (param i32) (result i32) local.get 0)
                      (func (export "write") (param i32) (result i32)
                        i32.const 0 i32.const 19 i32.store8
                        local.get 0 call $identity
                        if unreachable end
                        i32.const 0 i32.load8_u))
                    """))
            var source = ""
            let entry = try CEmitter(module: module).emitCatalogCandidate(
                1, symbolPrefix: "wk_continuation", splitClosedResumes: splitClosedResumes
            ) { source += $0 }
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .direct)))
            try withLibrary(source: source, store: store) { path, _ in
                let catalog = try ContinuationCatalog(path: path, formatVersion: CEmitter.continuationFormatVersion, entries: [entry])
                let result = try module.instantiate(store: store, imports: [:], lazyCatalog: catalog)
                let write = try #require(result.instance.exports[function: "write"])
                let memory = try #require(result.instance.exports[memory: "memory"])
                do {
                    _ = try write([.i32(1)])
                    Issue.record("expected the native continuation to trap")
                } catch let trap as Trap {
                    guard case .unreachable = trap.reason else { throw trap }
                }
                #expect(result.activation.installed == 1)
                try memory.withUnsafeBufferPointer(offset: 0, count: 1) {
                    #expect($0.first == 19)
                }
                #expect(try write([.i32(0)]) == [.i32(19)])
            }
        }

        @Test func catalogEntryPreservesGuestBacktraceAcrossAnInterpretedCaller() throws {
            let module = try parseWasm(bytes: wat2wasm("""
                (module
                  (memory (export "memory") 1)
                  (func $inner (param i32) (result i32)
                    i32.const 0 local.get 0 i32.store
                    local.get 0 i32.const 2 i32.eq
                    if unreachable end
                    local.get 0 i32.const 17 i32.add)
                  (func $outer (export "run") (param i32) (result i32)
                    local.get 0 call $inner i32.const 3 i32.mul))
                """, options: .init(nameSection: true)))
            let engine = Engine(configuration: EngineConfiguration(threadingModel: .direct))
            var source = ""
            let candidate = try CEmitter(module: module).emitCatalogCandidate(0, symbolPrefix: "wk_continuation") {
                source += $0
            }
            let store = Store(engine: engine)
            try withLibrary(source: source, store: store) { path, _ in
                let catalog = try ContinuationCatalog(
                    path: path, formatVersion: CEmitter.continuationFormatVersion, entries: [candidate])
                let vm = try module.instantiate(store: Store(engine: engine))
                let mixed = try module.instantiate(store: store, imports: [:], lazyCatalog: catalog)
                func trapFrames(_ instance: Instance) throws -> [String?] {
                    let run = try #require(instance.exports[function: "run"])
                    let memory = try #require(instance.exports[memory: "memory"])
                    #expect(try run([.i32(1)]) == [.i32(54)])
                    let trap = try #require(#expect(throws: Trap.self) { try run([.i32(2)]) })
                    guard case .unreachable = trap.reason else { throw trap }
                    try memory.withUnsafeBufferPointer(offset: 0, count: 1) {
                        #expect($0.first == 2)
                    }
                    #expect(try run([.i32(3)]) == [.i32(60)])
                    return try #require(trap.backtrace).symbols.map(\.name)
                }
                let expected = try trapFrames(vm)
                #expect(expected == ["inner", "outer"])
                #expect(try trapFrames(mixed.instance) == expected)
                #expect(mixed.activation.installed == 1)
            }
        }

        @Test func interpretedTrapKeepsEffectsAndSkipsTheCompiledContinuation() throws {
            let module = try parseWasm(
                bytes: wat2wasm(
                    """
                    (module
                      (memory (export "memory") 1)
                      (func $write (param i32 i32)
                        local.get 0 local.get 1 i32.store)
                      (func $fail (param i32 i32)
                        local.get 0 local.get 1 call $write unreachable)
                      (func (export "outer") (param i32 i32 i32)
                        local.get 0 local.get 1 call $fail
                        local.get 0 local.get 2 call $write))
                    """))
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .direct)))
            var source = ""
            let candidate = try CEmitter(module: module).emitCatalogCandidate(
                2, symbolPrefix: "wk_continuation"
            ) { source += $0 }
            try withLibrary(source: source, store: store) { path, _ in
                let catalog = try ContinuationCatalog(
                    path: path, formatVersion: CEmitter.continuationFormatVersion, entries: [candidate])
                let result = try module.instantiate(store: store, imports: [:], catalog: catalog)
                try #require(result.nativeFunctionCount == 1)
                let outer = try #require(result.instance.exports[function: "outer"])
                let memory = try #require(result.instance.exports[memory: "memory"])
                do {
                    _ = try outer([.i32(0), .i32(37), .i32(99)])
                    Issue.record("expected the interpreted callee to trap")
                } catch let trap as Trap {
                    guard case .unreachable = trap.reason else { throw trap }
                }
                try memory.withUnsafeBufferPointer(offset: 0, count: 4) {
                    #expect(Array($0) == [37, 0, 0, 0])
                }

                let frame = try #require(result.instance.handle.functions[2].compiledIseq())
                let capacity = StackLayout.numberOfSavingSlots + frame.entryOffset + frame.maxStackHeight + 1
                let smallStore = Store(
                    engine: Engine(
                        configuration: EngineConfiguration(
                            threadingModel: .direct, stackSize: capacity * MemoryLayout<StackSlot>.stride)))
                let small = try module.instantiate(store: smallStore, imports: [:], catalog: catalog)
                try #require(small.nativeFunctionCount == 1)
                let limited = try #require(small.instance.exports[function: "outer"])
                do {
                    _ = try limited([.i32(0), .i32(37), .i32(99)])
                    Issue.record("expected the compiled caller to protect the guest stack")
                } catch let trap as Trap {
                    guard case .callStackExhausted = trap.reason else { throw trap }
                }
                let untouched = try #require(small.instance.exports[memory: "memory"])
                try untouched.withUnsafeBufferPointer(offset: 0, count: 4) {
                    #expect(Array($0) == [0, 0, 0, 0])
                }
            }
        }

        @Test(arguments: ["i32", "i64"], ["div_s", "div_u", "rem_s", "rem_u"])
        func catalogChecksIntegerDivisionAfterResume(width: String, operation: String) throws {
            let module = try parseWasm(
                bytes: wat2wasm(
                    """
                    (module
                      (func $identity (param \(width)) (result \(width)) local.get 0)
                      (func (export "arithmetic") (param \(width) \(width)) (result \(width))
                        local.get 0 local.get 1 call $identity \(width).\(operation)))
                    """))
            let emitter = try CEmitter(module: module)
            var source = ""
            let entry = try emitter.emitCatalogCandidate(1, symbolPrefix: "wk_continuation") { source += $0 }
            #expect(entry.usesIntegerTraps == true)
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .direct)))
            let reference = try #require(module.instantiate(store: store).exports[function: "arithmetic"])
            let inputs: [[Value]] =
                width == "i32"
                ? [[.i32(19), .i32(3)], [.i32(.max - 18), .i32(3)], [.i32(1 << 31), .i32(.max)], [.i32(19), .i32(0)]]
                : [[.i64(19), .i64(3)], [.i64(.max - 18), .i64(3)], [.i64(1 << 63), .i64(.max)], [.i64(19), .i64(0)]]
            try withLibrary(source: source, store: store) { path, _ in
                let catalog = try ContinuationCatalog(
                    path: path, formatVersion: CEmitter.continuationFormatVersion, entries: [entry])
                let result = try module.instantiate(store: store, imports: [:], catalog: catalog)
                #expect(result.nativeFunctionCount == 1)
                let function = try #require(result.instance.exports[function: "arithmetic"])
                for input in inputs {
                    let expected: [Value]
                    do {
                        expected = try reference(input)
                    } catch let trap as Trap {
                        let actual = try #require(#expect(throws: Trap.self) { try function(input) })
                        #expect(actual.reason.description == trap.reason.description)
                        continue
                    }
                    #expect(try function(input) == expected)
                }
                #expect(try function(inputs[0]) == reference(inputs[0]))
            }
        }

        private func withLibrary(source: String, store: Store, body: (String, UnsafeMutableRawPointer) throws -> Void) throws {
            let manager = FileManager.default
            let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try manager.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? manager.removeItem(at: directory) }
            let file = directory.appendingPathComponent("function.c")
            let library = directory.appendingPathComponent("function.so")
            try source.write(to: file, atomically: true, encoding: .utf8)
            let root = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let convention = wasmkit_tc_calling_convention()
            let conventionFlag = convention == 1 ? "swiftasynccc" : "musttail"
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [
                "clang", "-O3", "-shared", "-fPIC", "-Werror", "-DWASMKIT_TC_USE=\(conventionFlag)",
                "-I", root.appendingPathComponent("Sources/_CWasmKit/include").path,
                file.path, "-o", library.path,
            ]
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
            let handle = try #require(dlopen(library.path, RTLD_NOW | RTLD_LOCAL))
            defer { dlclose(handle) }
            let abiSymbol = try #require(dlsym(handle, "wk_continuation_abi"))
            let abi = unsafeBitCast(abiSymbol, to: (@convention(c) () -> UInt32).self)
            try #require(abi() == convention)
            let offsetSymbol = try #require(dlsym(handle, "wk_continuation_stack_end_offset"))
            let offset = unsafeBitCast(offsetSymbol, to: (@convention(c) () -> UInt32).self)
            try #require(Int(offset()) == Execution.continuationStackEndOffset(store: store))
            try body(library.path, handle)
        }
    }
#endif
