import Testing

@_spi(Fuzzing) @testable import WasmKit

@Suite
struct InstancesTests {

    private struct Missing: Error, CustomStringConvertible {
        let what: String
        var description: String { "the test module has no \(what)" }
    }

    private static let wat = """
        (module
          (import "host" "reenter" (func $reenter))
          (memory (export "memory") 1 4)
          (func (export "run") (call $reenter))
          (func (export "grow1") (result i32) (memory.grow (i32.const 1)))
          (func (export "grow0") (result i32) (memory.grow (i32.const 0)))
          (func (export "peek") (param i32) (result i32) (i32.load8_u (local.get 0)))
        )
        """

    private static let bothModes: [EngineConfiguration.MemoryBoundsChecking] = [.software, .mprotect]

    private static let growFailed = Value.i32(UInt32(bitPattern: -1))

    private static let onePage = 65536
    private static let twoPages = 131072

    private func instantiate(
        mode: EngineConfiguration.MemoryBoundsChecking
    ) throws -> Instance {
        let engine = Engine(configuration: .init(memoryBoundsChecking: mode))
        let store = Store(engine: engine)
        let noop = Function(store: store, parameters: [], results: []) { _, _ in [] }
        return try instantiateWat(Self.wat, in: store, imports: ["host": ["reenter": noop]])
    }

    private func memory(of instance: Instance) throws -> Memory {
        guard let memory = instance.exports[memory: "memory"] else { throw Missing(what: "export 'memory'") }
        return memory
    }

    private func function(_ name: String, of instance: Instance) throws -> Function {
        guard let function = instance.exports[function: name] else { throw Missing(what: "export '\(name)'") }
        return function
    }

    @Test(arguments: bothModes)
    func growInsideOpenWindowIsRefused(mode: EngineConfiguration.MemoryBoundsChecking) throws {
        let instance = try instantiate(mode: mode)
        let memory = try memory(of: instance)
        let grow1 = try function("grow1", of: instance)
        let peek = try function("peek", of: instance)

        var growResult: [Value] = []
        var baseMoved = true

        try memory.withUnsafeMutableBufferPointer(offset: 0, count: 16) { window in
            window[0] = 0x11
            growResult = try grow1([])
            let rebased = try memory.withUnsafeMutableBufferPointer(offset: 0, count: 1) { $0.baseAddress! }
            baseMoved = rebased != window.baseAddress!
            window[1] = 0xAA
        }

        #expect(growResult == [Self.growFailed])
        #expect(baseMoved == false)
        #expect(memory.byteCount == Self.onePage)
        #expect(try peek([.i32(0)]) == [.i32(0x11)])
        #expect(try peek([.i32(1)]) == [.i32(0xAA)])
    }

    @Test(arguments: bothModes)
    func growInsideImmutableWindowIsRefused(mode: EngineConfiguration.MemoryBoundsChecking) throws {
        let instance = try instantiate(mode: mode)
        let memory = try memory(of: instance)
        let grow1 = try function("grow1", of: instance)

        var growResult: [Value] = []
        try memory.withUnsafeBufferPointer(offset: 0, count: 16) { _ in
            growResult = try grow1([])
        }

        #expect(growResult == [Self.growFailed])
        #expect(memory.byteCount == Self.onePage)
    }

    @Test(arguments: bothModes)
    func innerWindowClosingDoesNotReopenGrowth(mode: EngineConfiguration.MemoryBoundsChecking) throws {
        let instance = try instantiate(mode: mode)
        let memory = try memory(of: instance)
        let grow1 = try function("grow1", of: instance)

        var whileOuterStillOpen: [Value] = []
        try memory.withUnsafeMutableBufferPointer(offset: 0, count: 8) { _ in
            try memory.withUnsafeMutableBufferPointer(offset: 8, count: 8) { _ in }
            whileOuterStillOpen = try grow1([])
        }

        #expect(whileOuterStillOpen == [Self.growFailed])
        #expect(memory.byteCount == Self.onePage)
    }

    @Test(arguments: bothModes)
    func growFromHostImportHoldingWindowIsRefused(mode: EngineConfiguration.MemoryBoundsChecking) throws {
        let engine = Engine(configuration: .init(memoryBoundsChecking: mode))
        let store = Store(engine: engine)

        var growResult: [Value] = []

        let reenter = Function(store: store, parameters: [], results: []) { caller, _ in
            guard let instance = caller.instance else { throw Missing(what: "caller instance") }
            guard let memory = instance.exports[memory: "memory"] else { throw Missing(what: "export 'memory'") }
            guard let grow1 = instance.exports[function: "grow1"] else { throw Missing(what: "export 'grow1'") }
            try memory.withUnsafeMutableBufferPointer(offset: 0, count: 16) { window in
                growResult = try grow1([])
                window[1] = 0xAA
            }
            return []
        }

        let instance = try instantiateWat(Self.wat, in: store, imports: ["host": ["reenter": reenter]])
        try function("run", of: instance)()

        let memory = try memory(of: instance)
        #expect(growResult == [Self.growFailed])
        #expect(memory.byteCount == Self.onePage)
        #expect(try function("peek", of: instance)([.i32(1)]) == [.i32(0xAA)])
    }

    @Test(arguments: bothModes)
    func zeroPageGrowInsideWindowReportsSizeWithoutMovingStorage(
        mode: EngineConfiguration.MemoryBoundsChecking
    ) throws {
        let instance = try instantiate(mode: mode)
        let memory = try memory(of: instance)
        let grow0 = try function("grow0", of: instance)

        var insideWindow: [Value] = []
        var baseMoved = true
        try memory.withUnsafeMutableBufferPointer(offset: 0, count: 8) { window in
            insideWindow = try grow0([])
            let rebased = try memory.withUnsafeMutableBufferPointer(offset: 0, count: 1) { $0.baseAddress! }
            baseMoved = rebased != window.baseAddress!
        }

        #expect(insideWindow == [.i32(1)])
        #expect(baseMoved == false)
        #expect(memory.byteCount == Self.onePage)
    }

    @Test(arguments: bothModes)
    func growRefusedInsideWindowDoesNotSuspendForFuel(mode: EngineConfiguration.MemoryBoundsChecking) throws {
        let store = Store(engine: Engine(configuration: .init(memoryBoundsChecking: mode, fuelMetering: true)))
        let noop = Function(store: store, parameters: [], results: []) { _, _ in [] }
        let instance = try instantiateWat(Self.wat, in: store, imports: ["host": ["reenter": noop]])
        let memory = try memory(of: instance)
        let grow1 = try function("grow1", of: instance)

        var insideWindow: ResumableCall.Status?
        try memory.withUnsafeMutableBufferPointer(offset: 0, count: 8) { _ in
            store.fuel = Fuel(remaining: 10)
            insideWindow = try ResumableCall(function: grow1).resume()
        }
        guard case .returned(let results) = insideWindow else {
            Issue.record("expected the refused growth to return without suspending")
            return
        }
        #expect(results == [Self.growFailed])

        store.fuel = Fuel(remaining: 10)
        guard case .suspended = try ResumableCall(function: grow1).resume() else {
            Issue.record("expected the same budget to suspend a growth outside any window")
            return
        }
        #expect(memory.byteCount == Self.onePage)
    }

    @Test(arguments: bothModes)
    func growOutsideAnyWindowStillSucceeds(mode: EngineConfiguration.MemoryBoundsChecking) throws {
        let instance = try instantiate(mode: mode)
        let memory = try memory(of: instance)

        #expect(try function("grow1", of: instance)([]) == [.i32(1)])
        #expect(memory.byteCount == Self.twoPages)
    }

    @Test(arguments: bothModes)
    func growSucceedsOnceWindowCloses(mode: EngineConfiguration.MemoryBoundsChecking) throws {
        let instance = try instantiate(mode: mode)
        let memory = try memory(of: instance)

        try memory.withUnsafeMutableBufferPointer(offset: 0, count: 16) { _ in }

        #expect(try function("grow1", of: instance)([]) == [.i32(1)])
        #expect(memory.byteCount == Self.twoPages)
    }

    @Test(arguments: bothModes)
    func growSucceedsAfterWindowExitsByThrowing(mode: EngineConfiguration.MemoryBoundsChecking) throws {
        struct Abort: Error {}

        let instance = try instantiate(mode: mode)
        let memory = try memory(of: instance)

        #expect(throws: Abort.self) {
            try memory.withUnsafeMutableBufferPointer(offset: 0, count: 16) { _ in
                throw Abort()
            }
        }

        #expect(try function("grow1", of: instance)([]) == [.i32(1)])
        #expect(memory.byteCount == Self.twoPages)
    }

    @Test(arguments: bothModes)
    func growInsideEmptyWindowSucceeds(mode: EngineConfiguration.MemoryBoundsChecking) throws {
        let instance = try instantiate(mode: mode)
        let memory = try memory(of: instance)
        let grow1 = try function("grow1", of: instance)

        var growResult: [Value] = []
        try memory.withUnsafeMutableBufferPointer(offset: 0, count: 0) { _ in
            growResult = try grow1([])
        }

        #expect(growResult == [.i32(1)])
        #expect(memory.byteCount == Self.twoPages)
    }

    @Test
    func windowDoesNotRefuseGrowthOfAnotherMemory() throws {
        let store = Store(engine: Engine(configuration: .init(memoryBoundsChecking: .software)))
        let held = try Memory(store: store, type: MemoryType(min: 1, max: 4))
        let other = try Memory(store: store, type: MemoryType(min: 1, max: 4))

        var grewOther: Value? = nil
        try held.withUnsafeMutableBufferPointer(offset: 0, count: 8) { _ in
            grewOther = try other.handle.withValue {
                try $0.grow(by: 1, resourceLimiter: store.resourceLimiter)
            }
        }

        #expect(grewOther == .i32(1))
        #expect(other.byteCount == Self.twoPages)
        #expect(held.byteCount == Self.onePage)
    }

    @Test
    func refusedGrowOnMemory64ReportsI64() throws {
        let engine = Engine(configuration: .init(features: [.memory64], memoryBoundsChecking: .software))
        let store = Store(engine: engine)
        let memory = try Memory(store: store, type: MemoryType(min: 1, max: 4, isMemory64: true))

        var refused: Value? = nil
        try memory.withUnsafeMutableBufferPointer(offset: 0, count: 8) { _ in
            refused = try memory.handle.withValue {
                try $0.grow(by: 1, resourceLimiter: store.resourceLimiter)
            }
        }

        #expect(refused == .i64(UInt64(bitPattern: -1)))
        #expect(memory.byteCount == Self.onePage)
    }

    @Test(.enabled(if: SpectestTests.sharedMemorySupported))
    func growIsRefusedForSharedMemoryToo() throws {
        let engine = Engine(configuration: .init(features: [.threads]))
        let store = Store(engine: engine)
        let memory = try Memory(store: store, type: MemoryType(min: 1, max: 4, shared: true))

        var refused: Value? = nil
        try memory.withUnsafeMutableBufferPointer(offset: 0, count: 8) { _ in
            refused = try memory.handle.withValue {
                try $0.grow(by: 1, resourceLimiter: store.resourceLimiter)
            }
        }

        #expect(refused == Self.growFailed)
        #expect(memory.byteCount == Self.onePage)
    }
}
