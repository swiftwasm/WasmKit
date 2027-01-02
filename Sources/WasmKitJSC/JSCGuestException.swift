#if canImport(JavaScriptCore)

    /// A guest `throw` that reached the host.
    ///
    /// Carries no payload: a `WebAssembly.Exception` answers only `is(tag)` and `getArg(tag, index)`,
    /// and both need the thrown tag already in hand.
    public struct JSCGuestException: Error {
        init() {}
    }

#endif
