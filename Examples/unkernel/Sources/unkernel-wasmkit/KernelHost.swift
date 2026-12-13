import Foundation
import WasmKit

#if canImport(Glibc)
    import Glibc
#elseif canImport(Darwin)
    import Darwin
#endif

/// The kernel's view of the host: the imports of `unkernel.wasm`
/// (`wasi_snapshot_preview1` and `unkernel`), on WasmKit.
///
/// The UP kernel is one instance with one CPU. Only one of its threads runs
/// guest code at a time (``TaskSwitcher``), and every import below runs on
/// that thread, so guest memory needs no locking. Other host threads (console
/// input) never touch guest memory: they queue their work under `lock`, and
/// the kernel thread applies it at a safe point.
final class KernelHost: @unchecked Sendable {
    // Host IRQ bits in `wasm_host_irqs` (arch/wasm/include/asm/irq.h).
    static let irqConsole = 1
    static let irqNet = 2
    static let irqBlock = 3

    struct Options {
        var memoryMiB = 256
        var cmdline = ""
        var initrd: [UInt8] = []
        var disks: [BlockDisk] = []
        var verbose = false
        /// User-mode networking through libslirp; nil: no network device.
        var network: [NetworkHost.Forward]?
        /// kw_host_jit_caps for kwemu's JIT tier; 0: interpreter only.
        var jitCaps: UInt32 =
            JitHost.capAvailable | JitHost.capMem32 | JitHost.capTable | JitHost.capTail | JitHost.capChain
    }

    let options: Options
    let console = Console()
    let switcher = TaskSwitcher()
    let block: BlockHost
    let network: NetworkHost?
    private(set) var jit: JitHost?

    private(set) var base: UnsafeMutableRawPointer!
    private(set) var memorySize = 0
    private var irqAddress: Int?

    // Shared with the console thread, under `lock`.
    private let lock = NSCondition()
    private var input: [UInt8] = []
    private var inputOffset = 0
    private var pendingIrqs: UInt32 = 0
    private var wakeRequested = false
    /// Ethernet frames for the guest's kwnet, oldest first.
    private var rxFrames: [[UInt8]] = []

    private var stderrTail: [UInt8] = []
    private let args: [[UInt8]]
    private let startNs: UInt64
    private var fds: [UInt32: WasiFd] = [:]

    init(options: Options) throws {
        self.options = options
        var args = [Array("vmlinux".utf8) + [0]]
        if !options.cmdline.isEmpty { args.append(Array(options.cmdline.utf8) + [0]) }
        self.args = args
        self.startNs = Self.clockNs(CLOCK_MONOTONIC)
        self.block = BlockHost(disks: options.disks)
        self.network = try options.network.map { try NetworkHost(forwards: $0) }
        fds = [0: .stdin, 1: .stdout, 2: .stderr, 3: .directory(name: Array("/".utf8))]
        block.raise = { [unowned self] in self.raiseIrq(Self.irqBlock) }
        network?.deliver = { [unowned self] frame in
            lock.withLock {
                rxFrames.append(frame)
                pendingIrqs |= 1 << UInt32(Self.irqNet)
                wakeRequested = true
                lock.signal()
            }
        }
        network?.log = { [unowned self] in log($0) }
    }

    // MARK: - Boot

    func run(module: Module, importTypes: [String: FunctionType]) throws -> Never {
        let engine = Engine(configuration: EngineConfiguration(stackSize: 1 << 21, features: JitHost.features))
        let store = Store(engine: engine)

        let pages = UInt64((options.memoryMiB << 20 + 0xffff) >> 16)
        let memory = try Memory(store: store, type: MemoryType(min: pages, max: pages))
        // The memory never grows (min == max; the kernel sizes RAM from it once
        // at boot), so its storage stays where it is for the whole run.
        memorySize = Int(pages) << 16
        base = try memory.withUnsafeMutableBufferPointer(offset: 0, count: memorySize) { $0.baseAddress! }

        var imports = Imports()
        imports.define(module: "env", name: "memory", memory)
        try defineFunctions(module: module, importTypes: importTypes, store: store, into: &imports)

        let started = Date()
        let instance = try module.instantiate(store: store, imports: imports)
        if options.verbose { log("instantiated in \(Int(Date().timeIntervalSince(started) * 1000)) ms") }

        guard case .i64(let irq) = instance.exports[global: "wasm_host_irqs"]?.value,
            let start = instance.exports[function: "_start"],
            let retFromFork = instance.exports[function: "ret_from_fork"]
        else { throw HostError("not an unkernel kernel: missing _start, ret_from_fork or wasm_host_irqs") }
        irqAddress = Int(irq)
        // kwemu asks for the JIT in kw_cpu_init, early in _start.
        if options.jitCaps != 0, let table = instance.exports[table: "__indirect_function_table"] {
            jit = JitHost(store: store, memory: memory, table: table, caps: options.jitCaps) { [unowned self] in log($0) }
        }
        if let abi = instance.exports[function: "kw_abi_version"], options.verbose {
            log("kwemu ABI \(try abi.invoke())")
        }

        switcher.retFromFork = retFromFork
        switcher.onTrap = { [unowned self] error in
            log("wasm trap: \(error)")
            exit(code: 254)
        }
        switcher.onFatal = { [unowned self] message in
            log("fatal: \(message)")
            exit(code: 255)
        }

        console.onInput = { [unowned self] bytes in
            lock.withLock {
                input += bytes
                pendingIrqs |= 1 << Self.irqConsole
                wakeRequested = true
                lock.signal()
            }
        }
        console.onResize = { [unowned self] in raiseIrq(Self.irqConsole) }
        console.onQuit = { [unowned self] in
            log("quit")
            exit(code: 0)
        }
        console.start()

        nonisolated(unsafe) let entry = start
        switcher.startBoot(name: "kernel _start") { try entry.invoke() }
        while true { sleep(3600) }
    }

    /// Sets a host IRQ bit (from any thread) and ends an idle wait.
    func raiseIrq(_ bit: Int) {
        lock.withLock {
            pendingIrqs |= 1 << UInt32(bit)
            wakeRequested = true
            lock.signal()
        }
    }

    /// Moves IRQ bits raised by other host threads into `wasm_host_irqs`.
    ///
    /// Called on the kernel thread only, at points where the kernel expects
    /// the host to have run: every clock read (the kernel reads the clock at
    /// the end of each user-mode slice, before it looks at the IRQ word) and
    /// after an idle wait.
    private func deliverIrqs() {
        guard let irqAddress else { return }
        let bits = lock.withLock { () -> UInt32 in
            let bits = pendingIrqs
            pendingIrqs = 0
            return bits
        }
        if bits != 0 { store32(irqAddress, load32(irqAddress) | bits) }
    }

    func exit(code: Int32) -> Never {
        console.restore()
        if options.verbose {
            log("exit \(code) after \(switcher.switches) task switches on \(switcher.threadsStarted) threads")
            if let jit {
                log("jit: \(jit.compiled) blocks compiled (\(jit.bytes / 1024) KiB, \(jit.compileNs / 1_000_000) ms), \(jit.freed) freed, \(jit.failed) failed")
            }
        }
        Foundation.exit(code)
    }

    func log(_ message: String) {
        FileHandle.standardError.write(Data("\r\n[host] \(message)\r\n".utf8))
    }

    // MARK: - Guest memory

    @inline(__always) func pointer(_ address: Int, _ count: Int) -> UnsafeMutableRawPointer {
        precondition(address >= 0 && count >= 0 && address <= memorySize - count, "guest access out of bounds")
        return base + address
    }
    @inline(__always) func load32(_ a: Int) -> UInt32 { pointer(a, 4).loadUnaligned(as: UInt32.self) }
    @inline(__always) func load64(_ a: Int) -> UInt64 { pointer(a, 8).loadUnaligned(as: UInt64.self) }
    @inline(__always) func load16(_ a: Int) -> UInt16 { pointer(a, 2).loadUnaligned(as: UInt16.self) }
    @inline(__always) func load8(_ a: Int) -> UInt8 { pointer(a, 1).load(as: UInt8.self) }
    @inline(__always) func store32(_ a: Int, _ v: UInt32) { pointer(a, 4).storeBytes(of: v, as: UInt32.self) }
    @inline(__always) func store64(_ a: Int, _ v: UInt64) { pointer(a, 8).storeBytes(of: v, as: UInt64.self) }
    @inline(__always) func store16(_ a: Int, _ v: UInt16) { pointer(a, 2).storeBytes(of: v, as: UInt16.self) }
    @inline(__always) func store8(_ a: Int, _ v: UInt8) { pointer(a, 1).storeBytes(of: v, as: UInt8.self) }
    func bytes(_ a: Int, _ count: Int) -> UnsafeMutableRawBufferPointer {
        UnsafeMutableRawBufferPointer(start: pointer(a, count), count: count)
    }

    // MARK: - Imports

    typealias Handler = ([Value]) throws -> [Value]

    private func defineFunctions(
        module: Module, importTypes: [String: FunctionType], store: Store, into imports: inout Imports
    ) throws {
        var handlers: [String: [String: Handler]] = [
            "wasi_snapshot_preview1": wasiHandlers(),
            "unkernel": unkernelHandlers(),
        ]
        handlers["unkernel"]!.merge(block.handlers(host: self)) { _, new in new }
        if network != nil { handlers["unkernel"]!.merge(networkHandlers()) { _, new in new } }
        // Created after instantiation (it needs the kernel's table): forward to it.
        for name in ["kw_host_jit_caps", "kw_host_jit_compile", "kw_host_jit_free"] {
            handlers["unkernel"]![name] = { [unowned self] args in
                guard let jit else { return name == "kw_host_jit_caps" ? [.i32(0)] : [.i32(UInt32(bitPattern: -1))] }
                return try jit.handlers(host: self)[name]!(args)
            }
        }

        var missing: [String] = []
        for entry in module.imports {
            guard case .function = entry.descriptor else { continue }
            guard let type = importTypes["\(entry.module).\(entry.name)"] else {
                throw HostError("bad type for \(entry.module).\(entry.name)")
            }
            var handler = handlers[entry.module]?[entry.name]
            if handler == nil {
                missing.append(entry.name)
                handler = absentDevice(module: entry.module, name: entry.name, type: type)
            }
            let body = handler!
            imports.define(
                module: entry.module, name: entry.name,
                Function(store: store, parameters: type.parameters, results: type.results) { _, args in
                    try body(args)
                })
        }
        if options.verbose, !missing.isEmpty {
            log("devices this host does not offer: \(missing.joined(separator: ", "))")
        }
    }

    /// An import of a device this host does not have: its probe answers that
    /// there is no device, so the kernel registers none and calls nothing else
    /// of it. Any other call is a host bug, and traps.
    private func absentDevice(module: String, name: String, type: FunctionType) -> Handler {
        let enodev: Int64 = -19
        func result(_ v: Int64) -> [Value] {
            type.results.map { $0 == .i64 ? .i64(UInt64(bitPattern: v)) : .i32(UInt32(truncatingIfNeeded: v)) }
        }
        switch name {
        case "wasm_driver_virtio_init": return { _ in result(0) }  // no virtio devices
        case "wasm_driver_net_init": return { _ in result(-1) }  // no network
        case "kw_host_jit_caps": return { _ in result(0) }  // kwemu's interpreter only
        case _ where module == "unkernel" && name.hasPrefix("wasm_driver_") && name.hasSuffix("_init"):
            return { _ in result(enodev) }
        default:
            return { [unowned self] _ in
                log("unexpected call of the unimplemented import \(module).\(name)")
                throw HostError("unimplemented import \(module).\(name)")
            }
        }
    }

    private func unkernelHandlers() -> [String: Handler] {
        [
            "wasm_switch_to": { [unowned self] a in
                let prev = try switcher.switchTo(
                    prev: a[0].i64, next: a[1].i64, isNew: a[2].i32 != 0, prevDead: a[3].i32 != 0)
                return [.i64(prev)]
            },
            // Only a snapshot in progress stops here; there is none.
            "wasm_snapshot_point": { _ in [.i32(UInt32(bitPattern: -16))] },  // -EBUSY
            "wasm_dump_stacktrace": { [unowned self] a in
                if a[1].i64 > 0 { store8(Int(a[0].i64), 0) }
                return []
            },
            "wasm_driver_console_size": { [unowned self] _ in [.i32(console.size)] },
        ]
    }

    // MARK: - kwnet

    private func networkHandlers() -> [String: Handler] {
        [
            "wasm_driver_net_init": { [unowned self] a in
                let network = network!
                network.mac.withUnsafeBytes { bytes(Int(a[0].i64), 6).copyMemory(from: $0) }
                network.start()
                return [.i64(0)]
            },
            "wasm_driver_net_send": { [unowned self] a in
                network!.send(UnsafeRawBufferPointer(bytes(Int(a[0].i64), Int(a[1].i64))))
                return [.i64(a[1].i64)]
            },
            "wasm_driver_net_rx_len": { [unowned self] _ in
                [.i64(UInt64(lock.withLock { rxFrames.first?.count ?? 0 }))]
            },
            // Copies at most `max` bytes of the next frame; returns its length.
            "wasm_driver_net_recv": { [unowned self] a in
                guard let frame = lock.withLock({ rxFrames.isEmpty ? nil : rxFrames.removeFirst() }) else {
                    return [.i64(0)]
                }
                let address = Int(a[0].i64)
                if address != 0 {
                    let n = min(frame.count, Int(a[1].i64))
                    frame.withUnsafeBytes { bytes(address, n).copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[..<n])) }
                }
                return [.i64(UInt64(frame.count))]
            },
        ]
    }

    // MARK: - WASI (arch/wasm/kernel/wasi.c's subset)

    enum WasiFd {
        case stdin, stdout, stderr
        case directory(name: [UInt8])
        case file(data: [UInt8], position: Int)
    }

    enum Errno: UInt32 {
        case success = 0
        case again = 6
        case badf = 8
        case inval = 28
        case noent = 44
        case notdir = 54
        case rofs = 69
    }

    static func clockNs(_ id: clockid_t) -> UInt64 {
        var ts = timespec()
        clock_gettime(id, &ts)
        return UInt64(ts.tv_sec) * 1_000_000_000 + UInt64(ts.tv_nsec)
    }

    private func clockNs(id: UInt32) -> UInt64 {
        id == 0 ? Self.clockNs(CLOCK_REALTIME) : Self.clockNs(CLOCK_MONOTONIC) - startNs
    }

    private struct Subscription {
        var userdata: UInt64
        var tag: UInt8
        var clock: UInt32 = 0
        var deadline: UInt64 = 0
        var fd: UInt32 = 0
    }

    private struct Event {
        var userdata: UInt64
        var type: UInt8
        var error: UInt16 = 0
        var nbytes: UInt64 = 0
    }

    private func queuedInput() -> Int { lock.withLock { input.count - inputOffset } }

    private func readyEvents(_ subs: [Subscription]) -> [Event] {
        var events: [Event] = []
        for s in subs {
            var ev = Event(userdata: s.userdata, type: s.tag)
            switch s.tag {
            case 0:  // clock
                if clockNs(id: s.clock) >= s.deadline { events.append(ev) }
                continue
            case 1:  // fd_read
                switch fds[s.fd] {
                case .stdin:
                    let q = queuedInput()
                    if q == 0 { continue }
                    ev.nbytes = UInt64(q)
                case .file(let data, let position):
                    ev.nbytes = UInt64(data.count - position)
                default:
                    ev.error = UInt16(Errno.badf.rawValue)
                }
            default:  // fd_write
                switch fds[s.fd] {
                case .stdout, .stderr: break
                default: ev.error = UInt16(Errno.badf.rawValue)
                }
            }
            events.append(ev)
        }
        return events
    }

    private func writeEvents(_ events: [Event], out: Int, nevents: Int) {
        for (i, ev) in events.enumerated() {
            let b = out + 32 * i
            bytes(b, 32).initializeMemory(as: UInt8.self, repeating: 0)
            store64(b, ev.userdata)
            store16(b + 8, ev.error)
            store8(b + 10, ev.type)
            store64(b + 16, ev.nbytes)
        }
        store32(nevents, UInt32(events.count))
    }

    private func iovecs(_ iovs: Int, _ n: Int) -> [(Int, Int)] {
        (0..<n).map { (Int(load32(iovs + 8 * $0)), Int(load32(iovs + 8 * $0 + 4))) }
    }

    private func wasiHandlers() -> [String: Handler] {
        func ok(_ e: Errno = .success) -> [Value] { [.i32(e.rawValue)] }
        return [
            "args_sizes_get": { [unowned self] a in
                store32(Int(a[0].i32), UInt32(args.count))
                store32(Int(a[1].i32), UInt32(args.reduce(0) { $0 + $1.count }))
                return ok()
            },
            "args_get": { [unowned self] a in
                let argv = Int(a[0].i32)
                var buf = Int(a[1].i32)
                for (i, arg) in args.enumerated() {
                    store32(argv + 4 * i, UInt32(buf))
                    arg.withUnsafeBytes { bytes(buf, arg.count).copyMemory(from: $0) }
                    buf += arg.count
                }
                return ok()
            },
            // Hot: the kernel's clocksource, and its look for host IRQs.
            "clock_time_get": { [unowned self] a in
                let id = a[0].i32
                if id > 3 { return ok(.inval) }
                if id != 0 { deliverIrqs() }
                store64(Int(a[2].i32), clockNs(id: id))
                return ok()
            },
            "random_get": { [unowned self] a in
                let buffer = bytes(Int(a[0].i32), Int(a[1].i32))
                var generator = SystemRandomNumberGenerator()
                for i in buffer.indices { buffer[i] = generator.next() }
                return ok()
            },
            "fd_write": { [unowned self] a in
                let fd = a[0].i32
                guard fd == 1 || fd == 2 else { return ok(.badf) }
                var total = 0
                for (p, len) in iovecs(Int(a[1].i32), Int(a[2].i32)) where len > 0 {
                    let chunk = UnsafeRawBufferPointer(bytes(p, len))
                    if fd == 1 {
                        console.write(chunk)
                    } else {
                        // Panic text: kept for the exit message.
                        stderrTail = Array((stderrTail + chunk).suffix(4096))
                    }
                    total += len
                }
                store32(Int(a[3].i32), UInt32(total))
                return ok()
            },
            "fd_read": { [unowned self] a in
                let fd = a[0].i32
                var total = 0
                switch fds[fd] {
                case .stdin:
                    let vecs = iovecs(Int(a[1].i32), Int(a[2].i32))
                    lock.withLock {
                        for (p, len) in vecs {
                            let take = min(len, input.count - inputOffset)
                            input.withUnsafeBytes {
                                bytes(p, take).copyMemory(
                                    from: UnsafeRawBufferPointer(rebasing: $0[inputOffset..<inputOffset + take]))
                            }
                            inputOffset += take
                            total += take
                            if take < len { break }
                        }
                        if inputOffset == input.count {
                            input.removeAll(keepingCapacity: true)
                            inputOffset = 0
                        }
                    }
                    if total == 0 && a[2].i32 > 0 { return ok(.again) }
                case .file(let data, var position):
                    for (p, len) in iovecs(Int(a[1].i32), Int(a[2].i32)) {
                        let take = min(len, data.count - position)
                        data.withUnsafeBytes {
                            bytes(p, take).copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[position..<position + take]))
                        }
                        position += take
                        total += take
                        if take < len { break }
                    }
                    fds[fd] = .file(data: data, position: position)
                case nil: return ok(.badf)
                default: return ok(.badf)
                }
                store32(Int(a[3].i32), UInt32(total))
                return ok()
            },
            "fd_close": { [unowned self] a in
                guard case .file = fds[a[0].i32] else { return ok(.badf) }
                fds[a[0].i32] = nil
                return ok()
            },
            "fd_filestat_get": { [unowned self] a in
                guard let f = fds[a[0].i32] else { return ok(.badf) }
                let buf = Int(a[1].i32)
                bytes(buf, 64).initializeMemory(as: UInt8.self, repeating: 0)
                switch f {
                case .file(let data, _):
                    store8(buf + 16, 4)  // regular file
                    store64(buf + 32, UInt64(data.count))
                case .directory: store8(buf + 16, 3)
                default: store8(buf + 16, 2)  // character device
                }
                store64(buf + 24, 1)
                return ok()
            },
            "fd_prestat_get": { [unowned self] a in
                guard case .directory(let name) = fds[a[0].i32] else { return ok(.badf) }
                store32(Int(a[1].i32), 0)
                store32(Int(a[1].i32) + 4, UInt32(name.count))
                return ok()
            },
            "fd_prestat_dir_name": { [unowned self] a in
                guard case .directory(let name) = fds[a[0].i32] else { return ok(.badf) }
                let n = min(Int(a[2].i32), name.count)
                name.withUnsafeBytes { bytes(Int(a[1].i32), n).copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[..<n])) }
                return ok()
            },
            // A read-only "/" holding the initramfs as "initrd".
            "path_open": { [unowned self] a in
                guard let dir = fds[a[0].i32] else { return ok(.badf) }
                guard case .directory = dir else { return ok(.notdir) }
                let oflags = a[4].i32
                if oflags & (1 | 8) != 0 { return ok(.rofs) }  // CREAT | TRUNC
                var name = String(decoding: bytes(Int(a[2].i32), Int(a[3].i32)), as: UTF8.self)
                while name.hasPrefix("/") || name.hasPrefix("./") { name.removeFirst(name.hasPrefix("/") ? 1 : 2) }
                guard name == "initrd", !options.initrd.isEmpty else { return ok(.noent) }
                if oflags & 2 != 0 { return ok(.notdir) }  // DIRECTORY
                var fd: UInt32 = 4
                while fds[fd] != nil { fd += 1 }
                fds[fd] = .file(data: options.initrd, position: 0)
                store32(Int(a[8].i32), fd)
                return ok()
            },
            // Idle: wait for a clock or for console input. Any host event ends
            // the wait early, possibly with no event at all.
            "poll_oneoff": { [unowned self] a in
                let (inp, out, nsubs, nevents) = (Int(a[0].i32), Int(a[1].i32), Int(a[2].i32), Int(a[3].i32))
                if nsubs == 0 { return ok(.inval) }
                var subs: [Subscription] = []
                for i in 0..<nsubs {
                    let b = inp + 48 * i
                    var s = Subscription(userdata: load64(b), tag: load8(b + 8))
                    if s.tag == 0 {
                        s.clock = load32(b + 16)
                        let timeout = load64(b + 24)
                        let absolute = load16(b + 40) & 1 != 0
                        s.deadline = absolute ? timeout : clockNs(id: s.clock) &+ timeout
                    } else {
                        s.fd = load32(b + 16)
                    }
                    subs.append(s)
                }
                var events = readyEvents(subs)
                if events.isEmpty {
                    // The earliest clock deadline, on the monotonic clock.
                    var waitNs = UInt64.max
                    for s in subs where s.tag == 0 {
                        let now = clockNs(id: s.clock)
                        waitNs = min(waitNs, s.deadline > now ? s.deadline - now : 0)
                    }
                    lock.withLock {
                        let deadline = waitNs == .max ? Date.distantFuture : Date(timeIntervalSinceNow: Double(waitNs) / 1e9)
                        while !wakeRequested {
                            if !lock.wait(until: deadline) { break }
                        }
                        wakeRequested = false
                    }
                    deliverIrqs()
                    events = readyEvents(subs)
                }
                writeEvents(events, out: out, nevents: nevents)
                return ok()
            },
            "sched_yield": { [unowned self] _ in
                deliverIrqs()
                return ok()
            },
            // 0 power off, 1 halt, 2 restart, 253 panic.
            "proc_exit": { [unowned self] a in
                let code = Int32(bitPattern: a[0].i32)
                if code == 253 {
                    log("kernel panic: \(String(decoding: stderrTail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))")
                }
                exit(code: code)
            },
        ]
    }
}

struct HostError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

extension Value {
    var i32: UInt32 {
        switch self {
        case .i32(let v): return v
        case .i64(let v): return UInt32(truncatingIfNeeded: v)
        default: return 0
        }
    }
    var i64: UInt64 {
        switch self {
        case .i64(let v): return v
        case .i32(let v): return UInt64(v)
        default: return 0
        }
    }
}
