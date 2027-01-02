#if canImport(JavaScriptCore)

    extension String {
        /// The string with Swift's ASCII escapes, such as `\u{212B}`, for a guest name in a message.
        /// Names differing only by Unicode normalization then read differently.
        var asciiEscaped: String {
            unicodeScalars.map { $0.escaped(asASCII: true) }.joined()
        }
    }

#endif
