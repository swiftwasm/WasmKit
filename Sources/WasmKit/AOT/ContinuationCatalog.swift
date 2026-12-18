#if os(Linux) && arch(x86_64) && !hasFeature(Embedded)
    import Glibc
    import _CWasmKit

    /// The manifest and shared library must come from the trusted offline compiler.
    package final class ContinuationCatalog {
        private let library: UnsafeMutableRawPointer?
        private let entries: [ContinuationCatalogKey: [ContinuationCatalogEntry]]
        private let possibleBodySizes: Set<Int>

        package static var clangConvention: String {
            wasmkit_tc_calling_convention() == 1 ? "swiftasynccc" : "musttail"
        }

        package init(path: String, formatVersion: Int, entries: [ContinuationCatalogEntry]) throws {
            guard (1...CEmitter.continuationFormatVersion).contains(formatVersion) else {
                library = nil
                self.entries = [:]
                possibleBodySizes = []
                return
            }
            guard let library = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
                throw AOTError("could not load the trusted continuation catalog")
            }
            self.library = library
            var identities: Set<ContinuationCatalogEntry.Identity> = []
            let unique = entries.filter { identities.insert($0.identity).inserted }
            self.entries = Dictionary(grouping: unique, by: \.key)
            // Normalization replaces each dependency index with one byte.
            // The original guest index can use up to five bytes.
            var sizes: Set<Int> = []
            for entry in unique {
                let normalizedSize = entry.key.instructions.count
                let dependencyCount = entry.calls.count + (entry.globals?.count ?? 0)
                sizes.formUnion(normalizedSize...(normalizedSize + 4 * dependencyCount))
            }
            possibleBodySizes = sizes
        }

        deinit {
            if let library { dlclose(library) }
        }

        package final class Activation {
            let catalog: ContinuationCatalog
            let module: Module
            package private(set) var installed = 0
            package private(set) var rejected = 0

            init(catalog: ContinuationCatalog, module: Module) {
                self.catalog = catalog
                self.module = module
            }

            func install(
                function: EntityHandle<WasmFunctionEntity>, original: InstructionSequence, store: Store
            ) -> InstructionSequence {
                let instance = Instance(handle: function.instance, store: store)
                let localIndex = Int(function.index) - module.importedFunctionTypes.count
                guard let body = catalog.match(module.functions[localIndex]) else { return original }
                guard
                    let prepared = try? catalog.prepare(
                        body: body, instance: instance, module: module, allowUncompiledCallees: true, original: { original })
                else {
                    rejected += 1
                    return original
                }
                installed += 1
                for call in prepared.calls where prepared.sequence.instructions[call.slot] == 0 {
                    CContinuationCall.rememberUncompiled(
                        in: store, operands: prepared.sequence.baseAddress + call.slot, entryOffset: call.entryOffset)
                }
                function.withValue { $0.code = .compiled(prepared.sequence) }
                return prepared.sequence
            }
        }

        private typealias Match = (callees: [FunctionIndex], globals: [UInt32], candidates: [ContinuationCatalogEntry])
        private typealias Prepared = (sequence: InstructionSequence, calls: [(slot: Int, target: FunctionIndex, entryOffset: Int)])

        private func supports(_ instance: Instance) -> Bool {
            let engine = instance.store.engine
            let configuration = engine.configuration
            // The experimental region matcher decodes compiled instruction
            // sequences as VM opcodes. A catalog stream contains native PCs.
            return !entries.isEmpty && configuration.threadingModel == .direct && !configuration.nativeRegions
                && !configuration.epochInterruption && !configuration.fuelMetering && !engine.hasInterceptor
                && !instance.handle.isDebuggable
        }

        func activate(_ activation: Activation, instance: Instance) {
            if instance.store.engine.configuration.compilationMode != .eager && supports(instance) {
                instance.store.catalogActivations[instance.handle] = activation
            }
        }

        private func match(_ definition: GuestFunction) -> Match? {
            guard possibleBodySizes.contains(definition.code.expression.count),
                let body = try? ContinuationCatalogKey.describe(definition), let candidates = entries[body.key]
            else { return nil }
            return (body.callees, body.globals, candidates)
        }

        /// Prepare matched instruction streams before publishing any code.
        func bind(module: Module, instance: Instance) throws -> (installed: Int, rejected: Int) {
            guard supports(instance) else { return (0, 0) }
            let store = instance.store
            let imported = module.importedFunctionTypes.count
            var linked: [(InternalFunction, InstructionSequence)] = []
            var nativeHeads: [FunctionIndex: CodeSlot] = [:]
            var nativeCalls: [(stream: UnsafeMutableBufferPointer<CodeSlot>, slot: Int, target: FunctionIndex)] = []
            var rejected = 0
            for (index, definition) in module.functions.enumerated() {
                guard let body = match(definition) else { continue }
                let function = instance.handle.functions[index + imported]
                guard
                    let prepared = try prepare(
                        body: body, instance: instance, module: module, allowUncompiledCallees: false,
                        original: {
                            try function.wasm.ensureCompiled(store: StoreRef(store))
                        })
                else {
                    rejected += 1
                    continue
                }
                let sequence = prepared.sequence
                nativeHeads[FunctionIndex(index + imported)] = UInt64(UInt(bitPattern: sequence.baseAddress))
                for call in prepared.calls { nativeCalls.append((sequence.instructions, call.slot, call.target)) }
                linked.append((function, sequence))
            }
            for call in nativeCalls {
                if let head = nativeHeads[call.target] { call.stream[call.slot] = head }
            }
            if !linked.isEmpty { store.retainNativeCode(self) }
            for (function, sequence) in linked {
                function.wasm.withValue { $0.code = .compiled(sequence) }
            }
            return (linked.count, rejected)
        }

        private func prepare(
            body: Match, instance: Instance, module: Module, allowUncompiledCallees: Bool,
            original: () throws -> InstructionSequence
        ) throws -> Prepared? {
            let store = instance.store
            let contextOffset = Execution.continuationStackEndOffset(store: store)
            let imported = module.importedFunctionTypes.count
            let canBindMemory = module.memoryTypes.count == 1 && module.memoryTypes.allSatisfy { !$0.isMemory64 && !$0.shared }
            candidates: for candidate in body.candidates where candidate.calls.count == body.callees.count {
                let usesMemory = candidate.usesMemory == true
                guard !usesMemory || canBindMemory, conventionMatches(candidate.symbol, offset: contextOffset),
                    let head = symbol(candidate.symbol + "_entry")
                else { continue }
                var slots = [head]
                if usesMemory { slots.append(Instruction.memoryOutOfBoundsTrapHeadSlot) }
                let globalDependencies = candidate.globals ?? []
                guard body.globals.count == globalDependencies.count else { continue }
                for (globalIndex, dependency) in zip(body.globals, globalDependencies) {
                    guard let global = try? instance.handle.globals[validating: Int(globalIndex)] else { continue candidates }
                    let type = global.withValue { $0.globalType }
                    guard (try? CEmitter.cType(type.valueType)) == dependency.type,
                        (type.mutability == .variable) == dependency.mutable
                    else { continue candidates }
                    let offset = MemoryLayout<GlobalEntity>.offset(of: \.rawStorage)! + MemoryLayout<V128Storage>.offset(of: \.lo)!
                    slots.append(UInt64(UInt(bitPattern: global.bitPattern) + UInt(offset)))
                }
                var calls: [(slot: Int, target: FunctionIndex, entryOffset: Int)] = []
                var segment = 0
                for (dependency, targetIndex) in zip(candidate.calls, body.callees) {
                    let localIndex = Int(targetIndex) - imported
                    guard dependency.arguments >= 0, VReg.canRepresent(slotIndex: dependency.arguments),
                        localIndex >= 0, localIndex < module.functions.count
                    else { continue candidates }
                    let target = module.functions[localIndex]
                    guard (try? target.type.parameters.map(CEmitter.cType)) == dependency.parameters,
                        (try? target.type.results.map(CEmitter.cType)) == dependency.results
                    else { continue candidates }
                    if let typedBody = dependency.typedBody {
                        guard let actual = try? ContinuationCatalogKey.describe(target), actual.key == typedBody,
                            actual.callees.isEmpty
                        else { continue candidates }
                    }
                    let typed = dependency.typedBody != nil
                    if typed || !allowUncompiledCallees {
                        let callee = instance.handle.functions[Int(targetIndex)]
                        _ = try callee.wasm.ensureCompiled(store: StoreRef(store))
                    }
                    let resume: CodeSlot
                    if typed {
                        resume = 0
                    } else {
                        segment += 1
                        guard let entry = symbol(candidate.symbol + "_resume_\(segment)") else { continue candidates }
                        resume = entry
                    }
                    let call = CContinuationCall(
                        callee: targetIndex, arguments: dependency.arguments,
                        calleeEntryOffset: dependency.entryOffset, isTyped: typed)
                    guard let operands = try? call.link(in: instance, resume: resume, allowUncompiled: allowUncompiledCallees)
                    else { continue candidates }
                    if !typed { calls.append((slots.count, targetIndex, dependency.entryOffset)) }
                    slots += operands
                    if usesMemory && !typed { slots.append(Instruction.memoryOutOfBoundsTrapHeadSlot) }
                }
                let original = try original()
                // The translated frame must reserve all outgoing and result slots
                // that the native body uses when it spills across a call.
                let required =
                    candidate.calls.lazy.filter { $0.typedBody == nil }.map {
                        $0.arguments + max($0.parameters.count, $0.results.count)
                    }.max() ?? 0
                guard required <= original.maxStackHeight else { continue }
                slots.append(store.engine.crossInstanceReturnSlot)
                let stream = store.allocator.iseqAllocator.allocateInstructions(capacity: slots.count)
                _ = stream.initialize(fromContentsOf: slots)
                return (
                    InstructionSequence(
                        instructions: stream, maxStackHeight: original.maxStackHeight,
                        frameInit: (original.frameInitAnchor, original.frameInitOffset),
                        entryOffset: original.entryOffset, parameterSlotCount: original.parameterSlotCount),
                    calls
                )
            }
            return nil
        }

        /// Diagnostic counters are available only in an instrumented library.
        /// Columns are same-instance entry, VM call and other-instance entry.
        package func crossingCounts() -> [String: [UInt64]] {
            guard let library else { return [:] }
            typealias Counter = @convention(c) (UInt32) -> UInt64
            var counts: [String: [UInt64]] = [:]
            for candidates in entries.values {
                for entry in candidates {
                    guard let address = dlsym(library, entry.symbol + "_count") else { continue }
                    let read = unsafeBitCast(address, to: Counter.self)
                    counts[entry.symbol] = [read(0), read(1), read(2)]
                }
            }
            return counts
        }

        private func symbol(_ name: String) -> CodeSlot? {
            guard let library else { return nil }
            return dlsym(library, name).map { UInt64(UInt(bitPattern: $0)) }
        }

        private func conventionMatches(_ prefix: String, offset: Int) -> Bool {
            typealias Property = @convention(c) () -> UInt32
            guard let library, let convention = dlsym(library, prefix + "_abi"),
                let context = dlsym(library, prefix + "_stack_end_offset")
            else { return false }
            return unsafeBitCast(convention, to: Property.self)() == wasmkit_tc_calling_convention()
                && Int(unsafeBitCast(context, to: Property.self)()) == offset
        }
    }
#endif
