#if os(Linux) && !hasFeature(Embedded)
    import ArgumentParser
    import Foundation
    import Glibc
    import WASI
    @_spi(OnlyForCLI) import WasmKit
    import WasmKitWASI
    import WasmTypes

    private struct StandardError: TextOutputStream {
        mutating func write(_ string: String) { FileHandle.standardError.write(Data(string.utf8)) }
    }

    package struct AOTMacro: ParsableCommand {
        package static let configuration = CommandConfiguration(
            commandName: "aot-macro", abstract: "Replay macro requests using a trusted WasmKit AOT library")

        @Argument(help: "Original Wasm file used to compile this library.")
        var input: String
        @Argument(help: "Trusted module.so emitted by wasmkit aot.")
        var library: String
        @Option(help: "JSON capability request.")
        var handshake: String
        @Option(help: "JSON expansion request.")
        var request: String
        @Option(help: "Number of untimed expansions.")
        var warmup = 1200
        @Option(help: "Number of timed expansions.")
        var samples = 101
        @Option(help: "Write the final expansion reply to this JSON file.")
        var replyOutput: String?

        #if arch(x86_64)
            @Flag(help: "Treat the library argument as a trusted continuation catalog directory.")
            var continuation = false

            @Flag(help: "Bind continuation catalog entries on first execution.")
            var lazyCatalog = false

            @Flag(help: "Enable precompiled VM regions for functions that run in the interpreter.")
            var nativeRegions = false

            @Flag(help: "Treat the library argument as an accelerator from build-accelerator.")
            var accelerator = false

            @Flag(help: "Replay through the interpreter. The positional library is ignored.")
            var vm = false

            @Option(help: "Write per-function VM self CPU time in nanoseconds to this JSON file.")
            var vmSelfProfile: String?

            @Option(help: "Write timed-region transition counts from an instrumented catalog to this JSON file.")
            var continuationCounts: String?
        #endif

        package init() {}

        package func run() throws {
            guard warmup >= 0, samples > 0 else { throw ValidationError("invalid sample counts") }
            let toGuest = Pipe()
            let fromGuest = Pipe()
            let wasi = try WASIBridgeToHost(
                stdin: toGuest.fileHandleForReading.fileDescriptor,
                stdout: fromGuest.fileHandleForWriting.fileDescriptor,
                stderr: STDERR_FILENO)
            defer { try? wasi.close() }

            let module = try parseWasm(filePath: input)
            let invokePump: () throws -> Void
            var nativeCount: Int?
            var acceleratedInstance: Instance?
            var catalogFallbackCount = 0
            #if arch(x86_64)
                var diagnosticCatalog: ContinuationCatalog?
                var activation: ContinuationCatalog.Activation?
                let vmProfile = vmSelfProfile.map { _ in VMSelfProfile() }
                if vmProfile != nil, !vm { throw ValidationError("--vm-self-profile requires --vm") }
                guard !(vm && continuation) else { throw ValidationError("choose VM or continuation replay") }
                guard !lazyCatalog || continuation else { throw ValidationError("--lazy-catalog requires --continuation") }
                guard !nativeRegions || vm || continuation else { throw ValidationError("--native-regions requires --vm or --continuation") }
                if accelerator {
                    let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .direct)))
                    var imports = Imports()
                    wasi.link(to: &imports, store: store)
                    let instance = try module.instantiate(store: store, imports: imports, accelerator: Accelerator(path: library))
                    acceleratedInstance = instance
                    guard let start = instance.exports[function: "_start"],
                        let pump = instance.exports[function: "swift_wasm_macro_v1_pump"]
                    else { throw ValidationError("missing macro entry point") }
                    _ = try start([])
                    invokePump = { _ = try pump([]) }
                } else if vm || continuation {
                    var configuration = EngineConfiguration(threadingModel: .direct)
                    configuration.nativeRegions = nativeRegions
                    let store = Store(engine: Engine(configuration: configuration, interceptor: vmProfile))
                    var imports = Imports()
                    wasi.link(to: &imports, store: store)
                    let instance: Instance
                    if continuation {
                        let catalog = try ContinuationManifest.loadCatalog(at: library)
                        if lazyCatalog {
                            let bound = try module.instantiate(store: store, imports: imports, lazyCatalog: catalog)
                            instance = bound.instance
                            activation = bound.activation
                        } else {
                            let bound = try module.instantiate(store: store, imports: imports, catalog: catalog)
                            instance = bound.instance
                            nativeCount = bound.nativeFunctionCount
                            catalogFallbackCount = bound.catalogFallbackCount
                        }
                        if continuationCounts != nil { diagnosticCatalog = catalog }
                    } else {
                        instance = try module.instantiate(store: store, imports: imports)
                        nativeCount = 0
                    }
                    guard let start = instance.exports[function: "_start"],
                        let pump = instance.exports[function: "swift_wasm_macro_v1_pump"]
                    else { throw ValidationError("missing macro entry point") }
                    _ = try start([])
                    invokePump = { _ = try pump([]) }
                } else {
                    invokePump = try makeNativeReplay(module: module, wasi: wasi)
                }
            #else
                invokePump = try makeNativeReplay(module: module, wasi: wasi)
            #endif

            func framed(_ path: String) throws -> Data {
                let payload = try Data(contentsOf: URL(filePath: path))
                _ = try JSONSerialization.jsonObject(with: payload)
                var length = UInt64(payload.count).littleEndian
                var message = withUnsafeBytes(of: &length) { Data($0) }
                message.append(payload)
                return message
            }
            func readExactly(_ count: Int) throws -> Data {
                var bytes = Data()
                while bytes.count < count {
                    guard let chunk = try fromGuest.fileHandleForReading.read(upToCount: count - bytes.count),
                        !chunk.isEmpty
                    else { throw ValidationError("incomplete macro response") }
                    bytes.append(chunk)
                }
                return bytes
            }
            func exchange(_ message: Data) throws -> Data {
                try toGuest.fileHandleForWriting.write(contentsOf: message)
                try invokePump()
                let header = try readExactly(8)
                let length = header.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
                guard length <= 16 * 1024 * 1024 else { throw ValidationError("invalid macro response length") }
                return try readExactly(Int(length))
            }
            func verify(_ response: Data, key: String) throws {
                let object = try JSONSerialization.jsonObject(with: response) as? [String: Any]
                guard object?[key] != nil else { throw ValidationError("missing response key \(key)") }
            }

            try verify(exchange(framed(handshake)), key: "getCapabilityResult")
            let message = try framed(request)
            for _ in 0..<warmup { _ = try exchange(message) }
            #if arch(x86_64)
                let startCounts = diagnosticCatalog?.crossingCounts()
                vmProfile?.active = true
            #endif
            let before = acceleratedInstance.flatMap(Accelerator.statistics)
            let clock = ContinuousClock()
            var timings: [Double] = []
            var lastReply: Data?
            for _ in 0..<samples {
                let start = clock.now
                let response = try exchange(message)
                let elapsed = start.duration(to: clock.now).components
                timings.append(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
                try verify(response, key: "expandMacroResult")
                if replyOutput != nil { lastReply = response }
            }
            if let replyOutput, let lastReply {
                try lastReply.write(to: URL(filePath: replyOutput), options: .atomic)
            }
            #if arch(x86_64)
                if let path = vmSelfProfile, let vmProfile {
                    vmProfile.active = false
                    let functionImports = module.imports.filter {
                        if case .function = $0.descriptor { return true }
                        return false
                    }.count
                    let samples = try vmProfile.finish(importCount: functionImports)
                    try JSONEncoder().encode(samples).write(to: URL(filePath: path), options: .atomic)
                }
                if let path = continuationCounts, let end = diagnosticCatalog?.crossingCounts(),
                    let startCounts, !end.isEmpty
                {
                    var counts: [String: [UInt64]] = [:]
                    for (symbol, values) in end {
                        counts[symbol] = zip(values, startCounts[symbol] ?? [0, 0, 0]).map { $0.0 &- $0.1 }
                    }
                    try JSONEncoder().encode(counts).write(to: URL(filePath: path), options: .atomic)
                } else if continuationCounts != nil {
                    throw ValidationError("transition counts require an instrumented continuation catalog")
                }
                if let activation {
                    nativeCount = activation.installed
                    catalogFallbackCount = activation.rejected
                }
            #endif
            var errors = StandardError()
            if let before, let after = acceleratedInstance.flatMap(Accelerator.statistics) {
                print(
                    "accelerator: \(after.nativeFunctions) native functions, \(after.interpretedFunctions) interpreted, "
                        + "per expansion \(Double(after.entries - before.entries) / Double(samples)) entries and "
                        + "\(Double(after.calls - before.calls) / Double(samples)) calls out",
                    to: &errors)
            }
            timings.sort()
            let median = (timings[(timings.count - 1) / 2] + timings[timings.count / 2]) / 2
            if let nativeCount {
                print("case,mode,median_ms,min_ms,samples,native_functions,catalog_fallbacks")
                print("\(URL(filePath: input).lastPathComponent),hot,\(median),\(timings[0]),\(samples),\(nativeCount),\(catalogFallbackCount)")
            } else {
                print("case,mode,median_ms,min_ms,samples")
                print("\(URL(filePath: input).lastPathComponent),hot,\(median),\(timings[0]),\(samples)")
            }
        }

        private func makeNativeReplay(module: Module, wasi: WASIBridgeToHost) throws -> () throws -> Void {
            let instance = try AOTMacroInstance(
                path: URL(filePath: library).standardizedFileURL.path, module: module, wasi: wasi)
            let start = try instance.resolve("_start")
            let pump = try instance.resolve("swift_wasm_macro_v1_pump")
            try instance.invoke(start)
            return { try instance.invoke(pump) }
        }
    }

    #if arch(x86_64)
        /// Charge each interval to the innermost guest function. A parent's
        /// clock stops during a nested guest call, including recursive calls.
        private final class VMSelfProfile: EngineInterceptor {
            var active = false
            private var stack: [UInt32] = []
            private var samples: [UInt32: UInt64] = [:]
            private var started: UInt64 = 0
            private var valid = true

            func onEnterFunction(_ function: Function) {
                guard active, let index = function.wasmIndex else { return }
                charge()
                stack.append(index)
                started = now()
            }

            func onExitFunction(_ function: Function) {
                guard active, let index = function.wasmIndex else { return }
                guard stack.last == index else {
                    valid = false
                    return
                }
                charge()
                stack.removeLast()
                started = now()
            }

            func finish(importCount: Int) throws -> [String: UInt64] {
                guard valid, stack.isEmpty else { throw ValidationError("unbalanced VM function profile") }
                var result: [String: UInt64] = [:]
                for (index, time) in samples where Int(index) >= importCount {
                    result[String(Int(index) - importCount)] = time
                }
                return result
            }

            private func charge() {
                if let index = stack.last { samples[index, default: 0] += now() - started }
            }

            private func now() -> UInt64 {
                var timestamp = timespec()
                clock_gettime(CLOCK_THREAD_CPUTIME_ID, &timestamp)
                return UInt64(timestamp.tv_sec) * 1_000_000_000 + UInt64(timestamp.tv_nsec)
            }
        }
    #endif

    private struct AOTMemory: GuestMemory {
        let bytes: UnsafeMutablePointer<UInt8>
        let size: UInt64

        func withUnsafeMutableBufferPointer<T>(
            offset: UInt, count: Int, _ body: (UnsafeMutableRawBufferPointer) throws -> T
        ) throws -> T {
            if count == 0 { return try body(.init(start: nil, count: 0)) }
            guard count > 0, UInt64(offset) <= size, UInt64(count) <= size - UInt64(offset) else {
                throw ValidationError("WASI memory access out of bounds")
            }
            return try body(.init(start: bytes + Int(offset), count: count))
        }
    }

    private final class AOTImports {
        let functions: [WASIHostFunction<AOTMemory>]
        var error: (any Error)?

        init(module: Module, wasi: WASIBridgeToHost) throws {
            let definitions = wasi.wasiHostModules(AOTMemory.self)
            functions = try module.imports.map { entry in
                guard let host = definitions[entry.module]?.functions[entry.name] else {
                    throw ValidationError("unavailable import \(entry.module).\(entry.name)")
                }
                guard case .function(let type) = entry.descriptor, module.functionType(at: type) == host.type else {
                    throw ValidationError("incorrect signature for import \(entry.module).\(entry.name)")
                }
                return host
            }
        }

        func invoke(index: UInt32, memory: AOTMemory, arguments: UnsafePointer<UInt64>, result: UnsafeMutablePointer<UInt64>) throws {
            guard Int(index) < functions.count else { throw ValidationError("invalid import index") }
            let function = functions[Int(index)]
            let inputs: [Value] = try function.type.parameters.enumerated().map { index, type in
                let bits = arguments[index]
                switch type {
                case .i32: return .i32(UInt32(truncatingIfNeeded: bits))
                case .i64: return .i64(bits)
                case .f32: return .f32(UInt32(truncatingIfNeeded: bits))
                case .f64: return .f64(bits)
                default: throw ValidationError("unsupported import argument type")
                }
            }
            switch try function.implementation(memory, inputs).first {
            case .i32(let n), .f32(let n): result.pointee = UInt64(n)
            case .i64(let n), .f64(let n): result.pointee = n
            case nil: break
            default: throw ValidationError("unsupported import result type")
            }
        }
    }

    private final class AOTMacroInstance {
        typealias Import =
            @convention(c) (
                UnsafeMutableRawPointer?, UInt32, UnsafeMutablePointer<UInt8>?, UInt64, UnsafePointer<UInt64>?, UnsafeMutablePointer<UInt64>?
            ) -> Int32
        typealias Create = @convention(c) (Import, UnsafeMutableRawPointer) -> OpaquePointer?
        typealias Destroy = @convention(c) (OpaquePointer) -> Void
        typealias Resolve = @convention(c) (UnsafePointer<CChar>) -> Int32
        typealias Call = @convention(c) (OpaquePointer, UInt32, UnsafePointer<UInt64>?, UnsafeMutablePointer<UInt64>?) -> Int32

        let library: UnsafeMutableRawPointer
        let instance: OpaquePointer
        let imports: AOTImports
        let module: Module
        let destroy: Destroy
        let resolveExport: Resolve
        let call: Call

        init(path: String, module: Module, wasi: WASIBridgeToHost) throws {
            let imports = try AOTImports(module: module, wasi: wasi)
            guard let library = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
                throw ValidationError(dlerror().map { String(cString: $0) } ?? "cannot load AOT module")
            }
            func symbol<T>(_ name: String, as: T.Type) throws -> T {
                guard let address = dlsym(library, name) else { throw ValidationError("missing AOT symbol \(name)") }
                return unsafeBitCast(address, to: T.self)
            }
            do {
                let create = try symbol("wk_aot_create", as: Create.self)
                self.destroy = try symbol("wk_aot_destroy", as: Destroy.self)
                self.resolveExport = try symbol("wk_aot_export", as: Resolve.self)
                self.call = try symbol("wk_aot_call", as: Call.self)
                let callback: Import = { opaque, index, memory, size, args, result in
                    guard let opaque, let memory, let args, let result else { return 1 }
                    let imports = Unmanaged<AOTImports>.fromOpaque(opaque).takeUnretainedValue()
                    do {
                        try imports.invoke(index: index, memory: .init(bytes: memory, size: size), arguments: args, result: result)
                        return 0
                    } catch {
                        imports.error = error
                        return 1
                    }
                }
                guard let instance = create(callback, Unmanaged.passUnretained(imports).toOpaque()) else {
                    throw imports.error ?? ValidationError("AOT instantiation failed")
                }
                self.instance = instance
                self.library = library
                self.module = module
                self.imports = imports
            } catch {
                dlclose(library)
                throw error
            }
        }

        func resolve(_ name: String) throws -> UInt32 {
            guard let type = module.exportedFunctionType(named: name), type.parameters.isEmpty, type.results.isEmpty else {
                throw ValidationError("expected () -> () export \(name)")
            }
            let index = name.withCString { resolveExport($0) }
            guard index >= 0 else { throw ValidationError("missing AOT export \(name)") }
            return UInt32(index)
        }

        func invoke(_ index: UInt32) throws {
            let status = call(instance, index, nil, nil)
            if let error = imports.error {
                imports.error = nil
                throw error
            }
            guard status == 0 else { throw ValidationError("AOT trap \(status)") }
        }

        deinit {
            destroy(instance)
            dlclose(library)
        }
    }
#endif
