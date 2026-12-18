#if canImport(JavaScriptCore)

    /// A failure raised by JavaScriptCore or by this module.
    public struct JSCError: Error, CustomStringConvertible {
        public var message: String
        public var description: String { message }

        init(message: String) {
            self.message = message
        }
    }

#endif
