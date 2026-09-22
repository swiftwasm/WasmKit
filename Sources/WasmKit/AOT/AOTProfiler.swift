// The profiler is only useful to the command line tool, which has a file system to write it to.
#if FileSystem

    /// Records which functions a run spends its time in, for `wasmkit aot --profile` to compile
    /// the hot ones.
    ///
    /// For every Wasm function it counts calls and the time spent in the function itself, not in
    /// its callees; for every caller and callee it counts calls, so that the generator can keep
    /// a hot loop from calling back and forth between compiled and interpreted code. Only the
    /// instance that ran the longest is written, since the indices are those of its module.
    @_documentation(visibility: internal)
    public final class AOTProfiler: EngineInterceptor {
        private struct Key: Hashable {
            let instance: Int
            let index: UInt32
        }

        private struct Activation {
            let key: Key?
            let start: ContinuousClock.Instant
            var childTime: Duration = .zero
        }

        private var calls: [Key: UInt64] = [:]
        private var selfTime: [Key: Duration] = [:]
        private var edges: [Key: [UInt32: UInt64]] = [:]
        private var stack: [Activation] = []

        public init() {}

        public func onEnterFunction(_ function: Function) {
            let key = Self.key(of: function)
            if let key {
                calls[key, default: 0] += 1
                if let caller = stack.last?.key, caller.instance == key.instance {
                    edges[caller, default: [:]][key.index, default: 0] += 1
                }
            }
            stack.append(Activation(key: key, start: .now))
        }

        public func onExitFunction(_ function: Function) {
            // A trap or an exception leaves functions without calling this, which only makes the
            // callers look slower.
            guard let activation = stack.popLast() else { return }
            let elapsed = activation.start.duration(to: .now)
            if let key = activation.key {
                selfTime[key, default: .zero] += elapsed - activation.childTime
            }
            if !stack.isEmpty {
                stack[stack.count - 1].childTime += elapsed
            }
        }

        private static func key(of function: Function) -> Key? {
            guard function.handle.isWasm else { return nil }
            let entity = function.handle.wasm
            return Key(instance: entity.instance.bitPattern, index: entity.index)
        }

        /// The profile in the text format `wasmkit aot --profile` reads.
        ///
        ///     wasmkit-aot-profile 1
        ///     f <function index> <calls> <self time in nanoseconds>
        ///     e <caller index> <callee index> <calls>
        public func profileText() -> String {
            var totals: [Int: Duration] = [:]
            for (key, time) in selfTime {
                totals[key.instance, default: .zero] += time
            }
            guard let instance = totals.max(by: { $0.value < $1.value })?.key else {
                return "wasmkit-aot-profile 1\n"
            }
            var lines = ["wasmkit-aot-profile 1"]
            for (key, count) in calls.sorted(by: { $0.key.index < $1.key.index }) where key.instance == instance {
                let (seconds, attoseconds) = (selfTime[key] ?? .zero).components
                let nanoseconds = max(0, seconds * 1_000_000_000 + attoseconds / 1_000_000_000)
                lines.append("f \(key.index) \(count) \(nanoseconds)")
            }
            for (caller, callees) in edges.sorted(by: { $0.key.index < $1.key.index }) where caller.instance == instance {
                for (callee, count) in callees.sorted(by: { $0.key < $1.key }) {
                    lines.append("e \(caller.index) \(callee) \(count)")
                }
            }
            return lines.joined(separator: "\n") + "\n"
        }
    }

#endif
