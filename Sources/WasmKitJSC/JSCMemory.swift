#if canImport(JavaScriptCore)

    import JavaScriptCore
    import WasmTypes

    /// A WebAssembly memory of a ``JSCInstance``. It keeps the engine alive.
    ///
    /// Each access copies the bytes it covers into a host buffer and back.
    public final class JSCMemory: GuestMemory {
        let engine: JSCEngine
        let object: JSObjectRef
        private let bufferKey: JSStringRef
        private let byteLengthKey: JSStringRef
        private var view: (buffer: JSObjectRef, array: JSObjectRef)?

        convenience init?(
            exportedAs name: String, from exports: JSObjectRef, of interface: JSCModuleInterface,
            engine: JSCEngine
        ) throws(JSCError) {
            guard interface.exports[WasmName(name)] == .memory else { return nil }
            try self.init(engine: engine, object: engine.objectProperty(named: name, of: exports))
        }

        init(engine: JSCEngine, object: JSObjectRef) throws(JSCError) {
            self.engine = engine
            self.object = object
            let bufferKey = try JSCEngine.makeKey("buffer")
            do {
                self.byteLengthKey = try JSCEngine.makeKey("byteLength")
            } catch {
                // `deinit` does not run for a partly initialized object.
                JSStringRelease(bufferKey)
                throw error
            }
            self.bufferKey = bufferKey
            JSValueProtect(engine.context, object)
        }

        deinit {
            if let view {
                JSValueUnprotect(engine.context, view.array)
                JSValueUnprotect(engine.context, view.buffer)
            }
            JSValueUnprotect(engine.context, object)
            JSStringRelease(byteLengthKey)
            JSStringRelease(bufferKey)
        }

        public var byteCount: Int {
            get throws(JSCError) {
                // A temporary memory must outlive the calls below: `deinit` releases their keys.
                defer { withExtendedLifetime(self) {} }
                let buffer = try engine.objectProperty(named: bufferKey, of: object)
                let length = try engine.property(named: byteLengthKey, of: buffer)
                var exception: JSValueRef?
                let number = JSValueToNumber(engine.context, length, &exception)
                try engine.throwIfNeeded(exception)
                return Int(number)
            }
        }

        /// Runs `body` over a copy of the `count` bytes at `offset`, then copies the buffer back
        /// into the memory, also when `body` throws. An empty range runs `body` over an empty
        /// buffer with no base address.
        ///
        /// The copy back overwrites any write a guest function or another host access makes to the
        /// range during `body`.
        ///
        /// - Throws: ``JSCTrap`` of kind ``JSCTrap/Kind/outOfBoundsMemoryAccess`` when the range does not lie
        ///   inside the memory. ``JSCError`` when `count` is negative. What `body` throws.
        public func withUnsafeMutableBufferPointer<T>(
            offset: UInt, count: Int, _ body: (UnsafeMutableRawBufferPointer) throws -> T
        ) throws -> T {
            guard count >= 0 else {
                throw JSCError(message: "cannot access a negative byte count, \(count)")
            }
            guard count > 0 else { return try body(UnsafeMutableRawBufferPointer(start: nil, count: 0)) }
            let inside = try withGuestBytes { guest -> UnsafeMutableRawBufferPointer? in
                guard offset <= UInt(guest.count), UInt(count) <= UInt(guest.count) - offset else { return nil }
                let copy = UnsafeMutableRawBufferPointer.allocate(byteCount: count, alignment: 16)
                copy.copyMemory(from: UnsafeRawBufferPointer(rebasing: guest[Int(offset)..<(Int(offset) + count)]))
                return copy
            }
            guard let copy = inside else {
                throw JSCTrap(kind: .outOfBoundsMemoryAccess, text: "Out of bounds memory access")
            }
            defer { copy.deallocate() }
            // The guest bytes are located after `body` returns: a `memory.grow` inside it replaces
            // the buffer.
            func copyBack() throws(JSCError) {
                try withGuestBytes { guest in
                    UnsafeMutableRawBufferPointer(rebasing: guest[Int(offset)..<(Int(offset) + count)])
                        .copyMemory(from: UnsafeRawBufferPointer(copy))
                }
            }
            let result: T
            do {
                result = try body(copy)
            } catch {
                try copyBack()
                throw error
            }
            try copyBack()
            return result
        }

        /// Runs `body` over the memory's bytes in place.
        ///
        /// Goes through a `Uint8Array`: `JSObjectGetArrayBufferBytesPtr` refuses a wasm memory's
        /// buffer. A `memory.grow` replaces `memory.buffer` and leaves an old view reporting
        /// out-of-bounds. `body` must not run JavaScript: it could move the bytes.
        private func withGuestBytes<R>(
            _ body: (UnsafeMutableRawBufferPointer) throws(JSCError) -> R
        ) throws(JSCError) -> R {
            // A temporary memory must outlive `body`: `deinit` unprotects the view it reads.
            defer { withExtendedLifetime(self) {} }
            let buffer = try engine.objectProperty(named: bufferKey, of: object)
            let array: JSObjectRef
            if let view, JSValueIsStrictEqual(engine.context, view.buffer, buffer) {
                array = view.array
            } else {
                array = try makeView(over: buffer)
            }
            var exception: JSValueRef?
            let count = JSObjectGetTypedArrayLength(engine.context, array, &exception)
            try engine.throwIfNeeded(exception)
            let base = JSObjectGetTypedArrayBytesPtr(engine.context, array, &exception)
            try engine.throwIfNeeded(exception)
            guard let base else {
                throw JSCError(message: "memory.buffer has no backing store")
            }
            return try body(UnsafeMutableRawBufferPointer(start: base, count: count))
        }

        private func makeView(over buffer: JSObjectRef) throws(JSCError) -> JSObjectRef {
            var exception: JSValueRef?
            let array = JSObjectCallAsConstructor(
                engine.context, try engine.intrinsic(.uint8Array), 1, [buffer], &exception)
            try engine.throwIfNeeded(exception)
            guard let array else {
                throw JSCError(message: "new Uint8Array(memory.buffer) returned null")
            }
            JSValueProtect(engine.context, buffer)
            JSValueProtect(engine.context, array)
            if let view {
                JSValueUnprotect(engine.context, view.array)
                JSValueUnprotect(engine.context, view.buffer)
            }
            view = (buffer, array)
            return array
        }
    }

#endif
