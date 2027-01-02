#if canImport(JavaScriptCore)

    import JavaScriptCore

    extension JSCEngine {
        func stashHostError(_ error: any Error) {
            if pendingHostError == nil { pendingHostError = error }
        }

        func throwIfNeeded(_ exception: JSValueRef?) throws(JSCError) {
            guard let exception else { return }
            throw JSCError(message: describe(exception))
        }

        func describe(_ value: JSValueRef) -> String {
            guard let string = JSValueToStringCopy(context, value, nil) else { return "<unprintable>" }
            defer { JSStringRelease(string) }
            return JSCEngine.text(of: string)
        }

        /// A JS `Error` with `message`, its message alone when JavaScriptCore cannot create the
        /// `Error`, or `undefined` when it cannot create the message either.
        static func makeError(_ message: String, in context: JSContextRef) -> JSValueRef {
            let text: JSValueRef
            do {
                text = try makeString(message, in: context)
            } catch {
                return JSValueMakeUndefined(context)
            }
            return withUnsafePointer(to: Optional(text)) { JSObjectMakeError(context, 1, $0, nil) } ?? text
        }

        private static func makeString(_ text: String, in context: JSContextRef) throws(JSCError) -> JSValueRef {
            let string = try makeKey(text)
            defer { JSStringRelease(string) }
            guard let value = JSValueMakeString(context, string) else {
                throw JSCError(message: "could not create the string '\(text)'")
            }
            return value
        }

        /// Runs guest code and returns its result, or the error the guest code ended with.
        ///
        /// Returns the first error a host function throws during `body`, also when a guest `catch_all`
        /// caught the exception raised for it.
        func runGuest(_ body: (UnsafeMutablePointer<JSValueRef?>) -> JSValueRef?) -> Result<JSValueRef?, any Error> {
            let outer = pendingHostError
            pendingHostError = nil
            defer { pendingHostError = outer }
            var exception: JSValueRef?
            let result = body(&exception)
            if let hostError = pendingHostError { return .failure(hostError) }
            if let exception { return .failure(error(raisedBy: exception)) }
            return .success(result)
        }

        /// The guest trap `exception` reports, or nil when it is not one.
        ///
        /// Classified by the exception's class. A guest `throw` arrives as a
        /// `WebAssembly.Exception` with an `undefined` message, and a `TypeError` from
        /// JavaScriptCore is not a trap.
        func trap(from exception: JSValueRef) throws(JSCError) -> JSCTrap? {
            guard let object = JSValueToObject(context, exception, nil) else { return nil }
            if try isInstance(exception, of: .runtimeError) {
                let message = try message(of: object)
                return JSCTrap(message: message)
            }
            // Stack exhaustion is the one trap JavaScriptCore reports as a plain JS error.
            if try isInstance(exception, of: .rangeError) {
                let trap = try JSCTrap(message: message(of: object))
                if trap.kind == .stackOverflow { return trap }
            }
            return nil
        }

        func isGuestException(_ exception: JSValueRef) throws(JSCError) -> Bool {
            try isInstance(exception, of: .exception)
        }

        private func error(raisedBy exception: JSValueRef) -> any Error {
            do {
                if let trap = try trap(from: exception) { return trap }
                if try isGuestException(exception) { return JSCGuestException() }
                return JSCError(message: describe(exception))
            } catch {
                return JSCError(message: "could not classify '\(describe(exception))': \(error.message)")
            }
        }

        private func message(of object: JSObjectRef) throws(JSCError) -> String {
            describe(try property(named: "message", of: object))
        }

        private func isInstance(_ value: JSValueRef, of kind: Intrinsic) throws(JSCError) -> Bool {
            let constructor = try intrinsic(kind)
            var exception: JSValueRef?
            let isInstance = JSValueIsInstanceOfConstructor(context, value, constructor, &exception)
            try throwIfNeeded(exception)
            return isInstance
        }
    }

#endif
