#if canImport(JavaScriptCore)

    import JavaScriptCore

    extension JSCEngine {
        /// Runs `body` with `value` protected from garbage collection, and returns its result.
        ///
        /// `JSValueRef.h` asks for protection of a value stored in a global or on the heap. A local needs none.
        /// Callers still protect a local they use across a call that runs JavaScript, since the optimizer
        /// decides where the local is kept.
        func withProtected<T, E: Error>(_ value: JSValueRef, _ body: () throws(E) -> T) throws(E) -> T {
            JSValueProtect(context, value)
            defer { JSValueUnprotect(context, value) }
            return try body()
        }
    }

#endif
