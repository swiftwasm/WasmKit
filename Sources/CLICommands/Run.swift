import ArgumentParser
import Foundation
import WASI
import WAT
import WasmKit
import WasmKitWASI
import WasmKitWASIThreads
import WasmParser
import WasmTypes

#if os(macOS)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

#if ComponentModel
    import ComponentModel
#endif

#if canImport(os.signpost)
    import os.signpost
#endif

package struct Run: AsyncParsableCommand {
    package static let configuration = CommandConfiguration(
        abstract: "Run a WebAssembly module",
        discussion: """
            This command will parse a WebAssembly module and run it.
            """
    )

    @Flag(
        name: .shortAndLong,
        help: "Enable verbose logging"
    )
    var verbose = false

    @Option(
        name: .customLong("profile"),
        help: ArgumentHelp(
            "Output a profile of the execution to the given file in Google's Trace Event Format",
            valueName: "path"
        )
    )
    var profileOutput: String?

    @Flag(
        inversion: .prefixedEnableDisable,
        help: "Enable or disable Signpost logging (macOS only)"
    )
    var signpost: Bool = false

    @Flag(name: .customLong("wasi-threads"), help: "Enable WASI Threads (implies --feature threads)")
    package var wasiThreads = false

    #if os(Linux) && (arch(x86_64) || arch(arm64)) && !hasFeature(Embedded)
        @Option(help: "Run functions natively where this accelerator library has code for them. Load only a library you trust.")
        var accelerator: String?
    #endif

    #if os(Linux) && arch(x86_64) && !hasFeature(Embedded)
        @Option(help: "Load a trusted precompiled continuation catalog directory for core Wasm modules.")
        var continuationCatalog: String?
    #endif

    @Option(
        name: .customLong("wasi-threads-max"),
        help: "Maximum concurrently live WASI guest threads"
    )
    var wasiThreadsMax = 64

    /// A single WebAssembly proposal accepted by `--feature`.
    struct Feature: ExpressibleByArgument {
        let feature: WasmFeatureSet.Feature

        var wasmFeature: WasmFeatureSet { WasmFeatureSet(feature) }

        init?(argument: String) {
            guard let feature = WasmFeatureSet.Feature.allCases.first(where: { $0.commandLineName == argument }) else {
                return nil
            }
            self.feature = feature
        }

        static var allValueStrings: [String] {
            WasmFeatureSet.Feature.allCases.map(\.commandLineName)
        }

        /// The proposals already enabled without any `--feature` option.
        static var enabledByDefault: [WasmFeatureSet.Feature] {
            WasmFeatureSet.Feature.allCases.filter { WasmFeatureSet.default.contains(WasmFeatureSet($0)) }
        }
    }

    @Option(
        name: .customLong("feature"),
        help: """
            Enable a WebAssembly proposal feature in addition to those enabled by default \
            (\(Feature.enabledByDefault.map(\.commandLineName).joined(separator: ", ")))
            """
    )
    var features: [Feature] = []

    struct EnvOption: ExpressibleByArgument {
        let key: String
        let value: String
        init?(argument: String) {
            var parts = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).makeIterator()
            guard let key = parts.next(), !key.isEmpty, let value = parts.next() else { return nil }
            self.key = String(key)
            self.value = String(value)
        }
    }

    @Option(
        name: .customLong("env"),
        help: ArgumentHelp(
            "Pass an environment variable to the WASI program",
            valueName: "key=value"
        ))
    var environment: [EnvOption] = []

    struct DirOption: ExpressibleByArgument {
        let argument: String

        /// nil when the value has more than one `::`. Rejecting it from `init?` instead would replace
        /// the message `derivePreopens()` throws with ArgumentParser's generic one.
        let paths: (hostPath: String, guestPath: String)?

        init?(argument: String) {
            self.argument = argument
            let components = argument.split(separator: "::", omittingEmptySubsequences: false)
            switch components.count {
            case 1: self.paths = (argument, argument)
            case 2: self.paths = (String(components[0]), String(components[1]))
            default: self.paths = nil
            }
        }
    }

    @Option(
        name: .customLong("dir"),
        help: ArgumentHelp(
            "Grant access to the given host directory, optionally under a different guest path",
            valueName: "host[::guest]"
        ))
    var directories: [DirOption] = []

    @Option(
        name: .customLong("argv0"),
        help: ArgumentHelp(
            "Override argv[0] passed to the WASI program",
            valueName: "value"
        ))
    var argv0: String?

    enum ThreadingModel: String, ExpressibleByArgument, CaseIterable {
        #if !os(WASI)
            case direct
        #endif
        case token

        func resolve() -> EngineConfiguration.ThreadingModel {
            switch self {
            #if !os(WASI)
                case .direct: return .direct
            #endif
            case .token: return .token
            }
        }
    }

    @Option(help: ArgumentHelp("The execution threading model to use", visibility: .hidden))
    var threadingModel: ThreadingModel?

    @Flag(
        name: .customLong("native-regions"),
        help: ArgumentHelp("Run matched regions of interpreter code with precompiled handlers", visibility: .hidden))
    var nativeRegions: Bool = false

    enum CompilationMode: String, ExpressibleByArgument, CaseIterable {
        case eager
        case lazy

        func resolve() -> EngineConfiguration.CompilationMode {
            switch self {
            case .eager: return .eager
            case .lazy: return .lazy
            }
        }
    }

    @Option(
        help: ArgumentHelp(
            "The compilation mode to use for WebAssembly modules",
            valueName: "mode", visibility: .hidden
        )
    )
    var compilationMode: CompilationMode?

    @Option(
        help: ArgumentHelp(
            "The size of the interpreter stack in bytes",
            valueName: "bytes"
        )
    )
    var stackSize: Int?

    @Option(
        help: ArgumentHelp(
            "Limit the execution to N units of fuel, roughly one per WebAssembly operator. "
                + "The execution traps once the budget is exhausted.",
            valueName: "N"
        )
    )
    var fuel: UInt64?

    #if WasmDebuggingSupport

        @Option(
            help: """
                TCP port that a debugger client supporting GDP Remote Protocol (like GDB or LLDB) can connect to. \
                Only WASI Command modules are currently supported by WasmKit debugging facilities.
                """)
        var debuggerPort: Int?

    #endif

    @Argument
    var path: String

    @Argument(
        parsing: .captureForPassthrough,
        help: ArgumentHelp(
            "Arguments to be passed as WASI command-line arguments or function parameters",
            valueName: "arguments"
        )
    )
    var arguments: [String] = []

    package init() {}

    package func run() async throws {
        #if os(Linux) && arch(x86_64) && !hasFeature(Embedded)
            if continuationCatalog != nil && wasiThreads {
                throw ValidationError("--continuation-catalog is unavailable with --wasi-threads.")
            }
        #endif
        #if WasmDebuggingSupport && !os(Windows)

            if let debuggerPort {
                #if os(Linux) && arch(x86_64) && !hasFeature(Embedded)
                    if continuationCatalog != nil {
                        throw ValidationError("--continuation-catalog is unavailable in debugger mode.")
                    }
                #endif
                let debuggerServer = DebuggerServer(
                    port: debuggerPort,
                    logLevel: self.verbose ? .trace : .info,
                    wasmModulePath: self.path,
                    engineConfiguration: self.deriveRuntimeConfiguration(),
                    wasiConfiguration: try self.deriveWASIConfiguration()
                )
                try await debuggerServer.run()
                return
            }

        #endif

        log("Started parsing module", verbose: true)

        let module: Module
        let moduleFeatures = deriveRuntimeConfiguration().features

        if URL(fileURLWithPath: path).pathExtension == "wat" {
            let wat = try String(contentsOfFile: path, encoding: .utf8)
            module = try WasmKit.parseWasm(bytes: wat2wasm(wat, features: moduleFeatures), features: moduleFeatures)
        } else {
            // Sniff the magic bytes to detect the file type (component vs
            // module), then let the parser re-open the file by path.
            var magic: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0, 0, 0, 0, 0)
            let fileHandle = try CLIFile.openRead(path)
            let magicData = try withThrowing {
                try fileHandle.read(upToCount: MemoryLayout.size(ofValue: magic))
            } defer: {
                try fileHandle.close()
            }
            withUnsafeMutableBytes(of: &magic) { buffer in
                buffer.copyBytes(from: magicData)
            }

            let fileType: WasmFileType
            if magicData.count == MemoryLayout.size(ofValue: magic) {
                fileType = detectWasmFileType(magic)
            } else {
                fileType = .unknown
            }

            #if ComponentModel
                if fileType == .component {
                    #if os(Linux) && arch(x86_64) && !hasFeature(Embedded)
                        if continuationCatalog != nil {
                            throw ValidationError("--continuation-catalog requires a core Wasm module.")
                        }
                    #endif
                    log("Detected component binary, parsing component...", verbose: true)
                    let parsedComponent = try parseComponent(filePath: path)
                    try runComponent(component: parsedComponent)
                    return
                }
            #endif

            guard fileType == .coreModule else {
                fatalError("Unsupported WebAssembly file type: \(fileType)")
            }

            let (parsedModule, parseTime) = try measure {
                try WasmKit.parseWasm(filePath: path, features: moduleFeatures)
            }
            log("Finished parsing module: \(parseTime)", verbose: true)
            module = parsedModule
        }

        let (interceptor, finalize) = try deriveInterceptor()
        defer { finalize() }

        let invoke: () throws -> Void
        let store: Store
        if module.exports.contains(where: { $0.name == "_start" }) {
            (store, invoke) = try instantiateWASI(module: module, interceptor: interceptor)
        } else {
            if wasiThreads {
                throw ValidationError("--wasi-threads requires a WASI command module exporting _start.")
            }
            guard let entry = try instantiateNonWASI(module: module, interceptor: interceptor) else {
                return
            }
            (store, invoke) = entry
        }
        // Reported even when the guest traps or exits: knowing what a run consumed before it
        // stopped is the point of asking for a budget in the first place.
        defer { reportFuelConsumption(of: store) }

        if #available(macOS 13.0, iOS 16.0, watchOS 9.0, tvOS 16.0, *) {
            let (_, invokeTime) = try measure(execution: invoke)
            log("Finished invoking function \"\(path)\": \(invokeTime)", verbose: true)
        } else {
            try invoke()
        }
    }

    #if ComponentModel
        /// Run a WebAssembly component.
        func runComponent(component: ParsedComponent) throws {
            let engine = Engine(configuration: deriveRuntimeConfiguration())
            let store = Store(engine: engine)
            let loader = ComponentLoader(store: store)
            let instance = try loader.instantiate(component: component)

            // First argument is the WAVE function call expression
            guard let waveExpression = arguments.first else {
                // List exports if no function specified
                log("Component loaded. Available exports:")
                for export in component.exports {
                    log("  - \(export.name)")
                }
                log("\nUsage: wasmkit run \(path) 'function-name(args...)'")
                log("Example: wasmkit run \(path) 'add(1, 2)'")
                return
            }
            log("Invoking: \(waveExpression)", verbose: true)

            let result = try instance.invoke(waveExpression)
            let output = result.formatResults()
            if !output.isEmpty {
                print(output)
            }
        }
    #endif

    /// Derives the runtime interceptor based on the command line arguments
    func deriveInterceptor() throws -> (interceptor: EngineInterceptor?, finalize: () -> Void) {
        var interceptors: [EngineInterceptor] = []
        var finalizers: [() -> Void] = []

        if self.signpost {
            if let signpostTracer = deriveSignpostTracer() {
                interceptors.append(signpostTracer)
            }
        }
        if let outputPath = self.profileOutput {
            let fileHandle = try CLIFile.createWrite(outputPath)
            let profiler = GuestTimeProfiler { data in
                try? fileHandle.writeAll(Array(data.utf8))
            }
            interceptors.append(profiler)
            finalizers.append {
                profiler.finalize()
                try! fileHandle.close()
                print("\nProfile Completed: \(outputPath) can be viewed using https://ui.perfetto.dev/")
            }
        }
        // If no interceptors are present, return nil explicitly
        // Empty multiplexing interceptor enables runtime tracing but does not
        // do anything other than adding runtime overhead
        if interceptors.isEmpty {
            return (nil, {})
        }
        return (MultiplexingInterceptor(interceptors), { finalizers.forEach { $0() } })
    }

    private func deriveSignpostTracer() -> EngineInterceptor? {
        #if canImport(os.signpost)
            if #available(macOS 12.0, iOS 15.0, watchOS 8.0, tvOS 15.0, *) {
                let signposter = SignpostTracer(signposter: OSSignposter())
                return signposter
            }
        #endif
        log("warning: Signpost logging is not supported on this platform. Ignoring --enable-signpost")
        return nil
    }

    package func deriveRuntimeConfiguration() -> EngineConfiguration {
        // Start from the parser's default set so that `--feature` only ever adds
        // to what the CLI already accepts without any flag.
        var enabledFeatures = features.reduce(into: WasmFeatureSet.default) { $0.insert($1.wasmFeature) }
        if wasiThreads {
            // wasi-threads builds on the core threads proposal, so opting into
            // the former implies the latter. The reverse does not hold.
            enabledFeatures.insert(.threads)
        }
        var configuration = EngineConfiguration(
            threadingModel: self.threadingModel?.resolve(),
            compilationMode: self.compilationMode?.resolve(),
            stackSize: self.stackSize,
            features: enabledFeatures,
            fuelMetering: self.fuel != nil
        )
        configuration.nativeRegions = nativeRegions
        return configuration
    }

    package func deriveEnvironment() -> [String: String] {
        environment.reduce(into: [String: String]()) {
            $0[$1.key] = $1.value
        }
    }

    package func derivePreopens() throws -> [WASIBridgeToHost.Preopen] {
        try directories.map { directory in
            guard let paths = directory.paths else {
                throw ValidationError(
                    """
                    The value '\(directory.argument)' for '--dir' contains more than one '::'. \
                    Use at most one separator, as in 'host::guest'.
                    """
                )
            }
            return WASIBridgeToHost.Preopen(guestPath: paths.guestPath, hostPath: paths.hostPath)
        }
    }

    package mutating func validate() throws {
        _ = try derivePreopens()

        if wasiThreadsMax < 1 {
            throw ValidationError("--wasi-threads-max must be at least 1.")
        }
        if wasiThreads && (signpost || profileOutput != nil) {
            throw ValidationError("Signpost logging and profiling are not supported with --wasi-threads.")
        }
        if wasiThreads, threadingModel == .token {
            throw ValidationError("--wasi-threads requires direct threading and cannot be combined with --threading-model token.")
        }

        #if WasmDebuggingSupport
            if debuggerPort != nil, signpost || profileOutput != nil {
                throw ValidationError(
                    "Signpost logging and profiling are not supported while debugging Wasm modules."
                )
            }
        #endif
    }

    package func deriveWASIArguments() -> [String] {
        [argv0 ?? path] + arguments
    }

    package func deriveWASIConfiguration() throws -> WASIConfiguration {
        WASIConfiguration(
            arguments: deriveWASIArguments(),
            environment: deriveEnvironment(),
            preopens: try derivePreopens()
        )
    }

    func instantiateWASI(module: Module, interceptor: EngineInterceptor?) throws -> (Store, () throws -> Void) {
        let wasi = try WASIBridgeToHost(configuration: deriveWASIConfiguration())
        let engine = Engine(configuration: deriveRuntimeConfiguration(), interceptor: interceptor)
        if wasiThreads {
            let processControl = WASIThreadsProcessControl(
                terminateAfterMainReturn: { code in
                    wasiThreadsTerminateProcess(Int32(truncatingIfNeeded: code))
                },
                terminateAfterWorkerFailure: { error in
                    if let exitCode = error as? WASIExitCode {
                        wasiThreadsTerminateProcess(Int32(truncatingIfNeeded: exitCode.code))
                    }
                    FileHandle.standardError.write(Data(("WASI thread failed: \(error)\n").utf8))
                    wasiThreadsTerminateProcess(1)
                }
            )
            let threads = try WASIThreads(
                module: module,
                engine: engine,
                configuration: .init(maximumThreads: wasiThreadsMax),
                processControl: processControl,
                childImports: { store in
                    var imports = Imports()
                    wasi.link(to: &imports, store: store)
                    return imports
                }
            )
            let store = Store(engine: engine)
            applyFuelBudget(to: store)
            return (
                store,
                {
                    try wasi.runAndClose { wasi in
                        let imports = try threads.makeImports(store: store)
                        let moduleInstance = try module.instantiate(store: store, imports: imports)
                        let exitCode = try wasi.start(moduleInstance)
                        threads.mainThreadDidExit(code: exitCode)
                    }
                }
            )
        }
        let store = Store(engine: engine)
        applyFuelBudget(to: store)
        return (
            store,
            {
                try wasi.runAndClose { wasi in
                    var imports = Imports()
                    wasi.link(to: &imports, store: store)
                    let moduleInstance = try instantiateCoreModule(module, store: store, imports: imports)
                    let exitCode = try wasi.start(moduleInstance)
                    throw ExitCode(Int32(exitCode))
                }
            }
        )
    }

    func instantiateNonWASI(module: Module, interceptor: EngineInterceptor?) throws -> (Store, () throws -> Void)? {
        let (functionName, parameters) = Run.parseInvocation(arguments: self.arguments)
        guard let functionName else {
            log("Error: No function specified to run in a given module.")
            return nil
        }

        let engine = Engine(configuration: deriveRuntimeConfiguration(), interceptor: interceptor)
        let store = Store(engine: engine)
        applyFuelBudget(to: store)
        let instance = try instantiateCoreModule(module, store: store)
        return (
            store,
            {
                log("Started invoking function \"\(functionName)\" with parameters: \(parameters)", verbose: true)
                guard let toInvoke = instance.exports[function: functionName] else {
                    log("Error: Function \"\(functionName)\" not found in the module.")
                    return
                }
                let results = try toInvoke.invoke(parameters)
                print(results.description)
            }
        )
    }

    private func instantiateCoreModule(_ module: Module, store: Store, imports: Imports = [:]) throws -> Instance {
        #if os(Linux) && (arch(x86_64) || arch(arm64)) && !hasFeature(Embedded)
            if let accelerator {
                return try module.instantiate(store: store, imports: imports, accelerator: Accelerator(path: accelerator))
            }
        #endif
        #if os(Linux) && arch(x86_64) && !hasFeature(Embedded)
            if let continuationCatalog {
                let catalog = try ContinuationManifest.loadCatalog(at: continuationCatalog)
                if store.engine.configuration.compilationMode != .eager {
                    return try module.instantiate(store: store, imports: imports, lazyCatalog: catalog).instance
                }
                return try module.instantiate(store: store, imports: imports, catalog: catalog).instance
            }
        #endif
        return try module.instantiate(store: store, imports: imports)
    }

    /// Gives the store the budget requested with `--fuel`, if any.
    func applyFuelBudget(to store: Store) {
        guard let fuel else { return }
        store.fuel = Fuel(remaining: fuel)
    }

    /// Reports what the run consumed, so that `--fuel` also answers "how much would it need?".
    func reportFuelConsumption(of store: Store) {
        guard let budget = fuel, let remaining = store.fuel?.remaining else { return }
        print("fuel consumed: \(budget - remaining), fuel remaining: \(remaining)")
    }

    @available(macOS 13.0, iOS 16.0, watchOS 9.0, tvOS 16.0, *)
    func measure<Result>(
        execution: () throws -> Result
    ) rethrows -> (Result, String) {
        var result: Result!
        let formattedTime = try ContinuousClock().measure {
            result = try execution()
        }

        return (result, formattedTime.description)
    }

    @Sendable func log(_ message: String, verbose: Bool = false) {
        if !verbose || self.verbose {
            FileHandle.standardError.write(Data((message + "\n").utf8))
        }
    }
}

extension Run {
    package static func parseInvocation(arguments: [String]) -> (functionName: String?, parameters: [Value]) {
        let functionName = arguments.first
        let arguments = arguments.dropFirst()

        var parameters: [Value] = []
        for argument in arguments {
            let parameter: Value
            let type = argument.prefix { $0 != ":" }
            let value = argument.drop { $0 != ":" }.dropFirst()
            switch type {
            case "i32": parameter = Value(signed: Int32(value)!)
            case "i64": parameter = Value(signed: Int64(value)!)
            case "f32": parameter = .f32(Float32(value)!.bitPattern)
            case "f64": parameter = .f64(Float64(value)!.bitPattern)
            default: fatalError("unknown type")
            }
            parameters.append(parameter)
        }

        return (functionName, parameters)
    }
}

extension WasmFeatureSet.Feature {
    /// The name this proposal is spelled with on the command line. The switch is
    /// exhaustive on purpose: a proposal added to `WasmFeatureSet` has to be
    /// given a command-line name here before the CLI builds again.
    var commandLineName: String {
        switch self {
        case .memory64: "memory64"
        case .referenceTypes: "reference-types"
        case .threads: "threads"
        case .tailCall: "tail-call"
        case .simd: "simd"
        case .exceptionHandling: "exception-handling"
        case .functionReferences: "function-references"
        case .multiMemory: "multi-memory"
        case .gc: "gc"
        case .wideArithmetic: "wide-arithmetic"
        }
    }
}

private func wasiThreadsTerminateProcess(_ code: Int32) -> Never {
    #if os(macOS)
        Darwin.exit(code)
    #elseif canImport(Glibc)
        Glibc.exit(code)
    #elseif canImport(Musl)
        Musl.exit(code)
    #else
        fatalError("WASI Threads is unavailable on this platform")
    #endif
}
