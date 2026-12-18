#if os(Linux) && arch(x86_64) && !hasFeature(Embedded)
    import ArgumentParser
    import Foundation
    import Testing
    import WAT
    import WasmKit
    @testable import CLICommands

    @Suite struct IndexedContinuationManifestTests {
        @Test func roundTripAndInvalidRanges() throws {
            let module = try parseWasm(
                bytes: wat2wasm("(module (func (result i32) i32.const 5) (func (result i32) i32.const 9))"))
            let emitter = try CEmitter(module: module)
            let first = try emitter.emitCatalogCandidate(0, symbolPrefix: "wk_first") { _ in }
            let second = try emitter.emitCatalogCandidate(1, symbolPrefix: "wk_second") { _ in }
            let version = CEmitter.continuationFormatVersion
            let bytes = try IndexedContinuationManifest.encode(version: version, entries: [first, second])
            let manifest = try IndexedContinuationManifest(bytes: bytes)
            #expect(manifest.version == version)
            #expect(manifest.possibleBodySizes == Set(first.originalBodySizes).union(second.originalBodySizes))
            #expect(manifest.entries(for: first.instructionHash).map(\.identity) == [first.identity])
            #expect(Set(manifest.entries(for: nil).map(\.identity)) == [first.identity, second.identity])
            #expect(throws: ValidationError.self) {
                try IndexedContinuationManifest(bytes: bytes.dropLast())
            }
        }
    }
#endif
