#if os(Linux) && (arch(x86_64) || arch(arm64)) && !hasFeature(Embedded)
    import ArgumentParser
    import Foundation
    import Glibc
    @_spi(OnlyForCLI) import WasmKit
    import WasmKitWASI

    package struct ProfileAccelerator: ParsableCommand {
        package static let configuration = CommandConfiguration(
            commandName: "profile-accelerator",
            abstract: "Record which functions of a macro plugin run, to choose the contents of an accelerator")

        @Argument(help: "Donor plugin.")
        var input: String
        @Option(help: "JSON capability request.")
        var handshake: String
        @Option(help: "Expansion requests, one JSON object per line.")
        var requests: String
        @Option(name: .shortAndLong, help: "The profile to write, for build-accelerator --profile.")
        var output: String

        package init() {}

        package func run() throws {
            let module = try parseWasm(filePath: input)
            let handshake = try Data(contentsOf: URL(filePath: handshake))
            let requests = try Data(contentsOf: URL(filePath: requests)).split(separator: UInt8(ascii: "\n")).map { Data($0) }
            guard !requests.isEmpty else { throw ValidationError("no requests") }
            let (profile, trapped) = try Self.profile(module, handshake: handshake, requests: requests)
            try JSONEncoder().encode(profile).write(to: URL(filePath: output), options: .atomic)
            print("\(input): \(profile.functions.count) functions ran in \(requests.count) requests")
            // What a request would have run after a trap is missing from the profile.
            if !trapped.isEmpty { print("  trapped: requests \(trapped.map { "\($0 + 1)" }.joined(separator: ", "))") }
        }

        package static func profile(
            _ module: Module, handshake: Data, requests: [Data]
        ) throws -> (profile: AcceleratorProfile, trapped: [Int]) {
            let imports = module.imports.filter { if case .function = $0.descriptor { true } else { false } }.count
            let emitter = try CEmitter(module: module)
            let names = requests.map(role(of:))
            let roles = Set(names).sorted()
            let roleOfRequest = names.map { roles.firstIndex(of: $0)! }
            let recorder = Recorder(functionCount: imports + emitter.functionCount, roleCount: roles.count)

            func start() throws -> MacroSession { try MacroSession(module: module, interceptor: recorder, handshake: handshake) }

            // What a first expansion runs. Much of it, such as lazy initializers, never runs again in the same
            // instance, so each request gets its own.
            var trapped: [Int] = []
            for (index, request) in requests.enumerated() {
                recorder.begin(.counting, role: roleOfRequest[index])
                do { _ = try start().exchange(request) } catch is Trap { trapped.append(index) }
            }
            // What later expansions spend their time in. The interpreter translates functions as they first run,
            // which the first round gets out of the way.
            recorder.begin(.ignoring, role: 0)
            let session = try start()
            for phase in [Recorder.Phase.ignoring, .timing] {
                for (index, request) in requests.enumerated() where !trapped.contains(index) {
                    recorder.begin(phase, role: roleOfRequest[index])
                    _ = try session.exchange(request)
                }
            }

            var functions: [AcceleratorProfile.Function] = []
            for index in 0..<emitter.functionCount {
                let recorded = index + imports
                let counts = recorder.requestCounts.map { $0[recorded] }
                guard counts.contains(where: { $0 > 0 }), let key = try emitter.acceleratorKey(index) else { continue }
                functions.append(
                    .init(
                        key: [key.0, key.1], size: emitter.bodySize(index), requests: counts,
                        time: recorder.times.map { $0[recorded] }))
            }
            let counted = roles.map { role in AcceleratorProfile.Role(name: role, requests: names.filter { $0 == role }.count) }
            return (AcceleratorProfile(roles: counted, functions: functions), trapped)
        }

        private static func role(of request: Data) -> String {
            let message = (try? JSONSerialization.jsonObject(with: request)) as? [String: [String: Any]]
            return message?.values.first?["macroRole"] as? String ?? ""
        }

        /// Notes the functions each request runs, and charges time to the innermost one.
        private final class Recorder: EngineInterceptor {
            enum Phase { case counting, timing, ignoring }

            /// By role, then function.
            private(set) var requestCounts: [[Int]]
            private(set) var times: [[UInt64]]
            private var lastRequest: [Int]
            private var request = 0
            private var role = 0
            private var phase = Phase.ignoring
            private var stack: [Int] = []
            private var resumed: UInt64 = 0

            init(functionCount: Int, roleCount: Int) {
                requestCounts = Array(repeating: Array(repeating: 0, count: functionCount), count: roleCount)
                times = Array(repeating: Array(repeating: 0, count: functionCount), count: roleCount)
                lastRequest = Array(repeating: 0, count: functionCount)
            }

            func begin(_ phase: Phase, role: Int) {
                self.phase = phase
                self.role = role
                request += 1
                stack = []
            }

            func onEnterFunction(_ function: Function) {
                guard let index = function.wasmIndex.map(Int.init) else { return }
                switch phase {
                case .counting:
                    if lastRequest[index] != request {
                        lastRequest[index] = request
                        requestCounts[role][index] += 1
                    }
                case .timing:
                    charge()
                    stack.append(index)
                    resumed = now()
                case .ignoring: break
                }
            }

            func onExitFunction(_ function: Function) {
                guard phase == .timing, function.wasmIndex != nil else { return }
                charge()
                _ = stack.popLast()
                resumed = now()
            }

            private func charge() {
                if let index = stack.last { times[role][index] += now() - resumed }
            }

            private func now() -> UInt64 {
                var time = timespec()
                // The clock of the thread's CPU time would be more exact, but reading it takes a system call.
                clock_gettime(CLOCK_MONOTONIC, &time)
                return UInt64(time.tv_sec) * 1_000_000_000 + UInt64(time.tv_nsec)
            }
        }
    }

    /// A macro plugin that handles one message at a time in the interpreter.
    ///
    /// Messages go through files, which unlike pipes have room for any message without a second thread.
    private final class MacroSession {
        private let wasi: WASIBridgeToHost
        private let pump: Function
        private let toGuest: (write: FileHandle, read: FileHandle)
        private let fromGuest: (write: FileHandle, read: FileHandle)

        init(module: Module, interceptor: any EngineInterceptor, handshake: Data) throws {
            toGuest = try Self.channel()
            fromGuest = try Self.channel()
            wasi = try WASIBridgeToHost(
                stdin: toGuest.read.fileDescriptor, stdout: fromGuest.write.fileDescriptor, stderr: STDERR_FILENO)
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .direct), interceptor: interceptor))
            var imports = Imports()
            wasi.link(to: &imports, store: store)
            let instance = try module.instantiate(store: store, imports: imports)
            guard let start = instance.exports[function: "_start"], let pump = instance.exports[function: "swift_wasm_macro_v1_pump"] else {
                throw ValidationError("missing macro entry point")
            }
            self.pump = pump
            _ = try start([])
            _ = try exchange(handshake)
        }

        deinit { try? wasi.close() }

        /// Two handles with separate positions in a file that goes away with them.
        private static func channel() throws -> (write: FileHandle, read: FileHandle) {
            let url = FileManager.default.temporaryDirectory.appending(path: "wasmkit-macro-\(UUID().uuidString)")
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw ValidationError("could not create \(url.path)") }
            defer { try? FileManager.default.removeItem(at: url) }
            return (try FileHandle(forWritingTo: url), try FileHandle(forReadingFrom: url))
        }

        func exchange(_ message: Data) throws -> Data {
            var length = UInt64(message.count).littleEndian
            try toGuest.write.write(contentsOf: withUnsafeBytes(of: &length) { Data($0) } + message)
            _ = try pump([])
            let header = try read(8)
            return try read(Int(header.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }))
        }

        private func read(_ count: Int) throws -> Data {
            guard let data = try fromGuest.read.read(upToCount: count), data.count == count else {
                throw ValidationError("incomplete macro response")
            }
            return data
        }
    }
#endif
