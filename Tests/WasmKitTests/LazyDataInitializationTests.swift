import Testing
import WAT

@testable import WasmKit

#if canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#elseif canImport(Darwin)
    import Darwin
#endif

/// Active data segments that are large enough are written into the memory as it
/// is accessed where the memory can do that. Whether they are must not be observable.
@Suite
struct LazyDataInitializationTests {
    static let configurations: [EngineConfiguration] = {
        var configurations: [EngineConfiguration] = []
        for mode in [EngineConfiguration.MemoryBoundsChecking.mprotect, .software] {
            if mode == .mprotect && Engine.isAddressSanitizerEnabled { continue }
            for lazy in [true, false] {
                var configuration = EngineConfiguration(memoryBoundsChecking: mode)
                configuration.lazyDataInitialization = lazy
                configurations.append(configuration)
            }
        }
        return configurations
    }()

    // Segments of 400,000 bytes each at 16, 500,000 and 1,000,000, and a short one at 3,000,000.
    static let aStart = 16
    static let bStart = 500_000
    static let cStart = 1_000_000
    static let segmentLength = 400_000
    static let tailStart = 3_000_000

    static func makeModule(extraData: String = "") throws -> Module {
        func run(_ character: Character) -> String { String(repeating: character, count: segmentLength) }
        return try parseWasm(
            bytes: wat2wasm(
                """
                (module
                    (memory (export "memory") 64)
                    (data (i32.const \(aStart)) "\(run("a"))")
                    (data (i32.const \(bStart)) "\(run("b"))")
                    (data (i32.const \(cStart)) "\(run("c"))")
                    (data (i32.const \(tailStart)) "tail")
                    \(extraData)
                    (func (export "load") (param i32) (result i32) (i32.load8_u (local.get 0)))
                    (func (export "store") (param i32 i32) (i32.store8 (local.get 0) (local.get 1)))
                    (func (export "grow") (param i32) (result i32) (memory.grow (local.get 0)))
                    (func (export "copy") (param i32 i32 i32) (memory.copy (local.get 0) (local.get 1) (local.get 2)))
                )
                """))
    }

    static func expectedByte(at offset: Int) -> UInt8 {
        switch offset {
        case aStart..<(aStart + segmentLength): return UInt8(ascii: "a")
        case bStart..<(bStart + segmentLength): return UInt8(ascii: "b")
        case cStart..<(cStart + segmentLength): return UInt8(ascii: "c")
        case tailStart..<(tailStart + 4): return Array("tail".utf8)[offset - tailStart]
        default: return 0
        }
    }

    static let probes: [Int] = [
        0, 15, 16, 17, 65535, 65536, 65537, 400_015, 400_016, 499_999, 500_000, 899_999, 900_000,
        999_999, 1_000_000, 1_048_575, 1_048_576, 1_399_999, 1_400_000, 2_000_000, 2_999_999,
        3_000_000, 3_000_003, 3_000_004, 3_014_655, 3_014_656, 4_194_303,
    ]

    @Test(arguments: configurations)
    func guestReadsSeeTheSegments(configuration: EngineConfiguration) throws {
        let store = Store(engine: Engine(configuration: configuration))
        let instance = try Self.makeModule().instantiate(store: store)
        let load = try #require(instance.exports[function: "load"])
        // Backwards, so that nothing depends on the order chunks are first accessed in.
        for offset in Self.probes.reversed() {
            #expect(try load([.i32(UInt32(offset))]) == [.i32(UInt32(Self.expectedByte(at: offset)))], "at \(offset)")
        }
        #expect(throws: Trap.self) { try load([.i32(64 * 65536)]) }
    }

    @Test(arguments: configurations)
    func guestWritesKeepTheRestOfTheSegment(configuration: EngineConfiguration) throws {
        let store = Store(engine: Engine(configuration: configuration))
        let instance = try Self.makeModule().instantiate(store: store)
        let load = try #require(instance.exports[function: "load"])
        let storeByte = try #require(instance.exports[function: "store"])
        let copy = try #require(instance.exports[function: "copy"])
        // The first access to a chunk is a write.
        try storeByte([.i32(UInt32(Self.cStart + 5)), .i32(0x7f)])
        #expect(try load([.i32(UInt32(Self.cStart + 5))]) == [.i32(0x7f)])
        #expect(try load([.i32(UInt32(Self.cStart + 4))]) == [.i32(UInt32(UInt8(ascii: "c")))])
        #expect(try load([.i32(UInt32(Self.cStart + 6))]) == [.i32(UInt32(UInt8(ascii: "c")))])
        // A bulk operation across chunks nothing has accessed yet.
        try copy([.i32(UInt32(Self.bStart - 100_000)), .i32(UInt32(Self.bStart + 100_000)), .i32(200_000)])
        #expect(try load([.i32(UInt32(Self.bStart - 100_000))]) == [.i32(UInt32(UInt8(ascii: "b")))])
        #expect(try load([.i32(UInt32(Self.bStart - 100_001))]) == [.i32(UInt32(UInt8(ascii: "a")))])
        #expect(try load([.i32(UInt32(Self.bStart + 300_000))]) == [.i32(UInt32(UInt8(ascii: "b")))])
        #expect(try load([.i32(UInt32(Self.aStart + 300_000))]) == [.i32(UInt32(UInt8(ascii: "a")))])
    }

    @Test(arguments: configurations)
    func hostAccessSeesTheSegments(configuration: EngineConfiguration) throws {
        let store = Store(engine: Engine(configuration: configuration))
        let instance = try Self.makeModule().instantiate(store: store)
        let memory = try #require(instance.exports[memory: "memory"])
        let load = try #require(instance.exports[function: "load"])

        // A system call writes into a part of the memory nothing has accessed:
        // it gets no signal to fill the chunk on, so that has to be done before.
        let descriptor = open("/dev/zero", O_RDONLY)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        let target = Self.bStart + 100
        let readCount = try memory.withUnsafeMutableBufferPointer(offset: UInt(target), count: 8) { buffer in
            read(descriptor, buffer.baseAddress, buffer.count)
        }
        #expect(readCount == 8)
        for offset in target..<(target + 8) {
            #expect(try load([.i32(UInt32(offset))]) == [.i32(0)])
        }
        #expect(try load([.i32(UInt32(target - 1))]) == [.i32(UInt32(UInt8(ascii: "b")))])
        #expect(try load([.i32(UInt32(target + 8))]) == [.i32(UInt32(UInt8(ascii: "b")))])

        // The host reads all of it, most of which is still to be accessed.
        try memory.withUnsafeMutableBufferPointer(offset: 0, count: 64 * 65536) { buffer in
            for offset in Self.probes where !(target..<(target + 8)).contains(offset) {
                #expect(buffer[offset] == Self.expectedByte(at: offset), "at \(offset)")
            }
        }
    }

    @Test(arguments: configurations)
    func growKeepsTheSegments(configuration: EngineConfiguration) throws {
        let store = Store(engine: Engine(configuration: configuration))
        let instance = try Self.makeModule().instantiate(store: store)
        let load = try #require(instance.exports[function: "load"])
        let grow = try #require(instance.exports[function: "grow"])
        #expect(try grow([.i32(16)]) == [.i32(64)])
        for offset in Self.probes {
            #expect(try load([.i32(UInt32(offset))]) == [.i32(UInt32(Self.expectedByte(at: offset)))], "at \(offset)")
        }
        #expect(try load([.i32(80 * 65536 - 1)]) == [.i32(0)])
    }

    /// A later segment that writes over an earlier one, and one that is out
    /// of bounds, behave as if every segment were written in order.
    @Test(arguments: configurations)
    func overlappingAndOutOfBoundsSegments(configuration: EngineConfiguration) throws {
        do {
            let store = Store(engine: Engine(configuration: configuration))
            let instance = try Self.makeModule(extraData: #"(data (i32.const 20) "XY")"#).instantiate(store: store)
            let load = try #require(instance.exports[function: "load"])
            #expect(try load([.i32(19)]) == [.i32(UInt32(UInt8(ascii: "a")))])
            #expect(try load([.i32(20)]) == [.i32(UInt32(UInt8(ascii: "X")))])
            #expect(try load([.i32(21)]) == [.i32(UInt32(UInt8(ascii: "Y")))])
            #expect(try load([.i32(22)]) == [.i32(UInt32(UInt8(ascii: "a")))])
        }
        do {
            let store = Store(engine: Engine(configuration: configuration))
            let module = try Self.makeModule(extraData: #"(data (i32.const 4194302) "past")"#)
            #expect(throws: Trap.self) { try module.instantiate(store: store) }
        }
    }

    /// More instances than there is room to track lazily, and stores that go away.
    @Test(arguments: configurations)
    func manyInstances(configuration: EngineConfiguration) throws {
        let module = try Self.makeModule()
        for _ in 0..<3 {
            let store = Store(engine: Engine(configuration: configuration))
            var instances: [Instance] = []
            for _ in 0..<80 {
                instances.append(try module.instantiate(store: store))
            }
            for (index, instance) in instances.enumerated() {
                let load = try #require(instance.exports[function: "load"])
                let offset = Self.probes[index % Self.probes.count]
                #expect(try load([.i32(UInt32(offset))]) == [.i32(UInt32(Self.expectedByte(at: offset)))])
            }
        }
    }
}
