import Foundation
import Testing
import WAT
import WasmKit
import WasmParser

/// Modules parsed from a file mapped with `ByteSlice(mappingFileAt:)`, whose
/// function bodies and data segments refer to the mapping.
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

    @Test func parsesAndRunsAMappedModule() throws {
        let bytes = try wat2wasm(Self.wat)
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("MappedModuleTests-\(UUID().uuidString).wasm").path
        try Data(bytes).write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }

        let mapped = try ByteSlice(mappingFileAt: path)
        #expect(mapped == ByteSlice(bytes))
        #expect(Array(mapped) == bytes)

        let module = try parseWasm(bytes: mapped)
        let store = Store(engine: Engine())
        let instance = try module.instantiate(store: store)
        let load = try #require(instance.exports[function: "load"])
        let initialize = try #require(instance.exports[function: "init"])
        #expect(try load([.i32(16)]) == [.i32(UInt32(UInt8(ascii: "m")))])
        #expect(try load([.i32(21)]) == [.i32(UInt32(UInt8(ascii: "d")))])
        try initialize([.i32(100)])
        #expect(try load([.i32(102)]) == [.i32(3)])
    }

    @Test func mapsAnEmptyFile() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("MappedModuleTests-\(UUID().uuidString).wasm").path
        try Data().write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }

        let mapped = try ByteSlice(mappingFileAt: path)
        #expect(mapped.isEmpty)
        #expect(throws: (any Error).self) { try parseWasm(bytes: mapped) }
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
        #expect(ByteSlice() == [])
    }
}
