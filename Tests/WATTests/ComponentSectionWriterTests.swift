#if ComponentModel
    import ComponentModel
    import Testing

    @testable import WAT

    struct ComponentSectionWriterTests {
        private static let header: [UInt8] = [0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00]

        @Test
        func consecutiveEntriesOfOneKindShareASection() {
            var writer = ComponentSectionWriter()
            writer.appendEntry(.type) { $0.output.append(0xAA) }
            writer.appendEntry(.type) { $0.output.append(0xBB) }
            writer.appendEntry(.import) { $0.output.append(0xCC) }
            writer.appendEntry(.type) { $0.output.append(0xDD) }
            #expect(
                writer.finish().output == Self.header + [
                    0x07, 0x03, 0x02, 0xAA, 0xBB,
                    0x0A, 0x02, 0x01, 0xCC,
                    0x07, 0x02, 0x01, 0xDD,
                ])
        }

        @Test
        func appendSectionClosesTheOpenSection() {
            var writer = ComponentSectionWriter()
            writer.appendEntry(.type) { $0.output.append(0xAA) }
            writer.appendSection(.coreModule, bytes: [0x01, 0x02])
            writer.appendEntry(.type) { $0.output.append(0xBB) }
            #expect(
                writer.finish().output == Self.header + [
                    0x07, 0x02, 0x01, 0xAA,
                    0x01, 0x02, 0x01, 0x02,
                    0x07, 0x02, 0x01, 0xBB,
                ])
        }

        @Test
        func finishWithoutEntriesWritesOnlyTheHeader() {
            var writer = ComponentSectionWriter()
            #expect(writer.finish().output == Self.header)
        }

        private struct Failure: Error {}

        @Test
        func entryThatThrowsLeavesNoPartialBytes() {
            var writer = ComponentSectionWriter()
            writer.appendEntry(.type) { $0.output.append(0xAA) }
            #expect(throws: Failure.self) {
                try writer.appendEntry(.type) { (encoder: inout Encoder) throws(Failure) in
                    encoder.output.append(0xBB)
                    throw Failure()
                }
            }
            writer.appendEntry(.type) { $0.output.append(0xCC) }
            #expect(writer.finish().output == Self.header + [0x07, 0x03, 0x02, 0xAA, 0xCC])
        }

        @Test
        func firstEntryOfANewKindThatThrowsOpensNoSection() {
            var writer = ComponentSectionWriter()
            writer.appendEntry(.type) { $0.output.append(0xAA) }
            #expect(throws: Failure.self) {
                try writer.appendEntry(.import) { (encoder: inout Encoder) throws(Failure) in
                    encoder.output.append(0xBB)
                    throw Failure()
                }
            }
            #expect(writer.finish().output == Self.header + [0x07, 0x02, 0x01, 0xAA])
        }
    }
#endif
