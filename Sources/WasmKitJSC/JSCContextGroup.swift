#if canImport(JavaScriptCore)

    import JavaScriptCore

    package final class JSCContextGroup {
        let group: JSContextGroupRef

        package init() throws(JSCError) {
            guard let group = JSContextGroupCreate() else {
                throw JSCError(message: "could not create a JavaScriptCore context group")
            }
            self.group = group
        }

        deinit {
            JSContextGroupRelease(group)
        }
    }

#endif
