import Testing
import WAT

@_spi(OnlyForCLI) @testable import WasmKit

@Suite struct AddressLoadFusionTests {
    @Test(arguments: [EngineConfiguration.ThreadingModel.direct, .token])
    func wrapsAddressBeforeAddingMemoryOffset(threadingModel: EngineConfiguration.ThreadingModel) throws {
        let module = try parseWasm(
            bytes: wat2wasm(
                """
                (module (memory 1)
                  (data (i32.const 4) "abcd")
                  (func (export "f") (param i32) (result i32 i32) (local i32)
                    local.get 0 i32.const 16 i32.add local.tee 1
                    i32.load offset=4 local.get 1)
                  (func (export "join") (param i32 i32) (result i32)
                    block (result i32)
                      local.get 0 local.get 1 br_if 0 drop
                      local.get 0 i32.const 16 i32.add
                    end
                    i32.load offset=4))
                """))
        let store = Store(engine: Engine(configuration: .init(threadingModel: threadingModel)))
        let instance = try module.instantiate(store: store)
        let f = try #require(instance.exports[function: "f"])
        let join = try #require(instance.exports[function: "join"])
        #expect(try f([.i32(0xffff_fff0)]) == [.i32(0x6463_6261), .i32(0)])
        #expect(try f([.i32(65512)]) == [.i32(0), .i32(65528)])
        #expect(try join([.i32(0), .i32(1)]) == [.i32(0x6463_6261)])
        #expect(try join([.i32(0xffff_fff0), .i32(0)]) == [.i32(0x6463_6261)])
        for x: UInt32 in [65513, 65516, 0xffff_ffef] {
            #expect(throws: (any Error).self) { try f([.i32(x)]) }
        }
        #if Disassembler
            let dumpStore = Store(engine: Engine(configuration: .init(threadingModel: threadingModel)))
            let dumpInstance = try module.instantiate(store: dumpStore)
            var listing = ""
            try dumpInstance.dumpFunctions(to: &listing, module: module)
            if threadingModel == .direct { #expect(listing.contains("i32AddImmLoad")) }
        #endif
    }
}

@Suite struct Memory32LoadTests {
    @Test(arguments: [false, true])
    func compactLoadBounds(shared: Bool) throws {
        guard !shared || SpectestTests.sharedMemorySupported else { return }
        let module = try parseWasm(
            bytes: wat2wasm(
                """
                (module (memory 1 2 \(shared ? "shared" : ""))
                  (data (i32.const 65532) "abcd")
                  (func (export "load") (param i32) (result i32) local.get 0 i32.load)
                  (func (export "offset") (param i32) (result i32) local.get 0 i32.load offset=4294967295))
                """, features: shared ? [.threads] : []), features: shared ? [.threads] : [])
        let store = Store(engine: Engine())
        let instance = try module.instantiate(store: store)
        let load = try #require(instance.exports[function: "load"])
        let offset = try #require(instance.exports[function: "offset"])
        #expect(try load([.i32(65532)]) == [.i32(0x6463_6261)])
        for x: UInt32 in [65533, 65536, .max] {
            #expect(throws: (any Error).self) { try load([.i32(x)]) }
        }
        for x: UInt32 in [0, 1, .max] {
            #expect(throws: (any Error).self) { try offset([.i32(x)]) }
        }
    }
}

extension Memory32LoadTests {
    enum MaskedUpdateCaller: CaseIterable {
        case copy, copyForwarding, slot, slotForwarding

        var forwards: Bool { self == .copyForwarding || self == .slotForwarding }
        var usesSlot: Bool { self == .slot || self == .slotForwarding }
    }

    @Test(arguments: [false, true], MaskedUpdateCaller.allCases)
    func nativeMaskedUpdateReturnPreservesSlowPaths(nativeRegions: Bool, caller: MaskedUpdateCaller) throws {
        var configuration = EngineConfiguration(threadingModel: .direct)
        configuration.nativeRegions = nativeRegions
        let module = try parseWasm(
            bytes: wat2wasm(
                """
                (module
                  (memory (export "memory") 1)
                  (global $stack (mut i32) (i32.const 1000))
                  (global $observed (mut i32) (i32.const 0))
                  (func (export "state") (result i32 i32)
                    global.get $stack global.get $observed)
                  (func $step (export "step") (param i32)
                    (local i32 i32 i32 i32)
                    global.get $stack i32.const 48 i32.sub local.tee 1 global.set $stack
                    block $done
                      local.get 0 i32.eqz br_if $done
                      block $negative
                        block $update
                          local.get 0 i32.load offset=4 local.tee 2
                          i32.const 255 i32.and local.set 3
                          local.get 2 i32.const 254 i32.and i32.const 2 i32.ne br_if $update
                          global.get $stack local.get 3 i32.add global.set $observed
                          br $done
                        end
                        local.get 2 i32.const -512 i32.add local.tee 4
                        i32.const 0 i32.lt_s br_if $negative
                        local.get 0 local.get 4 i32.store offset=4
                        br $done
                      end
                      global.get $stack local.get 4 i32.add global.set $observed
                    end
                    local.get 1 i32.const 48 i32.add global.set $stack)
                  (func $forward (param i32)
                    local.get 0 call $step)
                  (func (export "callStep") (param i32) (result i32)
                    local.get 0 \(caller.usesSlot ? "i32.const 1 i32.add" : "")
                    call \(caller.forwards ? "$forward" : "$step") global.get $stack))
                """))
        let store = Store(engine: Engine(configuration: configuration))
        let instance = try module.instantiate(store: store)
        let step = try #require(instance.exports[function: "step"])
        let callStep = try #require(instance.exports[function: "callStep"])
        let state = try #require(instance.exports[function: "state"])
        let memory = try #require(instance.exports[memory: "memory"])
        for (input, stored, observed): (UInt32, UInt32, UInt32) in [
            (1024, 512, 0), (2, 2, 954), (256, 256, 696), (0x8000_0000, 0x7fff_fe00, 696), (1024, 512, 696),
        ] {
            try memory.withUnsafeMutableBufferPointer(offset: 8, count: 4) {
                $0.storeBytes(of: input.littleEndian, as: UInt32.self)
            }
            #expect(try callStep([.i32(caller.usesSlot ? 3 : 4)]) == [.i32(1000)])
            #expect(try state([]) == [.i32(1000), .i32(observed)])
            let actual = try memory.withUnsafeBufferPointer(offset: 8, count: 4) {
                UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))
            }
            #expect(actual == stored)
        }
        #expect(try step([.i32(0)]) == [])
        #expect(try state([]) == [.i32(1000), .i32(696)])
        #expect(throws: Trap.self) { try callStep([.i32(caller.usesSlot ? .max - 1 : .max)]) }
        #expect(try state([]) == [.i32(952), .i32(696)])
        if nativeRegions && EngineConfiguration.ThreadingModel.useDirectThreadedCode {
            var pc = callStep.handle.assumeCompiled().0.baseAddress
            if caller.usesSlot {
                _ = Instruction.load(from: &pc, threadingModel: .direct)
                guard case .nativeI32MaskedUpdateSlotCall = Instruction.load(from: &pc, threadingModel: .direct) else {
                    Issue.record("Expected the call with an existing argument slot to use the precompiled region")
                    return
                }
            } else {
                guard case .nativeI32MaskedUpdateCall = Instruction.load(from: &pc, threadingModel: .direct) else {
                    Issue.record("Expected the one-argument copy-and-call to use the precompiled region")
                    return
                }
            }
        }
        #if Disassembler
            let dumpStore = Store(engine: Engine(configuration: configuration))
            let dumpInstance = try module.instantiate(store: dumpStore)
            var listing = ""
            try dumpInstance.dumpFunctions(to: &listing, module: module)
            #expect(listing.contains("nativeI32MaskedUpdateReturn") == (nativeRegions && EngineConfiguration.ThreadingModel.useDirectThreadedCode))
        #endif
    }

    @Test(arguments: [EngineConfiguration.ThreadingModel.direct, .token])
    func storeAndLoadImmediateFusions(threadingModel: EngineConfiguration.ThreadingModel) throws {
        let module = try parseWasm(
            bytes: wat2wasm(
                """
                (module (memory 1)
                  (func (export "store") (param i32 i32)
                    local.get 0 local.get 1 i32.store offset=4)
                  (func (export "add") (param i32) (result i32)
                    local.get 0 i32.load offset=4 i32.const 7 i32.add)
                  (func (export "subtract") (param i32) (result i32)
                    local.get 0 i32.load offset=4 i32.const 1 i32.sub)
                  (func (export "mask") (param i32) (result i32)
                    i32.const 15 local.get 0 i32.load offset=4 i32.and)
                  (func (export "tee") (param i32) (result i32 i32) (local i32)
                    local.get 0 i32.load offset=4 local.tee 1 i32.const 15 i32.and local.get 1))
                """))
        let store = Store(engine: Engine(configuration: .init(threadingModel: threadingModel)))
        let instance = try module.instantiate(store: store)
        let write = try #require(instance.exports[function: "store"])
        let add = try #require(instance.exports[function: "add"])
        let subtract = try #require(instance.exports[function: "subtract"])
        let mask = try #require(instance.exports[function: "mask"])
        let tee = try #require(instance.exports[function: "tee"])
        // The access starts at the last four valid bytes.
        let last = Value.i32(65528)
        _ = try write([last, .i32(.max)])
        #expect(try add([last]) == [.i32(6)])
        #expect(try subtract([last]) == [.i32(.max - 1)])
        #expect(try mask([last]) == [.i32(15)])
        #expect(try tee([last]) == [.i32(15), .i32(.max)])
        for address: UInt32 in [65529, 0xffff_fffc] {
            #expect(throws: Trap.self) { try write([.i32(address), .i32(0)]) }
            #expect(throws: Trap.self) { try add([.i32(address)]) }
        }
        #expect(try mask([last]) == [.i32(15)])
        #if Disassembler
            let dumpStore = Store(engine: Engine(configuration: .init(threadingModel: threadingModel)))
            let dumpInstance = try module.instantiate(store: dumpStore)
            var listing = ""
            try dumpInstance.dumpFunctions(to: &listing, module: module)
            #expect(listing.contains("i32StoreMemory32"))
            if threadingModel == .direct {
                #expect(listing.contains("i32LoadAddImm"))
                #expect(listing.contains("i32LoadAndImm"))
            }
        #endif
    }
}

extension Memory32LoadTests {
    @Test(arguments: [false, true])
    func nativeMaskedUpdatePreservesBothExitsAndTraps(nativeRegions: Bool) throws {
        var configuration = EngineConfiguration(threadingModel: .direct)
        configuration.nativeRegions = nativeRegions
        let module = try parseWasm(
            bytes: wat2wasm(
                """
                (module
                  (memory (export "memory") 1)
                  (func (export "step") (param i32) (result i32 i32 i32)
                    (local i32 i32 i32)
                    block $done
                      block $negative
                        block $update
                          local.get 0 i32.load offset=4 local.tee 1
                          i32.const 255 i32.and local.set 2
                          local.get 1 i32.const 254 i32.and i32.const 2 i32.ne br_if $update
                          local.get 1 local.get 2 i32.const 1 return
                        end
                        local.get 1 i32.const -512 i32.add local.tee 3
                        i32.const 0 i32.lt_s br_if $negative
                        local.get 0 local.get 3 i32.store offset=4
                        br $done
                      end
                      local.get 1 local.get 2 i32.const 2 return
                    end
                    local.get 1 local.get 2 local.get 3))
                """))
        let store = Store(engine: Engine(configuration: configuration))
        let instance = try module.instantiate(store: store)
        let step = try #require(instance.exports[function: "step"])
        let memory = try #require(instance.exports[memory: "memory"])
        for (input, result, stored): (UInt32, UInt32, UInt32) in [
            (1024, 512, 512), (2, 1, 2), (256, 2, 256), (0x8000_0000, 0x7fff_fe00, 0x7fff_fe00),
        ] {
            try memory.withUnsafeMutableBufferPointer(offset: 4, count: 4) {
                $0.storeBytes(of: input.littleEndian, as: UInt32.self)
            }
            #expect(try step([.i32(0)]) == [.i32(input), .i32(input & 255), .i32(result)])
            let actual = try memory.withUnsafeBufferPointer(offset: 4, count: 4) {
                UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))
            }
            #expect(actual == stored)
        }
        #expect(throws: Trap.self) { try step([.i32(.max)]) }
        #if Disassembler
            let dumpStore = Store(engine: Engine(configuration: configuration))
            let dumpInstance = try module.instantiate(store: dumpStore)
            var listing = ""
            try dumpInstance.dumpFunctions(to: &listing, module: module)
            #expect(listing.contains("nativeI32MaskedUpdate") == (nativeRegions && EngineConfiguration.ThreadingModel.useDirectThreadedCode))
        #endif
    }
}

extension Memory32LoadTests {
    @Test(arguments: [false, true])
    func nativeMemoryPairsPreserveAccessOrder(nativeRegions: Bool) throws {
        var configuration = EngineConfiguration(threadingModel: .direct)
        configuration.nativeRegions = nativeRegions
        let module = try parseWasm(
            bytes: wat2wasm(
                """
                (module
                  (memory (export "memory") 1)
                  (func (export "write") (param i32 i32 i32)
                    local.get 0 local.get 1 i32.store
                    local.get 0 local.get 2 i32.store offset=4)
                  (func (export "read") (param i32) (result i32 i32)
                    local.get 0 i32.load
                    local.get 0 i32.load offset=4))
                """))
        let store = Store(engine: Engine(configuration: configuration))
        let instance = try module.instantiate(store: store)
        let write = try #require(instance.exports[function: "write"])
        let read = try #require(instance.exports[function: "read"])
        let memory = try #require(instance.exports[memory: "memory"])

        _ = try write([.i32(65528), .i32(23), .i32(42)])
        #expect(try read([.i32(65528)]) == [.i32(23), .i32(42)])
        #expect(throws: Trap.self) { try write([.i32(65532), .i32(99), .i32(100)]) }
        #expect(throws: Trap.self) { try read([.i32(65532)]) }
        #expect(throws: Trap.self) { try write([.i32(.max), .i32(1), .i32(2)]) }
        try memory.withUnsafeBufferPointer(offset: 65532, count: 4) {
            #expect(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) == 99)
        }

        #if Disassembler
            let dumpStore = Store(engine: Engine(configuration: configuration))
            let dumpInstance = try module.instantiate(store: dumpStore)
            var listing = ""
            try dumpInstance.dumpFunctions(to: &listing, module: module)
            let emitsPairs = nativeRegions && EngineConfiguration.ThreadingModel.useDirectThreadedCode
            #expect(listing.contains("nativeI32StorePair") == emitsPairs)
            #expect(listing.contains("nativeI32LoadPair") == emitsPairs)
        #endif
    }
}

extension Memory32LoadTests {
    @Test(arguments: [false, true])
    func generatedStoreRegionPreservesTrapOrder(nativeRegions: Bool) throws {
        var configuration = EngineConfiguration(threadingModel: .direct)
        configuration.nativeRegions = nativeRegions
        // A fused sequence would run in place of the regions.
        configuration.fusedSequences = false
        let module = try parseWasm(
            bytes: wat2wasm(
                """
                (module
                  (memory (export "memory") 1)
                  (func (export "write") (param i32 i32 i32)
                    local.get 0 local.get 2 i32.store
                    local.get 1 local.get 2 i32.store
                    local.get 0 local.get 2 i32.store offset=4
                    local.get 1 local.get 2 i32.store offset=4)
                  (func (export "branch") (param i32) (result i32) (local i32)
                    block $zero
                      local.get 0 i32.load local.tee 1 i32.const 0 i32.eq br_if $zero
                      local.get 1 return
                    end
                    i32.const 99))
                """))
        let store = Store(engine: Engine(configuration: configuration))
        let instance = try module.instantiate(store: store)
        let write = try #require(instance.exports[function: "write"])
        let branch = try #require(instance.exports[function: "branch"])
        let memory = try #require(instance.exports[memory: "memory"])
        func read(_ offset: UInt32, equals expected: UInt32) throws {
            try memory.withUnsafeBufferPointer(offset: UInt(offset), count: 4) {
                #expect(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) == expected)
            }
        }
        _ = try write([.i32(8), .i32(16), .i32(42)])
        try read(8, equals: 42)
        try read(16, equals: 42)
        try read(20, equals: 42)
        #expect(try branch([.i32(0)]) == [.i32(99)])
        #expect(try branch([.i32(8)]) == [.i32(42)])
        #expect(throws: Trap.self) { try branch([.i32(.max)]) }
        #expect(throws: Trap.self) { try write([.i32(8), .i32(65532), .i32(99)]) }
        try read(8, equals: 99)
        try read(12, equals: 99)
        try read(65532, equals: 99)
        #expect(throws: Trap.self) { try write([.i32(.max), .i32(16), .i32(99)]) }
        try read(16, equals: 42)

        #if Disassembler
            let dumpStore = Store(engine: Engine(configuration: configuration))
            let dumpInstance = try module.instantiate(store: dumpStore)
            var listing = ""
            try dumpInstance.dumpFunctions(to: &listing, module: module)
            #expect(listing.contains("nativeLoadEqBranch") == (nativeRegions && EngineConfiguration.ThreadingModel.useDirectThreadedCode))
            #expect(listing.contains("nativeStoreStoreStoreStore") == (nativeRegions && EngineConfiguration.ThreadingModel.useDirectThreadedCode))
        #endif
    }
}
