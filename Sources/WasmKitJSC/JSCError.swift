#if canImport(JavaScriptCore)

    package struct JSCError: Error, CustomStringConvertible {
        package var message: String
        package var description: String { message }

        package init(message: String) {
            self.message = message
        }
    }

#endif
