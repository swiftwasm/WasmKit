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

        @Test func bodySizeFilterKeepsGapsAcrossUnorderedRanges() throws {
            let module = try parseWasm(bytes: wat2wasm("(module (func (result i32) i32.const 5))"))
            let entry = try CEmitter(module: module).emitCatalogCandidate(0, symbolPrefix: "wk_entry") { _ in }
            let ranges: [ClosedRange<UInt32>] = [5...8, 1...3, 2...4, 10...12, 5...6]
            var bytes = try IndexedContinuationManifest.encode(
                version: CEmitter.continuationFormatVersion, entries: Array(repeating: entry, count: ranges.count))
            for (index, range) in ranges.enumerated() {
                // Each 24-byte record stores both size bounds after its hash.
                let offset = 12 + 24 * index + 8
                let bounds = [range.lowerBound.littleEndian, range.upperBound.littleEndian]
                bounds.withUnsafeBytes { bytes.replaceSubrange(offset..<(offset + $0.count), with: $0) }
            }
            let manifest = try IndexedContinuationManifest(bytes: bytes)
            #expect(manifest.possibleBodySizes == Set(1...8).union(10...12))
        }
    }
#endif
