#if os(Linux) && arch(x86_64) && !hasFeature(Embedded)
    import ArgumentParser
    import Foundation
    import WasmKit

    /// The index records the instruction hash, possible guest body sizes and
    /// JSON payload range for each entry. All integers are little-endian.
    struct IndexedContinuationManifest {
        static let filename = "catalog.wkcat"
        private static let magic = Data("WKCI".utf8)
        private static let headerSize = 12
        private static let recordSize = 24

        let version: Int
        let possibleBodySizes: Set<Int>
        private let bytes: Data
        private let buckets: [UInt64: [Range<Int>]]

        init(bytes: Data) throws {
            let invalidIndex = ValidationError("invalid indexed continuation catalog")
            guard bytes.count >= Self.headerSize, bytes.prefix(4) == Self.magic else { throw invalidIndex }
            let result = try bytes.withUnsafeBytes { buffer in
                func word(at offset: Int) -> Int {
                    Int(UInt32(littleEndian: buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
                }
                let version = word(at: 4)
                let count = word(at: 8)
                guard count <= (buffer.count - Self.headerSize) / Self.recordSize else { throw invalidIndex }
                let payload = Self.headerSize + count * Self.recordSize
                var buckets: [UInt64: [Range<Int>]] = [:]
                var sizeRanges: [ClosedRange<Int>] = []
                sizeRanges.reserveCapacity(count)
                for index in 0..<count {
                    let offset = Self.headerSize + index * Self.recordSize
                    let hash = UInt64(littleEndian: buffer.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
                    let lo = word(at: offset + 8)
                    let hi = word(at: offset + 12)
                    let start = payload + word(at: offset + 16)
                    let size = word(at: offset + 20)
                    // Every normalized byte is emitted as two hex digits and
                    // i64.const occupies two normalized bytes and can add
                    // nine bytes in the guest. Limit the expanded size filter.
                    let expansion = version >= CEmitter.literalContinuationFormatVersion ? 5 : 4
                    guard lo <= hi, lo <= size / 2, hi - lo <= expansion * lo,
                        start <= buffer.count, size > 0, size <= buffer.count - start
                    else { throw invalidIndex }
                    sizeRanges.append(lo...hi)
                    buckets[hash, default: []].append(start..<(start + size))
                }
                // Bound-literal entries often have overlapping size ranges.
                // In order of lower bound, only insert the uncovered suffix
                // of each range, keeping holes in the union intact.
                sizeRanges.sort { $0.lowerBound < $1.lowerBound }
                var sizes: Set<Int> = []
                var coveredThrough = -1
                for range in sizeRanges where range.upperBound > coveredThrough {
                    sizes.formUnion(max(range.lowerBound, coveredThrough + 1)...range.upperBound)
                    coveredThrough = range.upperBound
                }
                return (version, sizes, buckets)
            }
            version = result.0
            possibleBodySizes = result.1
            buckets = result.2
            self.bytes = bytes
        }

        func entries(for hash: UInt64?) -> [ContinuationCatalogEntry] {
            let ranges = hash.map { buckets[$0] ?? [] } ?? buckets.values.flatMap { $0 }
            guard !ranges.isEmpty else { return [] }
            let decoder = JSONDecoder()
            return ranges.compactMap { range in
                let start = bytes.startIndex + range.lowerBound
                let end = bytes.startIndex + range.upperBound
                return try? decoder.decode(ContinuationCatalogEntry.self, from: bytes[start..<end])
            }
        }

        static func encode(version: Int, entries: [ContinuationCatalogEntry]) throws -> Data {
            func append<T: FixedWidthInteger>(_ value: T, to bytes: inout Data) {
                withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
            }
            func word(_ value: Int) throws -> UInt32 {
                guard let value = UInt32(exactly: value) else {
                    throw ValidationError("indexed continuation catalog exceeds the file format limits")
                }
                return value
            }
            var index = magic
            append(try word(version), to: &index)
            append(try word(entries.count), to: &index)
            var payload = Data()
            let encoder = JSONEncoder()
            encoder.userInfo[ContinuationCatalogKey.compactEncoding] = true
            for entry in entries {
                let bytes = try encoder.encode(entry)
                let sizes = entry.originalBodySizes
                append(entry.instructionHash, to: &index)
                append(try word(sizes.lowerBound), to: &index)
                append(try word(sizes.upperBound), to: &index)
                append(try word(payload.count), to: &index)
                append(try word(bytes.count), to: &index)
                payload.append(bytes)
            }
            index.append(payload)
            return index
        }
    }
#endif
