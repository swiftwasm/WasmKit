import Testing
import WasmParser

@Suite struct DylinkSectionTests {
    @Test func parseMemoryInfo() throws {
        // The dylink.0 payloads of the side-simple and side-swiftpm manifests.
        #expect(try DylinkSection(bytes: [0x01, 0x05, 0x94, 0x02, 0x03, 0x00, 0x00]) == DylinkSection(memorySize: 276, memoryAlignment: 3))
        #expect(try DylinkSection(bytes: [0x01, 0x05, 0xa0, 0x35, 0x04, 0x06, 0x00]) == DylinkSection(memorySize: 6816, memoryAlignment: 4, tableSize: 6))
    }

    @Test func parseNeededLibrariesAndExportInfo() throws {
        let section = try DylinkSection(bytes: [
            0x02, 0x08, 0x02, 0x04, 0x6c, 0x69, 0x62, 0x61, 0x01, 0x62,  // NEEDED ["liba", "b"]
            0x03, 0x08, 0x02, 0x01, 0x78, 0x80, 0x02, 0x01, 0x79, 0x00,  // EXPORT_INFO [x: 0x100, y: 0]
        ])
        #expect(section.neededLibraries == ["liba", "b"])
        #expect(section.exports == [.init(name: "x", flags: 0x100), .init(name: "y", flags: 0)])
        #expect(section.exports.map(\.isTLS) == [true, false])
    }

    @Test func skipUnknownSubsections() throws {
        let section = try DylinkSection(bytes: [
            0x04, 0x03, 0x01, 0x02, 0x03,  // IMPORT_INFO
            0x7f, 0x00,  // unassigned type, empty
            0x01, 0x04, 0x10, 0x04, 0x00, 0x00,
        ])
        #expect(section == DylinkSection(memorySize: 16, memoryAlignment: 4))
    }

    @Test func parseEmptyPayload() throws {
        #expect(try DylinkSection(bytes: []) == DylinkSection())
    }

    @Test func rejectSubsectionSizeMismatch() {
        let error = #expect(throws: WasmParserError.self) {
            try DylinkSection(bytes: [0x01, 0x06, 0x94, 0x02, 0x03, 0x00, 0x00, 0x00])
        }
        #expect(error?.description == "dylink.0 subsection 1 has size 6 but its contents take 5 bytes")
    }

    @Test func rejectTruncatedSubsection() {
        let error = #expect(throws: WasmParserError.self) {
            try DylinkSection(bytes: [0x01, 0x05, 0x94])
        }
        #expect(error?.description == "Unexpected end of byte sequence. at offset 0x3")
    }
}
