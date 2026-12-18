#if os(Linux) && arch(x86_64) && canImport(Foundation)
    import Foundation
    import Glibc
    import Testing
    import WAT
    import _CWasmKit
    @testable import WasmKit

    @Suite struct MixedAOTCallTests {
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
            let calls = try CEmitter(module: module).emitContinuationFunction(
                nativeIndex, typedCallees: path == .typedNative ? [0] : []
            ) { source += $0 }
            #expect(calls.count == (path == .interpretedToNative ? 0 : 1))
            #expect(calls.first?.isTyped == (path == .interpretedToNative ? nil : path == .typedNative))
            try withLibrary(source: source, store: store) { _, library in
                let entry = try #require(dlsym(library, "wk_continuation_entry"))
                var slots = [UInt64(UInt(bitPattern: entry))]
                var segment = 0
                for call in calls {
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
