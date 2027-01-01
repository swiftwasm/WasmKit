import Foundation
import WasmKit
import WasmParser

/// The host side of kwemu's JIT tier (unkernel's js/core/jit.ts).
///
/// kwemu compiles hot aarch64 blocks into small Wasm modules in guest memory
/// and asks the host to install each one into a slot of the kernel's
/// function table, where its interpreter then calls it. A module imports
/// `env.memory` and `env.table` (the kernel's) and exports `f`.
final class JitHost {
    // kw_host_jit_caps bits (include/kw_emu.h).
    static let capAvailable: UInt32 = 1
    static let capMem32: UInt32 = 2
    static let capTable: UInt32 = 16
    static let capSimd: UInt32 = 32
    static let capTail: UInt32 = 128
    static let capChain: UInt32 = 512
    static let capWideMul: UInt32 = 1024

    /// The Wasm features the compiled modules may use.
    static let features: WasmFeatureSet = [.referenceTypes, .exceptionHandling, .simd, .tailCall, .wideArithmetic]

    private let store: Store
    private let memory: WasmKit.Memory
    private let table: WasmKit.Table
    private let caps: UInt32
    private let log: (String) -> Void

    /// The original function of every slot holding a compiled block.
    private var saved: [Int: Reference] = [:]

    private(set) var compiled = 0
    private(set) var failed = 0
    private(set) var freed = 0
    private(set) var compileNs: UInt64 = 0
    private(set) var bytes = 0

    init(store: Store, memory: WasmKit.Memory, table: WasmKit.Table, caps: UInt32, log: @escaping (String) -> Void) {
        self.store = store
        self.memory = memory
        self.table = table
        self.caps = caps
        self.log = log
    }

    func handlers(host: KernelHost) -> [String: KernelHost.Handler] {
        [
            "kw_host_jit_caps": { [unowned self] _ in [.i32(caps)] },
            "kw_host_jit_compile": { [unowned self, unowned host] a in
                // Never throws into the kernel: a failed block stays interpreted.
                let status = compile(host: host, address: Int(a[0].i64), count: Int(a[1].i64), slot: Int(a[2].i32))
                return [.i32(UInt32(bitPattern: status))]
            },
            "kw_host_jit_free": { [unowned self] a in
                free(slot: Int(a[0].i32))
                return []
            },
        ]
    }

    private func compile(host: KernelHost, address: Int, count: Int, slot: Int) -> Int32 {
        let start = DispatchTime.now().uptimeNanoseconds
        defer { compileNs += DispatchTime.now().uptimeNanoseconds - start }
        do {
            guard count > 0, count <= 1 << 20, slot >= 0, slot < Int(table.type.limits.min) else {
                throw HostError("bad compile request: \(count) bytes into slot \(slot)")
            }
            let code = Array(UnsafeRawBufferPointer(host.bytes(address, count)))
            let module = try parseWasm(bytes: code, features: Self.features)
            var imports = Imports()
            imports.define(module: "env", name: "memory", memory)
            imports.define(module: "env", name: "table", table)
            let instance = try module.instantiate(store: store, imports: imports)
            guard let f = instance.exports[function: "f"] else { throw HostError("the module exports no function f") }

            if saved[slot] == nil { saved[slot] = table[slot] }
            table[slot] = f.reference
            compiled += 1
            bytes += count
            // 1: compiles cost what they should (kwemu keeps its threshold).
            return 1
        } catch {
            failed += 1
            if failed <= 5 { log("jit: compile into slot \(slot) failed: \(error)") }
            return -1
        }
    }

    private func free(slot: Int) {
        guard let original = saved.removeValue(forKey: slot) else {
            log("jit: free of slot \(slot), which holds no compiled block")
            return
        }
        table[slot] = original
        freed += 1
    }
}
