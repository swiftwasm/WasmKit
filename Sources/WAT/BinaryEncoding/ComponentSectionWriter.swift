#if ComponentModel
    import ComponentModel

    /// Writes a component binary, batching consecutive entries of one section kind into one section.
    package struct ComponentSectionWriter {
        private var output = Encoder()
        private var section = Encoder()
        private var kind: ComponentSectionID?
        private var count: UInt32 = 0

        /// Creates a writer holding the component header.
        package init() {
            output.writeComponentHeader()
        }

        /// Appends one entry to a section of `kind`, starting a new section unless the previous entry had that kind.
        ///
        /// - Throws: The error from `body`, after discarding the bytes it wrote.
        package mutating func appendEntry<E: Error>(
            _ kind: ComponentSectionID, _ body: (inout Encoder) throws(E) -> Void
        ) throws(E) {
            if self.kind != kind {
                flushSection()
                self.kind = kind
            }
            let entryStart = section.output.count
            do {
                try body(&section)
            } catch {
                section.output.removeSubrange(entryStart...)
                if count == 0 { self.kind = nil }
                throw error
            }
            count += 1
        }

        /// Closes the open section, then appends a section of `kind` holding only `bytes`.
        package mutating func appendSection(_ kind: ComponentSectionID, bytes: [UInt8]) {
            flushSection()
            output.section(id: kind.rawValue) { encoder in
                encoder.output.append(contentsOf: bytes)
            }
        }

        /// Closes the open section and returns the component written so far.
        package mutating func finish() -> Encoder {
            flushSection()
            return output
        }

        private mutating func flushSection() {
            guard let kind else { return }
            output.section(id: kind.rawValue) { encoder in
                encoder.writeUnsignedLEB128(count)
                encoder.output.append(contentsOf: section.output)
            }
            section.output.removeAll(keepingCapacity: true)
            self.kind = nil
            count = 0
        }
    }
#endif
