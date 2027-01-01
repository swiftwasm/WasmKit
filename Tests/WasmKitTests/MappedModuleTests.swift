import Synchronization
import Testing
import WAT
import WasmKit
import WasmParser

#if !os(Windows) && !os(WASI)
    import Foundation
    #if canImport(Android)
        import Android
    #endif
#endif

/// Modules parsed in place from memory the caller hands over, whose function
/// bodies and data segments refer to that memory.
@Suite
struct MappedModuleTests {
    static let wat = """
        (module
          (memory (export "memory") 1)
          (data (i32.const 16) "mapped")
          (data $passive "\\01\\02\\03")
          (func (export "load") (param i32) (result i32)
            (i32.load8_u (local.get 0)))
          (func (export "init") (param i32)
            (memory.init $passive (local.get 0) (i32.const 0) (i32.const 3))))
        """

    /// Counts the calls of a `deallocate` function.
    final class Counter: Sendable {
        let value = Atomic<Int>(0)
        var count: Int { value.load(ordering: .relaxed) }
        func increment() { value.add(1, ordering: .relaxed) }
    }

    static func copy(_ bytes: [UInt8]) -> UnsafeRawBufferPointer {
        let memory = UnsafeMutableRawBufferPointer.allocate(byteCount: bytes.count, alignment: 1)
        memory.copyBytes(from: bytes)
        return UnsafeRawBufferPointer(memory)
    }

    static func run(_ module: Module) throws {
        let store = Store(engine: Engine())
        let instance = try module.instantiate(store: store)
        let load = try #require(instance.exports[function: "load"])
        let initialize = try #require(instance.exports[function: "init"])
        #expect(try load([.i32(16)]) == [.i32(UInt32(UInt8(ascii: "m")))])
        #expect(try load([.i32(21)]) == [.i32(UInt32(UInt8(ascii: "d")))])
        try initialize([.i32(100)])
        #expect(try load([.i32(102)]) == [.i32(3)])
    }

    @Test func keepsTheMemoryUntilNothingRefersToIt() throws {
        let deallocated = Counter()
        func parseAndRun() throws {
            let module = try parseWasm(takingOwnershipOf: Self.copy(try wat2wasm(Self.wat))) {
                deallocated.increment()
                $0.deallocate()
            }
            try Self.run(module)
            #expect(deallocated.count == 0)
            withExtendedLifetime(module) {}
        }
        try parseAndRun()
        #expect(deallocated.count == 1)
    }

    @Test func deallocatesTheMemoryOfAnInvalidModule() throws {
        let truncated = Array(try wat2wasm(Self.wat).dropLast())
        for bytes in [truncated, [0, 1, 2], []] {
            let deallocated = Counter()
            #expect(throws: (any Error).self) {
                try parseWasm(takingOwnershipOf: Self.copy(bytes)) {
                    deallocated.increment()
                    $0.deallocate()
                }
            }
            #expect(deallocated.count == 1)
        }
    }

    #if !os(Windows) && !os(WASI)
        @Test func runsAModuleInAMappedFile() throws {
            let bytes = try wat2wasm(Self.wat)
            let path = FileManager.default.temporaryDirectory
                .appendingPathComponent("MappedModuleTests-\(UUID().uuidString).wasm").path
            try Data(bytes).write(to: URL(fileURLWithPath: path))
            defer { try? FileManager.default.removeItem(atPath: path) }

            let fd = open(path, O_RDONLY)
            try #require(fd >= 0)
            defer { close(fd) }
            let address: UnsafeMutableRawPointer? = mmap(nil, bytes.count, PROT_READ, MAP_PRIVATE, fd, 0)
            try #require(address != UnsafeMutableRawPointer(bitPattern: -1))
            let module = try parseWasm(takingOwnershipOf: UnsafeRawBufferPointer(start: address, count: bytes.count)) {
                munmap(UnsafeMutableRawPointer(mutating: $0.baseAddress!), $0.count)
            }
            try Self.run(module)
        }
    #endif

    @Test func givesAccessToTheParsedBytes() throws {
        let bytes: [UInt8] = try wat2wasm(Self.wat) + [0, 4, 1, UInt8(ascii: "x"), 8, 9]
        var parser = Parser(bytes: bytes)
        var segments: [[UInt8]] = []
        var bodies: [[UInt8]] = []
        var sections: [[UInt8]] = []
        while let payload = try parser.parseNext() {
            switch payload {
            case .dataSection(let parsed):
                for segment in parsed {
                    switch segment {
                    case .active(let active): segments.append(active.withUnsafeInitializerBytes { Array($0) })
                    case .passive(let passive): segments.append(passive.withUnsafeInitializerBytes { Array($0) })
                    }
                }
            case .codeSection(let codes):
                bodies = codes.map { $0.withUnsafeExpressionBytes { Array($0) } }
            case .customSection(let section) where section.name == "x":
                sections.append(section.withUnsafeBytes { Array($0) })
            default: break
            }
        }
        #expect(segments == [Array("mapped".utf8), [1, 2, 3]])
        #expect(bodies.first == [0x20, 0, 0x2D, 0, 0, 0x0B])
        #expect(sections == [[8, 9]])
    }

    @Test func slicesKeepTheIndicesOfTheirStorage() {
        let bytes = ByteSlice([10, 11, 12, 13, 14])
        let slice = bytes[1..<4]
        #expect(slice.startIndex == 1)
        #expect(slice.endIndex == 4)
        #expect(slice[2] == 12)
        #expect(Array(slice) == [11, 12, 13])
        #expect(slice == ByteSlice([11, 12, 13]))
        #expect(ByteSlice([1, 2, 3][1...]).startIndex == 1)
        #expect(ByteSlice().isEmpty)
    }
}
