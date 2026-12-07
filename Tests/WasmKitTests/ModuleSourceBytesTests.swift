#if JavaScriptCoreBackend && canImport(JavaScriptCore)

    import Foundation
    import Testing
    import WAT

    @testable import WasmKit

    @Suite
    struct ModuleSourceBytesTests {
        static func javaScriptCoreEngine() -> Engine {
            Engine(configuration: EngineConfiguration(executionBackend: .javaScriptCore))
        }

        @Test
        func inMemoryParsePreservesBinary() throws {
            let binary = try wat2wasm("(module (func (export \"answer\") (result i32) i32.const 42))")
            let module = try parseWasm(bytes: binary, engine: Self.javaScriptCoreEngine())
            #expect(module.sourceBytes.map(Array.init) == binary)
        }

        @Test
        func sliceParsePreservesOnlySlice() throws {
            let binary = try wat2wasm("(module)")
            let padded = [0xFF] + binary + [0xFF]
            let module = try parseWasm(bytes: padded[1..<(padded.count - 1)], engine: Self.javaScriptCoreEngine())
            #expect(module.sourceBytes.map(Array.init) == binary)
        }

        @Test
        func fileParsePreservesBinary() throws {
            let binary = try wat2wasm("(module (func (export \"answer\") (result i32) i32.const 42))")
            try withTemporaryFile(pathExtension: "wasm", containing: binary) { path in
                let module = try parseWasm(filePath: path, engine: Self.javaScriptCoreEngine())
                #expect(module.sourceBytes.map(Array.init) == binary)
            }
        }

        @Test
        func largeFileParsePreservesBinary() throws {
            let padding = String(repeating: "a", count: 150_000)
            let binary = try wat2wasm("(module (memory 3) (data (i32.const 0) \"\(padding)\"))")
            try #require(binary.count > 2 * 64 * 1024)
            try withTemporaryFile(pathExtension: "wasm", containing: binary) { path in
                let module = try parseWasm(filePath: path, engine: Self.javaScriptCoreEngine())
                #expect(module.sourceBytes.map(Array.init) == binary)
            }
        }

        @Test
        func fileHandleParsePreservesBinaryFromCurrentOffset() throws {
            let binary = try wat2wasm("(module (func (export \"answer\") (result i32) i32.const 42))")
            try withTemporaryFile(pathExtension: "wasm", containing: [0xFF] + binary) { path in
                let fileHandle = open(path, O_RDONLY)
                try #require(fileHandle >= 0)
                defer { close(fileHandle) }
                try #require(lseek(fileHandle, 1, SEEK_SET) == 1)
                let module = try parseWasm(fileHandle: fileHandle, engine: Self.javaScriptCoreEngine())
                #expect(module.sourceBytes.map(Array.init) == binary)
            }
        }

        @Test
        func interpreterEngineKeepsNoBinary() throws {
            let binary = try wat2wasm("(module)")
            #expect(try parseWasm(bytes: binary, engine: Engine()).sourceBytes == nil)
            try withTemporaryFile(pathExtension: "wasm", containing: binary) { path in
                let module = try parseWasm(filePath: path, engine: Engine())
                #expect(module.sourceBytes == nil)
            }
        }
    }

#endif
