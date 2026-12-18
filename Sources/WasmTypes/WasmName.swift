/// A name compared by its UTF-8 bytes, as Wasm compares names. `String` equality also equates
/// canonically equivalent scalar sequences, such as U+00C5 and U+212B.
package struct WasmName: Hashable, Sendable {
    let text: String

    package init(_ text: String) {
        // A bridged `NSString` would otherwise be transcoded again on every `==` and `hash`.
        var text = text
        text.makeContiguousUTF8()
        self.text = text
    }

    package static func == (lhs: WasmName, rhs: WasmName) -> Bool {
        var left = lhs.text
        var right = rhs.text
        return left.withUTF8 { leftBytes in
            right.withUTF8 { leftBytes.elementsEqual($0) }
        }
    }

    package func hash(into hasher: inout Hasher) {
        var text = text
        text.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
        // No UTF-8 byte is 0xFF. Ending with it keeps consecutive names apart in one hash.
        hasher.combine(0xFF as UInt8)
    }
}
