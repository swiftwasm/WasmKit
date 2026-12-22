#if os(Linux) && (arch(x86_64) || arch(arm64)) && !hasFeature(Embedded)
    #if canImport(Glibc)
        import Glibc
    #elseif canImport(Musl)
        import Musl
    #endif
    import WasmParser
    import WasmTypes
    import _CWasmKit

    /// Native code for guest functions that was compiled ahead of time, and that any module
    /// containing the same functions can use.
    ///
    /// Swift macro plugins are mostly made of the same libraries: the parser, the syntax tree and the
    /// standard library. An accelerator is built once from modules linked with those libraries, and then
    /// speeds up plugins it has never seen. It generates no code at run time. A function is matched by
    /// its whole body, so a function that differs in any way is interpreted as usual.
    ///
    /// The library is native code that runs in this process, so load only one you trust. The guest does
    /// not have to be trusted.
    public final class Accelerator {
        /// What an accelerator did for one instance.
        package struct Statistics {
            package var nativeFunctions: Int
            package var interpretedFunctions: Int
            /// Calls from the VM to native code, and from native code to the VM or the host.
            package var entries: UInt64
            package var calls: UInt64
        }

        package static func statistics(of instance: Instance) -> Statistics? {
            instance.store.acceleratorActivations[instance.handle].map {
                Statistics(
                    nativeFunctions: $0.nativeFunctionCount, interpretedFunctions: $0.interpretedFunctionCount,
                    entries: $0.transitions.entries, calls: $0.transitions.calls)
            }
        }

        private let library: UnsafeMutableRawPointer
        private let info: wk_accelerator_info

        /// Loads the accelerator library at `path`.
        public init(path: String) throws {
            // A bare name would be looked up on the system's library path.
            guard let library = dlopen(path.contains("/") ? path : "./" + path, RTLD_NOW | RTLD_LOCAL) else {
                throw AOTError("could not load the accelerator: \(dlerror().map { String(cString: $0) } ?? path)")
            }
            typealias Info = @convention(c) () -> UnsafePointer<wk_accelerator_info>
            guard let symbol = dlsym(library, "wk_accelerator") else {
                dlclose(library)
                throw AOTError("\(path) is not an accelerator")
            }
            let info = unsafeBitCast(symbol, to: Info.self)().pointee
            guard info.version == WASMKIT_ACCELERATOR_VERSION, info.convention == wasmkit_tc_calling_convention(),
                Int(info.instance_size) == MemoryLayout<wk_instance>.size
            else {
                dlclose(library)
                throw AOTError("\(path) was built for a different version of WasmKit")
            }
            self.library = library
            self.info = info
        }

        deinit { dlclose(library) }

        /// The number of distinct functions and signatures in the library.
        package var entryCount: Int { Int(info.count) }

        package func contains(_ key: (UInt64, UInt64)) -> Bool { lookup(key) != nil }

        /// Whether the library has native code for a function. `index` doesn't count imports.
        package func hasCode(forFunction index: Int, in module: Module) throws -> Bool {
            try body(index, in: module) != nil
        }

        /// The form of a function the library has native code for, with that code.
        private func body(_ index: Int, in module: Module) throws -> (body: AcceleratorBody, found: Entry)? {
            try AcceleratorBody.find(index, in: module, lookup: lookup, addressSites: addressSites)
        }

        /// Where addresses are in the library's functions of a shape. See `AcceleratorBody.find`.
        private func addressSites(_ shape: UInt64) -> [[Int]] {
            var low = 0
            var high = Int(info.shape_count)
            while low < high {
                let middle = (low + high) / 2
                if info.shapes[middle].key < shape { low = middle + 1 } else { high = middle }
            }
            var result: [[Int]] = []
            while low < Int(info.shape_count), info.shapes[low].key == shape {
                let first = Int(info.shapes[low].first_site)
                result.append((first..<first + Int(info.shapes[low].site_count)).map { Int(info.sites[$0]) })
                low += 1
            }
            return result
        }

        private struct Entry {
            let code: UnsafeRawPointer
            let extra: Int32
            let extraCode: UnsafeRawPointer
        }

        private func lookup(_ key: (UInt64, UInt64)) -> Entry? {
            var low = 0
            var high = Int(info.count)
            while low < high {
                let middle = (low + high) / 2
                let entry = info.entries + middle
                let candidate = entry.pointee.key
                if candidate == key {
                    let code = UnsafeRawPointer(entry) + MemoryLayout<wk_accelerator_entry>.offset(of: \.code)!
                    let extra = UnsafeRawPointer(entry) + MemoryLayout<wk_accelerator_entry>.offset(of: \.extra)!
                    return Entry(
                        code: code + Int(entry.pointee.code), extra: entry.pointee.extra,
                        extraCode: extra + Int(entry.pointee.extra))
                }
                if candidate < key { low = middle + 1 } else { high = middle }
            }
            return nil
        }

        /// Attaches the accelerator to an instance, if both can work together.
        func activate(module: Module, instance: InternalInstance, store: Store) {
            let configuration = store.engine.configuration
            guard configuration.threadingModel == .direct, !configuration.epochInterruption, !configuration.fuelMetering,
                store.engine.interceptor == nil, !instance.isDebuggable,
                module.tags.isEmpty, instance.memories.count <= 1, instance.tables.count <= 1,
                module.imports.allSatisfy({
                    switch $0.descriptor {
                    case .function, .memory, .table: return true
                    default: return false
                    }
                }),
                instance.memories.allSatisfy({ $0.withValue { !$0.limit.isMemory64 && !$0.limit.shared } }),
                instance.tables.allSatisfy({ !$0.limits.isMemory64 && $0.tableType.elementType == .funcRef })
            else { return }
            store.acceleratorActivations[instance] = Activation(accelerator: self, module: module, instance: instance, store: store)
        }

        /// An accelerator bound to one instance.
        ///
        /// Functions bind when they are first reached, from either tier, so a plugin pays only for what it
        /// runs. Until then, a link to a function goes to its fallback record, whose adapter asks for it to
        /// be bound.
        final class Activation {
            typealias Link = UnsafeMutablePointer<wk_link>
            private enum Binding { case unresolved, native, interpreted }

            private let accelerator: Accelerator
            private let module: Module
            private let instance: InternalInstance
            private unowned let store: Store
            private let context: UnsafeMutablePointer<wk_instance>
            private let importCount: Int

            private var bindings: [Binding]
            private var records: [Link?]
            /// One record of `WK_FALLBACK_RECORD_WORDS` for each function.
            private let fallbacks: Link
            /// Link words that go to a function's fallback record.
            private var pendingLinks: [Int: [Link]] = [:]
            /// Functions of other instances and the host that are reachable only through the table.
            private var foreign: [InternalFunction] = []
            private var foreignRecords: [InternalFunction: Link] = [:]
            private var adapters: [InternedFuncType: Entry] = [:]
            private var allocations: [UnsafeMutableRawPointer] = []

            private var table: UnsafeMutablePointer<wk_table_entry>?
            /// The table elements that hold each function, as lists linked through `nextElement`.
            private var firstElement: [Int32] = []
            private var nextElement: [Int32] = []

            /// The functions bound to native code, and the ones the VM runs for native callers.
            private(set) var nativeFunctionCount = 0
            private(set) var interpretedFunctionCount = 0
            /// Calls into native code from the VM, and from native code to the VM or the host.
            var transitions: (entries: UInt64, calls: UInt64) { (context.pointee.entries, context.pointee.vm_calls) }

            init(accelerator: Accelerator, module: Module, instance: InternalInstance, store: Store) {
                self.accelerator = accelerator
                self.module = module
                self.instance = instance
                self.store = store
                importCount = module.importedFunctionTypes.count
                let count = instance.functions.count
                bindings = Array(repeating: .unresolved, count: count)
                records = Array(repeating: nil, count: count)
                let words = count * WK_FALLBACK_RECORD_WORDS
                fallbacks = calloc(max(words, 1), MemoryLayout<wk_link>.stride).bindMemory(to: wk_link.self, capacity: words)
                context = .allocate(capacity: 1)
                context.initialize(to: wk_instance())
                context.pointee.host = Unmanaged.passUnretained(self).toOpaque()
                context.pointee.resume = (accelerator.info.resume, UInt64(UInt(bitPattern: context)))
                context.pointee.stack_end_offset = UInt64(Execution.continuationStackEndOffset(store: store))
                context.pointee.resolve = { Activation.of($0).resolve(Int($1)) }
                context.pointee.call_host = { Activation.of($0).callHost(Int($1), $2) }
                context.pointee.grow = { Activation.of($0).grow($1) }
                context.pointee.sync_table = { Activation.of($0).mirrorTable() }
                context.pointee.raise = { Activation.of($0).raise($1, state: $2, sp: $3, pc: $4) }
                if let table = instance.tables.first {
                    context.pointee.table_epoch = table.withValue {
                        $0.elements.withUnsafeEpoch { UnsafePointer($0) }
                    }
                    mirrorTable()
                } else {
                    let epoch = calloc(1, 8)!
                    allocations.append(epoch)
                    context.pointee.table_epoch = UnsafePointer(epoch.assumingMemoryBound(to: UInt64.self))
                }
            }

            deinit {
                for allocation in allocations { free(allocation) }
                free(table)
                free(fallbacks)
                context.deallocate()
            }

            private static func of(_ context: UnsafeMutablePointer<wk_instance>) -> Activation {
                Unmanaged<Activation>.fromOpaque(context.pointee.host!).takeUnretainedValue()
            }

            // MARK: Binding

            private func adapter(for type: InternedFuncType) -> Entry? {
                if let adapter = adapters[type] { return adapter }
                guard let key = AcceleratorBody.signatureKey(store.engine.resolveType(type)),
                    let adapter = accelerator.lookup(key)
                else { return nil }
                adapters[type] = adapter
                return adapter
            }

            private static func code(_ entry: Entry) -> wk_link {
                wk_link(bits: UInt64(UInt(bitPattern: entry.code)))
            }

            /// The record native code calls a function through for now. `nil` if its signature is not in the
            /// accelerator, in which case no native body can call it either.
            private func record(for index: Int) -> Link? {
                if let record = records[index] { return record }
                let record = fallbacks + index * WK_FALLBACK_RECORD_WORDS
                if record[0].bits == 0 {
                    guard let adapter = adapter(for: instance.functions[index].type) else { return nil }
                    record[0] = Self.code(adapter)
                    record[WK_RECORD_INDEX].bits = UInt64(index)
                }
                return record
            }

            /// Binds a function to its native body.
            private func bind(_ index: Int) -> Link? {
                if bindings[index] != .unresolved { return records[index] }
                // Decide once. A body that fails to parse is left for the interpreter to report.
                bindings[index] = .interpreted
                guard index >= importCount,
                    let found = try? accelerator.body(index - importCount, in: module),
                    Int(found.found.extra) == found.body.slots.count
                else { return nil }
                let (body, entry) = found
                let record = calloc(body.slots.count + 1, MemoryLayout<wk_link>.stride)
                    .bindMemory(to: wk_link.self, capacity: body.slots.count + 1)
                var links: [(callee: Int, link: Link)] = []
                record[0] = Self.code(entry)
                for (position, slot) in body.slots.enumerated() {
                    let link = record + position + 1
                    switch slot {
                    case .callee(let callee):
                        let callee = Int(callee)
                        // A function that calls itself goes straight to its own record.
                        guard let target = callee == index ? record : self.record(for: callee) else {
                            free(record)
                            return nil
                        }
                        link.pointee.target = UnsafePointer(target)
                        if callee != index, records[callee] == nil { links.append((callee, link)) }
                    case .global(let global):
                        let storage = instance.globals[Int(global)].bitPattern
                        link.pointee.bits = UInt64(
                            UInt(bitPattern: storage + MemoryLayout<GlobalEntity>.offset(of: \.rawStorage)! + MemoryLayout<V128Storage>.offset(of: \.lo)!))
                    case .type(let type):
                        link.pointee.bits = UInt64(store.engine.funcTypeInterner.intern(type).id)
                    case .literal(let bits):
                        link.pointee.bits = bits
                    }
                }
                allocations.append(record)
                for (callee, link) in links { pendingLinks[callee, default: []].append(link) }
                bindings[index] = .native
                records[index] = record
                nativeFunctionCount += 1
                // Callers bound earlier stop going through the fallback record.
                for link in pendingLinks.removeValue(forKey: index) ?? [] { link.pointee.target = UnsafePointer(record) }
                if !firstElement.isEmpty {
                    var element = Int(firstElement[index])
                    while element >= 0 {
                        table![element].record = UnsafePointer(record)
                        element = Int(nextElement[element])
                    }
                }
                return record
            }

            /// Gives the VM a code sequence that enters a function's native body.
            func install(function: EntityHandle<WasmFunctionEntity>) -> InstructionSequence? {
                let type = store.engine.resolveType(function.type)
                guard let record = bind(Int(function.index)), let adapter = adapter(for: function.type) else { return nil }
                // Callers place the frame without looking at the code, so it keeps the interpreter's layout.
                // Nothing reads its constants and locals.
                let entryOffset = StackLayout.entryOffset(
                    type: type, localSlotCount: function.numberOfNonParameterLocalSlots, codeSize: function.codeSize)
                let code = store.allocator.iseqAllocator.allocateInstructions(capacity: 6)
                _ = code.initialize(fromContentsOf: [
                    accelerator.info.enter, UInt64(UInt(bitPattern: context)), UInt64(UInt(bitPattern: record)),
                    UInt64(UInt(bitPattern: adapter.extraCode)), UInt64(entryOffset), store.engine.crossInstanceReturnSlot,
                ])
                let sequence = InstructionSequence(
                    instructions: code, maxStackHeight: 0,
                    frameInit: (UnsafeRawPointer(code.baseAddress!), -StackLayout.numberOfSavingSlots * MemoryLayout<StackSlot>.stride),
                    entryOffset: entryOffset, parameterSlotCount: type.parameters.count)
                function.withValue { $0.code = .compiled(sequence) }
                return sequence
            }

            // MARK: Calls from native code

            private func fail(_ error: Error, state: UnsafeMutableRawPointer, sp: Sp, pc: Pc) {
                // The VM loop releases the error once it has read it.
                // `as any Error` keeps the box: a bare argument would be opened to the error inside.
                let reference = unsafeBitCast(error as any Error, to: Unmanaged<AnyObject>.self).retain()
                state.assumingMemoryBound(to: Execution.self).pointee.setError(UnsafeRawPointer(reference.toOpaque()), sp: sp, pc: pc)
            }

            private func fail(_ error: Error) {
                let sp = context.pointee.sp!
                fail(error, state: context.pointee.state!, sp: sp, pc: sp.returnPC.unsafelyUnwrapped)
            }

            private func resolve(_ index: Int) -> UnsafePointer<wk_link>? {
                if index >= bindings.count || index < importCount { return fallbackRecord(index) }
                if let record = bind(index) { return UnsafePointer(record) }
                let function = instance.functions[index].wasm
                let record = fallbacks + index * WK_FALLBACK_RECORD_WORDS
                do {
                    let code = try function.ensureCompiled(store: StoreRef(store))
                    let target = UnsafeMutablePointer<wk_vm_target>.allocate(capacity: 1)
                    target.initialize(
                        to: wk_vm_target(
                            code: code.baseAddress, frame_init_anchor: code.frameInitAnchor.assumingMemoryBound(to: UInt8.self),
                            frame_init_offset: Int64(code.frameInitOffset), function: UInt64(UInt(bitPattern: function.bitPattern)),
                            entry_offset: UInt32(code.entryOffset), max_stack_height: UInt32(code.maxStackHeight)))
                    allocations.append(UnsafeMutableRawPointer(target))
                    record[WK_RECORD_VM].vm = UnsafePointer(target)
                    interpretedFunctionCount += 1
                    return UnsafePointer(record)
                } catch {
                    fail(error)
                    return nil
                }
            }

            private func fallbackRecord(_ index: Int) -> UnsafePointer<wk_link> {
                if index < bindings.count { return UnsafePointer(fallbacks + index * WK_FALLBACK_RECORD_WORDS) }
                return UnsafePointer(foreignRecords[foreign[index - bindings.count]]!)
            }

            private func syncMemory() {
                instance.memories.first?.withValue {
                    context.pointee.memory = $0.baseAddress?.assumingMemoryBound(to: UInt8.self)
                    context.pointee.memory_size = UInt64($0.byteCount)
                }
            }

            private func callHost(_ index: Int, _ slots: UnsafeMutablePointer<UInt64>) -> Int32 {
                let function = index < bindings.count ? instance.functions[index] : foreign[index - bindings.count]
                let type = store.engine.resolveType(function.type)
                // The caller's native frames cannot be suspended.
                let wasSuspendable = store.isSuspendable
                store.isSuspendable = false
                defer { store.isSuspendable = wasSuspendable }
                do {
                    let arguments = type.parameters.enumerated().map { UntypedValue(storage: slots[$0.offset]).cast(to: $0.element) }
                    if function.isWasm {
                        let results = try Function(handle: function, store: store).invoke(arguments)
                        if let result = results.first { slots[0] = UntypedValue(result).storage }
                    } else {
                        let implementation = function.host.implementation
                        let caller = Caller(instanceHandle: instance, store: store)
                        try arguments.withUnsafeBufferPointer { arguments in
                            try withUnsafeTemporaryAllocation(of: Value.self, capacity: max(type.results.count, 1)) { results in
                                results.initialize(repeating: .i32(0))
                                defer { results.deinitialize() }
                                let results = UnsafeMutableBufferPointer(rebasing: results[..<type.results.count])
                                try implementation(caller, arguments, results)
                                for (result, expected) in zip(results, type.results) {
                                    try result.checkType(expected)
                                    slots[0] = UntypedValue(result).storage
                                }
                            }
                        }
                    }
                    // The callee may have grown the memory.
                    syncMemory()
                    return 0
                } catch {
                    fail(error)
                    return 1
                }
            }

            private func grow(_ pages: UInt32) -> Int64 {
                do {
                    let result = try instance.memories[0].withValue { try $0.grow(by: Int(pages), resourceLimiter: store.resourceLimiter) }
                    syncMemory()
                    return Int64(result.i32)
                } catch {
                    fail(error)
                    return -2
                }
            }

            private func raise(_ trap: Int32, state: UnsafeMutableRawPointer, sp: Sp, pc: UnsafeMutableRawPointer?) {
                let reason: TrapReason
                switch Int(trap) {
                case WK_TRAP_UNREACHABLE: reason = .unreachable
                case WK_TRAP_MEMORY: reason = .memoryOutOfBounds
                case WK_TRAP_STACK: reason = .callStackExhausted
                case WK_TRAP_DIVIDE_BY_ZERO: reason = .integerDividedByZero
                case WK_TRAP_OVERFLOW: reason = .integerOverflow
                case WK_TRAP_CONVERSION: reason = .invalidConversionToInteger
                default:
                    let index = Int(context.pointee.trap_detail.0)
                    if let table = instance.tables.first, index < table.elementCount {
                        let element = table.rawElement(at: index)
                        reason =
                            element == 0
                            ? .indirectCallToNull(index)
                            : .typeMismatchCall(
                                actual: store.engine.resolveType(InternalFunction(bitPattern: element).type),
                                expected: store.engine.resolveType(InternedFuncType(id: .init(context.pointee.trap_detail.1))))
                    } else {
                        reason = .tableOutOfBounds(index)
                    }
                }
                fail(Trap(reason), state: state, sp: sp, pc: pc!.assumingMemoryBound(to: CodeSlot.self))
            }

            // MARK: Table

            /// Rebuilds the native view of the table after the guest or the host has written to it.
            private func mirrorTable() {
                let source = instance.tables[0]
                let count = source.elementCount
                free(table)
                // Built in locals and stored once: each access to a stored property
                // of the activation is checked for exclusivity, and the table can
                // have tens of thousands of elements.
                let table = calloc(max(count, 1), MemoryLayout<wk_table_entry>.stride).bindMemory(to: wk_table_entry.self, capacity: count)
                var firstElement = [Int32](repeating: -1, count: bindings.count)
                var nextElement = [Int32](repeating: -1, count: count)
                let instance = self.instance
                for element in 0..<count {
                    let raw = source.rawElement(at: element)
                    table[element].type = .max
                    if raw == 0 { continue }
                    let function = InternalFunction(bitPattern: raw)
                    if function.isWasm, function.wasm.instance == instance {
                        let index = Int(function.wasm.index)
                        guard let record = record(for: index) else { continue }
                        table[element] = wk_table_entry(record: UnsafePointer(record), type: UInt64(function.type.id))
                        nextElement[element] = firstElement[index]
                        firstElement[index] = Int32(element)
                    } else if let record = foreignRecord(function) {
                        table[element] = wk_table_entry(record: UnsafePointer(record), type: UInt64(function.type.id))
                    }
                }
                self.table = table
                self.firstElement = firstElement
                self.nextElement = nextElement
                context.pointee.table = UnsafePointer(table)
                context.pointee.table_count = UInt64(count)
                context.pointee.mirrored_epoch = context.pointee.table_epoch!.pointee
            }

            private func foreignRecord(_ function: InternalFunction) -> Link? {
                if let record = foreignRecords[function] { return record }
                guard let adapter = adapter(for: function.type) else { return nil }
                let count = WK_FALLBACK_RECORD_WORDS
                let record = calloc(count, MemoryLayout<wk_link>.stride).bindMemory(to: wk_link.self, capacity: count)
                record[0] = Self.code(adapter)
                record[WK_RECORD_INDEX].bits = UInt64(bindings.count + foreign.count)
                allocations.append(record)
                foreign.append(function)
                foreignRecords[function] = record
                return record
            }
        }
    }
#endif
