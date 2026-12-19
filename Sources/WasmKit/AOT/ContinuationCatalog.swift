#if os(Linux) && arch(x86_64) && !hasFeature(Embedded)
    import Glibc
    import WasmTypes
    import _CWasmKit

    /// The manifest and shared library must come from the trusted offline compiler.
    package final class ContinuationCatalog {
        private typealias Candidates = [ContinuationCatalogKey: [ContinuationCatalogEntry]]
        private let library: UnsafeMutableRawPointer?
        private enum Entries {
            case decoded(Candidates)
            case indexed((UInt64?) -> [ContinuationCatalogEntry])
        }
        private let entries: Entries
        private let possibleBodySizes: Set<Int>
        private let bindsLiterals: Bool
        private let linksFrameImages: Bool
        private let linksIntegerTraps: Bool

        package static var clangConvention: String {
            wasmkit_tc_calling_convention() == 1 ? "swiftasynccc" : "musttail"
        }

        package convenience init(path: String, formatVersion: Int, entries: [ContinuationCatalogEntry]) throws {
            var identities: Set<ContinuationCatalogEntry.Identity> = []
            let unique = entries.filter { identities.insert($0.identity).inserted }
            var sizes: Set<Int> = []
            for entry in unique { sizes.formUnion(entry.originalBodySizes) }
            try self.init(path: path, formatVersion: formatVersion, possibleBodySizes: sizes, entries: .decoded(Dictionary(grouping: unique, by: \.key)))
        }

        package convenience init(
            path: String, formatVersion: Int, possibleBodySizes: Set<Int>, loadEntries: @escaping (UInt64?) -> [ContinuationCatalogEntry]
        ) throws {
            try self.init(path: path, formatVersion: formatVersion, possibleBodySizes: possibleBodySizes, entries: .indexed(loadEntries))
        }

        private init(path: String, formatVersion: Int, possibleBodySizes: Set<Int>, entries: Entries) throws {
            guard
                (1...CEmitter.linkedFrameContinuationFormatVersion).contains(formatVersion)
                    || formatVersion == CEmitter.continuationFormatVersion
            else {
                library = nil
                self.entries = .decoded([:])
                self.possibleBodySizes = []
                bindsLiterals = false
                linksFrameImages = false
                linksIntegerTraps = false
                return
            }
            guard let library = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
                throw AOTError("could not load the trusted continuation catalog")
            }
            self.library = library
            self.entries = entries
            self.possibleBodySizes = possibleBodySizes
            bindsLiterals = formatVersion >= CEmitter.literalContinuationFormatVersion
            linksFrameImages = formatVersion >= CEmitter.linkedFrameContinuationFormatVersion
            linksIntegerTraps = formatVersion == CEmitter.continuationFormatVersion
        }

        deinit {
            if let library { dlclose(library) }
        }

        package final class Activation {
            let catalog: ContinuationCatalog
            let module: Module
            private var decodedBuckets: [UInt64: Candidates] = [:]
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
                guard let body = catalog.match(module.functions[localIndex], decodedBuckets: &decodedBuckets) else { return original }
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

        private typealias Match = (callees: [ContinuationCallTarget], globals: [UInt32], literals: [UInt64], candidates: [ContinuationCatalogEntry])
        private typealias Prepared = (sequence: InstructionSequence, calls: [(slot: Int, target: FunctionIndex, entryOffset: Int)])

        private func supports(_ instance: Instance) -> Bool {
            let engine = instance.store.engine
            let configuration = engine.configuration
            return !possibleBodySizes.isEmpty && configuration.threadingModel == .direct
                && !configuration.epochInterruption && !configuration.fuelMetering && !engine.hasInterceptor
                && !instance.handle.isDebuggable
        }

        func activate(_ activation: Activation, instance: Instance) {
            if instance.store.engine.configuration.compilationMode != .eager && supports(instance) {
                instance.store.catalogActivations[instance.handle] = activation
            }
        }

        private func match(_ definition: GuestFunction, decodedBuckets: inout [UInt64: Candidates]) -> Match? {
            guard possibleBodySizes.contains(definition.code.expression.count),
                let body = try? ContinuationCatalogKey.describe(definition)
            else { return nil }
            if let candidates = candidates(for: body.key, decodedBuckets: &decodedBuckets) {
                return (body.callees, body.globals, body.literals, candidates)
            }
            guard bindsLiterals, let bound = try? ContinuationCatalogKey.describe(definition, bindLiterals: true),
                !bound.literals.isEmpty, let candidates = candidates(for: bound.key, decodedBuckets: &decodedBuckets)
            else { return nil }
            return (bound.callees, bound.globals, bound.literals, candidates)
        }

        private func candidates(for key: ContinuationCatalogKey, decodedBuckets: inout [UInt64: Candidates]) -> [ContinuationCatalogEntry]? {
            switch entries {
            case .decoded(let entries):
                return entries[key]
            case .indexed(let loadEntries):
                let hash = key.instructionHash
                if decodedBuckets[hash] == nil {
                    let bucket = loadEntries(hash)
                    // Only cache on-disk buckets. Misses have no payload and
                    // can otherwise grow with every distinct Wasm body.
                    guard !bucket.isEmpty else { return nil }
                    decodedBuckets[hash] = Dictionary(grouping: bucket, by: \.key)
                }
                return decodedBuckets[hash]?[key]
            }
        }

        /// Prepare matched instruction streams before publishing any code.
        func bind(module: Module, instance: Instance) throws -> (installed: Int, rejected: Int) {
            guard supports(instance) else { return (0, 0) }
            let store = instance.store
            let imported = module.importedFunctionTypes.count
            var linked: [(InternalFunction, InstructionSequence)] = []
            var nativeHeads: [FunctionIndex: CodeSlot] = [:]
            var nativeCalls: [(stream: UnsafeMutableBufferPointer<CodeSlot>, slot: Int, target: FunctionIndex)] = []
            var decodedBuckets: [UInt64: Candidates] = [:]
            var rejected = 0
            for (index, definition) in module.functions.enumerated() {
                guard let body = match(definition, decodedBuckets: &decodedBuckets) else { continue }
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
                if candidate.usesUnreachable == true {
                    slots.append(Instruction.unreachable(.init()).headSlot(threadingModel: .direct))
                }
                if candidate.usesIntegerTraps == true {
                    guard linksIntegerTraps else { continue candidates }
                    slots.append(Instruction.integerDividedByZeroTrapHeadSlot)
                    slots.append(Instruction.integerOverflowTrapHeadSlot)
                }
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
                guard (candidate.literalCount ?? 0) == body.literals.count,
                    candidate.key.hasBoundLiterals == !body.literals.isEmpty
                else { continue candidates }
                let parameterBase = slots.count
                if candidate.key.hasBoundLiterals {
                    slots.append(0)  // Filled after obtaining the validated target frame.
                    slots += body.literals
                }
                var calls: [(slot: Int, target: FunctionIndex, entryOffset: Int)] = []
                var segment = 0
                for (dependency, callTarget) in zip(candidate.calls, body.callees) {
                    guard dependency.arguments >= 0, VReg.canRepresent(slotIndex: dependency.arguments) else { continue candidates }
                    let typed = dependency.typedBody != nil
                    let resume: CodeSlot
                    if typed {
                        resume = 0
                    } else {
                        segment += 1
                        guard let entry = symbol(candidate.symbol + "_resume_\(segment)") else { continue candidates }
                        resume = entry
                    }
                    if case .indirect(let typeIndex, let tableIndex) = callTarget {
                        guard !typed, let selector = dependency.selector,
                            selector == dependency.arguments + dependency.parameters.count, VReg.canRepresent(slotIndex: selector),
                            module.tableTypes.indices.contains(Int(tableIndex)), !module.tableTypes[Int(tableIndex)].limits.isMemory64,
                            let signature = try? module.types.functionType(at: typeIndex),
                            matchesSignature(signature, dependency)
                        else { continue candidates }
                        let operand = Instruction.CallIndirectOperand(
                            tableIndex: tableIndex, type: store.engine.funcTypeInterner.intern(signature),
                            index: VReg(slotIndex: selector), arguments: VReg(slotIndex: dependency.arguments))
                        slots.append(Instruction.callIndirect(operand).headSlot(threadingModel: .direct))
                        operand.emit { slots.append($0) }
                        slots.append(resume)
                        if usesMemory { slots.append(Instruction.memoryOutOfBoundsTrapHeadSlot) }
                        continue
                    }
                    guard case .direct(let targetIndex) = callTarget, dependency.selector == nil else { continue candidates }
                    let localIndex = Int(targetIndex) - imported
                    guard localIndex >= 0, localIndex < module.functions.count
                    else { continue candidates }
                    let target = module.functions[localIndex]
                    guard matchesSignature(target.type, dependency) else { continue candidates }
                    if dependency.entryOffset == CContinuationCall.targetFrameWithImage {
                        guard linksFrameImages, !typed else { continue candidates }
                    }
                    if let typedBody = dependency.typedBody {
                        guard let actual = try? ContinuationCatalogKey.describe(target), actual.key == typedBody,
                            actual.callees.isEmpty
                        else { continue candidates }
                    }
                    if typed || !allowUncompiledCallees {
                        let callee = instance.handle.functions[Int(targetIndex)]
                        _ = try callee.wasm.ensureCompiled(store: StoreRef(store))
                    }
                    let call = CContinuationCall(
                        callee: targetIndex, arguments: dependency.arguments,
                        calleeEntryOffset: dependency.entryOffset, isTyped: typed)
                    guard let operands = try? call.link(in: instance, resume: resume, allowUncompiled: allowUncompiledCallees)
                    else { continue candidates }
                    if !typed { calls.append((slots.count + call.frameOperandSlots, targetIndex, dependency.entryOffset)) }
                    slots += operands
                    if usesMemory && !typed { slots.append(Instruction.memoryOutOfBoundsTrapHeadSlot) }
                }
                let original = try original()
                if candidate.key.hasBoundLiterals { slots[parameterBase] = UInt64(original.entryOffset) }
                // The translated frame must reserve all outgoing and result slots
                // that the native body uses when it spills across a call.
                let required =
                    candidate.calls.lazy.filter { $0.typedBody == nil }.map {
                        $0.arguments + max($0.parameters.count + ($0.selector == nil ? 0 : 1), $0.results.count)
                    }.max() ?? 0
                guard required <= original.maxStackHeight else { continue }
                slots.append(store.engine.crossInstanceReturnSlot)
                let stream = store.allocator.iseqAllocator.allocateInstructions(capacity: slots.count)
                _ = stream.initialize(fromContentsOf: slots)
                // Native code gets constants from its own body or linked
                // operands. Retain the original image only for Wasm locals.
                // Catalog keys support scalar locals, each one stack slot.
                let frameLocalCount = candidate.initializesLocals == true && candidate.calls.isEmpty ? 0 : candidate.key.locals.count
                let localsOffset = -(StackLayout.numberOfSavingSlots + frameLocalCount) * MemoryLayout<StackSlot>.stride
                return (
                    InstructionSequence(
                        instructions: stream, maxStackHeight: original.maxStackHeight,
                        frameInit: (original.frameInitAnchor, max(original.frameInitOffset, localsOffset)),
                        entryOffset: original.entryOffset, parameterSlotCount: original.parameterSlotCount),
                    calls
                )
            }
            return nil
        }

        private func matchesSignature(_ signature: FunctionType, _ dependency: ContinuationCatalogEntry.Dependency) -> Bool {
            (try? signature.parameters.map(CEmitter.cType)) == dependency.parameters
                && (try? signature.results.map(CEmitter.cType)) == dependency.results
        }

        /// Diagnostic counters are available only in an instrumented library.
        /// Columns are same-instance entry, VM call and other-instance entry.
        package func crossingCounts() -> [String: [UInt64]] {
            guard let library else { return [:] }
            typealias Counter = @convention(c) (UInt32) -> UInt64
            var counts: [String: [UInt64]] = [:]
            let allEntries: [ContinuationCatalogEntry]
            switch entries {
            case .decoded(let entries): allEntries = entries.values.flatMap { $0 }
            case .indexed(let loadEntries): allEntries = loadEntries(nil)
            }
            for entry in allEntries {
                guard let address = dlsym(library, entry.symbol + "_count") else { continue }
                let read = unsafeBitCast(address, to: Counter.self)
                counts[entry.symbol] = [read(0), read(1), read(2)]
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
