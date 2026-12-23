/// The `dylink.0` custom section of a module that `wasm-ld -shared` produced.
///
/// > Note: <https://github.com/WebAssembly/tool-conventions/blob/main/DynamicLinking.md>
package struct DylinkSection: Equatable, Sendable {
    package struct ExportInfo: Equatable, Sendable {
        package var name: String
        package var flags: UInt32

        package init(name: String, flags: UInt32) {
            self.name = name
            self.flags = flags
        }

        package var isTLS: Bool { flags & 0x100 != 0 }
    }

    /// Bytes of memory the module's data and bss need.
    package var memorySize: UInt32
    /// Log2 of the alignment `memorySize` bytes need.
    package var memoryAlignment: UInt32
    /// Table slots the module's element segments need.
    package var tableSize: UInt32
    /// Log2 of the alignment `tableSize` slots need.
    package var tableAlignment: UInt32
    package var neededLibraries: [String]
    package var exports: [ExportInfo]

    package init(
        memorySize: UInt32 = 0, memoryAlignment: UInt32 = 0, tableSize: UInt32 = 0, tableAlignment: UInt32 = 0,
        neededLibraries: [String] = [], exports: [ExportInfo] = []
    ) {
        self.memorySize = memorySize
        self.memoryAlignment = memoryAlignment
        self.tableSize = tableSize
        self.tableAlignment = tableAlignment
        self.neededLibraries = neededLibraries
        self.exports = exports
    }

    /// Parses the payload of a `dylink.0` custom section.
    package init(bytes: ArraySlice<UInt8>) throws(WasmParserError) {
        self.init()
        var stream = ByteStream(StaticByteStreamSource(bytes: bytes))
        while try !stream.hasReachedEnd() {
            let type = try stream.consumeAny()
            let size = Int(try stream.parseUnsigned(UInt32.self))
            let start = stream.currentIndex
            switch type {
            case 1:
                memorySize = try stream.parseUnsigned()
                memoryAlignment = try stream.parseUnsigned()
                tableSize = try stream.parseUnsigned()
                tableAlignment = try stream.parseUnsigned()
            case 2:
                neededLibraries = try stream.parseVector { (stream) throws(WasmParserError) in
                    try stream.parseName()
                }
            case 3:
                exports = try stream.parseVector { (stream) throws(WasmParserError) in
                    let name = try stream.parseName()
                    let flags: UInt32 = try stream.parseUnsigned()
                    return ExportInfo(name: name, flags: flags)
                }
            default:
                _ = try stream.consume(count: size)
            }
            let consumed = stream.currentIndex - start
            guard consumed == size else {
                throw WasmParserError(message: .dylinkSubsectionSizeMismatch(type: type, expected: size, actual: consumed))
            }
        }
    }
}
