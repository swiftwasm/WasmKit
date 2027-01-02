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

    /// Functions are translated from the code that the module and its instances share, at their
    /// first call, which can be after the module and other stores are gone.
    @Test func instancesOutliveTheirModule() throws {
        let deallocated = Counter()
        func instantiate(count: Int) throws -> [Instance] {
            let module = try parseWasm(takingOwnershipOf: Self.copy(try wat2wasm(Self.wat))) {
                deallocated.increment()
                $0.deallocate()
            }
            return try (0..<count).map { _ in try module.instantiate(store: Store(engine: Engine())) }
        }
        func run() throws {
            var instances = try instantiate(count: 3)
            while let instance = instances.popLast() {
                let load = try #require(instance.exports[function: "load"])
                let initialize = try #require(instance.exports[function: "init"])
                try initialize([.i32(16)])
                #expect(try load([.i32(18)]) == [.i32(3)])
                #expect(try load([.i32(19)]) == [.i32(UInt32(UInt8(ascii: "p")))])
                #expect(deallocated.count == 0)
            }
        }
        try run()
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

    /// A caller places the frame of a function by the number of locals recorded when the module
    /// was parsed, and the function is translated from the bytes as they are at its first call.
    @Test func localsThatChangedAfterParsingAreRejected() throws {
        let bytes = try wat2wasm(
            """
            (module
              (func $callee (param i32) (result i32)
                (local i64 i64 i64 v128 i32)
                (i32.add (local.get 0) (i32.const 1)))
              (func (export "call") (param i32) (result i32)
                (call $callee (local.get 0))))
            """)
        // Three groups: three `i64`, one `v128`, one `i32`.
        let declarations: [UInt8] = [3, 3, 0x7E, 1, 0x7B, 1, 0x7F]
        let offset = try #require(bytes.indices.first { bytes[$0...].starts(with: declarations) })

        let memory = UnsafeMutableRawBufferPointer.allocate(byteCount: bytes.count, alignment: 1)
        memory.copyBytes(from: bytes)
        func write(_ declarations: [UInt8]) {
            UnsafeMutableRawBufferPointer(rebasing: memory[offset..<offset + declarations.count]).copyBytes(from: declarations)
        }
        nonisolated(unsafe) let owned = memory
        let module = try parseWasm(takingOwnershipOf: UnsafeRawBufferPointer(memory)) { _ in owned.deallocate() }

        let changes: [[UInt8]] = [
            [3, 4, 0x7E, 1, 0x7B, 1, 0x7F],  // more locals
            [3, 2, 0x7E, 1, 0x7B, 1, 0x7F],  // fewer locals
            [3, 127, 0x7E, 127, 0x7B, 127, 0x7F],  // many more
            [1, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F, 0x7E],  // 2^32 - 1, which do not fit in memory if expanded
            [3, 1, 0x7E, 3, 0x7B, 1, 0x7F],  // as many, in more slots
            [3, 4, 0x7E, 0, 0x7B, 1, 0x7F],  // as many, in fewer slots
            [2, 4, 0x7E, 1, 0x7B, 1, 0x7F],  // as many, in fewer bytes
            [4, 3, 0x7E, 1, 0x7B, 1, 0x7F],  // a group more, which runs into the expression
            [127, 3, 0x7E, 1, 0x7B, 1, 0x7F],
            [3, 3, 0x7E, 1, 0x7B, 1, 0x01],  // not a type
            [0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80],  // not an integer
        ]
        for compilationMode in [EngineConfiguration.CompilationMode.lazy, .eager] {
            for change in changes {
                write(declarations)
                let store = Store(engine: Engine(configuration: EngineConfiguration(compilationMode: compilationMode)))
                if compilationMode == .eager {
                    write(change)
                    #expect(throws: WasmKitError.self) { try module.instantiate(store: store) }
                    continue
                }
                let instance = try module.instantiate(store: store)
                let call = try #require(instance.exports[function: "call"])
                write(change)
                for _ in 0..<2 {
                    #expect(throws: WasmKitError.self, "\(change)") { try call([.i32(1)]) }
                }
                // The failed calls leave nothing behind.
                write(declarations)
                #expect(try call([.i32(1)]) == [.i32(2)])
                // A function is read only once.
                write(change)
                #expect(try call([.i32(2)]) == [.i32(3)])
            }
        }
        withExtendedLifetime(module) {}
    }

    /// Validation happens on the bytes that are translated.
    @Test func expressionThatChangedAfterParsingIsValidated() throws {
        let bytes = try wat2wasm(
            """
            (module
              (func (export "call") (param i32) (result i32)
                (i32.add (local.get 0) (i32.const 0x55))))
            """)
        let expression: [UInt8] = [0x20, 0, 0x41, 0xD5, 0, 0x6A, 0x0B]
        let offset = try #require(bytes.indices.first { bytes[$0...].starts(with: expression) })
        let changes: [[UInt8]] = [
            [0x20, 9, 0x41, 0xD5, 0, 0x6A, 0x0B],  // a local out of bounds
            [0x20, 0, 0x41, 0xD5, 0, 0x6A, 0x6A],  // too few operands, no `end`
            [0x20, 0, 0x0B, 0xD5, 0, 0x6A, 0x0B],  // code after `end`
            [0x20, 0, 0x0E, 0xFF, 0xFF, 0xFF, 0x7F],  // a `br_table` larger than the body
            [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF],
        ]
        for change in changes {
            let memory = UnsafeMutableRawBufferPointer.allocate(byteCount: bytes.count, alignment: 1)
            memory.copyBytes(from: bytes)
            nonisolated(unsafe) let owned = memory
            let module = try parseWasm(takingOwnershipOf: UnsafeRawBufferPointer(memory)) { _ in owned.deallocate() }
            let instance = try module.instantiate(store: Store(engine: Engine()))
            let call = try #require(instance.exports[function: "call"])
            UnsafeMutableRawBufferPointer(rebasing: memory[offset..<offset + change.count]).copyBytes(from: change)
            #expect(throws: WasmKitError.self, "\(change)") { try call([.i32(1)]) }
            withExtendedLifetime(module) {}
        }
    }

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
