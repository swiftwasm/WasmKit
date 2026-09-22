// Deciding which functions to compile.
//
// Compiled code is several times larger than the Wasm it comes from and slow to compile, so for a
// large module the default is to compile only what a profile shows to be hot. A module with at
// most `automaticLimit` bytes of code is compiled entirely without asking.

/// A profile written by `wasmkit run --aot-profile`.
public struct AOTProfile: Sendable {
    public struct Function: Sendable {
        public var calls: UInt64
        /// Nanoseconds spent in the function itself, not in its callees.
        public var selfTime: UInt64
    }

    public var functions: [UInt32: Function] = [:]
    /// Calls by caller, then callee.
    public var edges: [UInt32: [UInt32: UInt64]] = [:]

    public init() {}

    /// Parses the text format, one record per line:
    ///
    ///     wasmkit-aot-profile 1
    ///     f <function index> <calls> <self time in nanoseconds>
    ///     e <caller index> <callee index> <calls>
    public init(text: String) throws {
        var lines = text.split(separator: "\n")
        guard lines.first == "wasmkit-aot-profile 1" else {
            throw AOTGeneratorError("not a profile written by `wasmkit run --aot-profile`")
        }
        lines.removeFirst()
        for line in lines {
            let fields = line.split(separator: " ")
            switch (fields.first, fields.count) {
            case ("f", 4):
                guard let index = UInt32(fields[1]), let calls = UInt64(fields[2]), let time = UInt64(fields[3]) else {
                    throw AOTGeneratorError("malformed profile line: \(line)")
                }
                functions[index] = Function(calls: calls, selfTime: time)
            case ("e", 4):
                guard let caller = UInt32(fields[1]), let callee = UInt32(fields[2]), let calls = UInt64(fields[3]) else {
                    throw AOTGeneratorError("malformed profile line: \(line)")
                }
                edges[caller, default: [:]][callee] = calls
            default:
                throw AOTGeneratorError("malformed profile line: \(line)")
            }
        }
    }
}

extension AOTSelection {
    /// The code size up to which ``automatic`` compiles every function.
    public static let automaticLimit = 256 * 1024

    /// The functions to try to compile, and a warning to report, if any.
    func candidates(in info: ModuleInfo) -> (Set<UInt32>, warning: String?) {
        let defined = info.definedFunctionIndices
        switch self {
        case .all:
            return (Set(defined), nil)
        case .automatic:
            let size = defined.reduce(0) { $0 + info.code($1).expression.count }
            guard size <= Self.automaticLimit else {
                return (
                    [],
                    "the module has \(size) bytes of code, more than the \(Self.automaticLimit) compiled without a profile; "
                        + "compiling nothing. Record one with `wasmkit run --aot-profile`, or compile everything with --all"
                )
            }
            return (Set(defined), nil)
        case .functions(let set):
            return (set.filter { defined.contains($0) }, nil)
        case .namePrefix(let prefix):
            return (Set(defined.filter { info.names[$0]?.hasPrefix(prefix) ?? false }), nil)
        case .profile(let profile, let coverage, let codeSizeLimit):
            return (Self.hotFunctions(profile, info: info, coverage: coverage, codeSizeLimit: codeSizeLimit), nil)
        }
    }

    /// The functions that cover `coverage` of the profiled time, then the callees they call
    /// often, within `codeSizeLimit` bytes of Wasm code.
    static func hotFunctions(_ profile: AOTProfile, info: ModuleInfo, coverage: Double, codeSizeLimit: Int) -> Set<UInt32> {
        let defined = info.definedFunctionIndices
        func size(_ index: UInt32) -> Int { info.code(index).expression.count }
        let total = profile.functions.values.reduce(0) { $0 + $1.selfTime }
        var selected: Set<UInt32> = []
        var covered: UInt64 = 0
        var codeSize = 0
        for (index, function) in profile.functions.sorted(by: { $0.value.selfTime > $1.value.selfTime }) {
            guard Double(covered) < coverage * Double(total) else { break }
            guard defined.contains(index), codeSize + size(index) <= codeSizeLimit else { continue }
            selected.insert(index)
            covered += function.selfTime
            codeSize += size(index)
        }
        // A callee the compiled code calls often is compiled too, so that a hot loop does not
        // cross into the interpreter on every iteration.
        let totalCalls = profile.functions.values.reduce(0) { $0 + $1.calls }
        let threshold = max(1, totalCalls / 1000)
        var changed = true
        while changed {
            changed = false
            for caller in selected {
                for (callee, calls) in profile.edges[caller] ?? [:]
                where calls >= threshold && !selected.contains(callee) && defined.contains(callee)
                    && codeSize + size(callee) <= codeSizeLimit
                {
                    selected.insert(callee)
                    codeSize += size(callee)
                    changed = true
                }
            }
        }
        return selected
    }
}
