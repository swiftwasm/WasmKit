#if canImport(JavaScriptCore)

    /// What a host function receives to reach the instance that called it.
    public final class JSCCaller {
        /// The instance that called the host function, or nil after the instance is freed and while
        /// its start function runs.
        ///
        /// The reference is weak: the instance retains its host functions, and each retains this
        /// caller.
        public internal(set) weak var instance: JSCInstance?

        init() {}
    }

#endif
