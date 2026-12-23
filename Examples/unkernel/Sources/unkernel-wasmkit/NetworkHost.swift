import CSlirp
import Foundation

#if canImport(Glibc)
    import Glibc
#elseif canImport(Darwin)
    import Darwin
#endif

/// kwnet's host side: the guest's Ethernet frames go through libslirp, a
/// user-mode network stack that NATs them onto ordinary host sockets.
///
/// The guest sees a 10.0.2.0/24 network: it gets 10.0.2.15 by DHCP, the
/// gateway is 10.0.2.2, and DNS at 10.0.2.3 is forwarded to the host's
/// resolver. No root is needed.
///
/// libslirp is not thread-safe, so every call into it holds `slirpLock`. It
/// runs on two threads: the kernel thread feeds it the guest's frames
/// (`wasm_driver_net_send`), and the network thread polls its sockets and
/// runs its timers. Frames for the guest are queued and handed to the
/// kernel by ``KernelHost`` at its next safe point, with the network IRQ.
final class NetworkHost: @unchecked Sendable {
    struct Forward {
        var hostPort: UInt16
        var guestPort: UInt16
    }

    static let guestAddress = "10.0.2.15"
    let mac: [UInt8] = [0x52, 0x54, 0x00, 0x12, 0x34, 0x56]

    /// Called with each frame for the guest, under `slirpLock`.
    var deliver: ([UInt8]) -> Void = { _ in }
    var log: (String) -> Void = { _ in }

    private let slirpLock = NSLock()
    private var slirp: OpaquePointer!
    private var callbacks = SlirpCb()
    private var pollFds: [pollfd] = []
    private var timers: Set<Timer> = []
    /// Ends the network thread's poll when the guest sent something.
    private var wakePipe: [Int32] = [-1, -1]

    final class Timer: Hashable {
        let callback: SlirpTimerCb
        let opaque: UnsafeMutableRawPointer?
        /// Milliseconds on ``clockNs()`` / 1e6, or nil when not armed.
        var expireMs: Int64?
        init(callback: SlirpTimerCb, opaque: UnsafeMutableRawPointer?) {
            self.callback = callback
            self.opaque = opaque
        }
        static func == (a: Timer, b: Timer) -> Bool { a === b }
        func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
    }

    init(forwards: [Forward]) throws {
        guard pipe(&wakePipe) == 0 else { throw HostError("pipe: \(String(cString: strerror(errno)))") }
        for fd in wakePipe { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }

        callbacks.send_packet = { buf, len, opaque in
            let net = Unmanaged<NetworkHost>.fromOpaque(opaque!).takeUnretainedValue()
            net.deliver(Array(UnsafeRawBufferPointer(start: buf, count: len)))
            return len
        }
        callbacks.guest_error = { msg, opaque in
            let net = Unmanaged<NetworkHost>.fromOpaque(opaque!).takeUnretainedValue()
            net.log("network: guest error: \(String(cString: msg!))")
        }
        callbacks.clock_get_ns = { _ in Int64(NetworkHost.clockNs()) }
        callbacks.timer_new = { cb, cbOpaque, opaque in
            let net = Unmanaged<NetworkHost>.fromOpaque(opaque!).takeUnretainedValue()
            let timer = Timer(callback: cb!, opaque: cbOpaque)
            net.timers.insert(timer)
            return Unmanaged.passUnretained(timer).toOpaque()
        }
        callbacks.timer_free = { timer, opaque in
            let net = Unmanaged<NetworkHost>.fromOpaque(opaque!).takeUnretainedValue()
            net.timers.remove(Unmanaged<Timer>.fromOpaque(timer!).takeUnretainedValue())
        }
        callbacks.timer_mod = { timer, expireMs, opaque in
            Unmanaged<Timer>.fromOpaque(timer!).takeUnretainedValue().expireMs = expireMs
            Unmanaged<NetworkHost>.fromOpaque(opaque!).takeUnretainedValue().kick()
        }
        // Sockets are collected afresh before every poll (slirp_pollfds_fill).
        callbacks.register_poll_fd = { _, _ in }
        callbacks.unregister_poll_fd = { _, _ in }
        callbacks.notify = { opaque in
            Unmanaged<NetworkHost>.fromOpaque(opaque!).takeUnretainedValue().kick()
        }

        var config = SlirpConfig()
        config.version = 4
        config.in_enabled = true
        config.vnetwork.s_addr = inet_addr("10.0.2.0")
        config.vnetmask.s_addr = inet_addr("255.255.255.0")
        config.vhost.s_addr = inet_addr("10.0.2.2")
        config.vdhcp_start.s_addr = inet_addr(Self.guestAddress)
        config.vnameserver.s_addr = inet_addr("10.0.2.3")
        config.in6_enabled = false
        let hostname = strdup("unkernel")
        defer { free(hostname) }
        config.vhostname = UnsafePointer(hostname)
        slirp = slirp_new(&config, &callbacks, Unmanaged.passUnretained(self).toOpaque())
        guard slirp != nil else { throw HostError("slirp_new failed") }

        for f in forwards {
            let loopback = in_addr(s_addr: inet_addr("127.0.0.1"))
            let guest = in_addr(s_addr: inet_addr(Self.guestAddress))
            guard slirp_add_hostfwd(slirp, 0, loopback, Int32(f.hostPort), guest, Int32(f.guestPort)) == 0 else {
                throw HostError("cannot forward host port \(f.hostPort): it may be in use")
            }
        }
    }

    static func clockNs() -> UInt64 {
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return UInt64(ts.tv_sec) * 1_000_000_000 + UInt64(ts.tv_nsec)
    }

    func start() {
        let thread = Thread { [self] in pollLoop() }
        thread.name = "network"
        thread.start()
    }

    /// A frame from the guest (on the kernel thread).
    func send(_ frame: UnsafeRawBufferPointer) {
        var copy = Array(frame)
        Self.completeChecksum(&copy)
        slirpLock.withLock {
            slirp_input(slirp, copy, Int32(copy.count))
        }
        // It may have opened a socket the network thread should poll.
        kick()
    }

    /// Fills in the TCP or UDP checksum of an IPv4 frame.
    ///
    /// kwnet claims checksum offload, so the guest leaves its TCP and UDP
    /// checksums for the device to compute, and libslirp drops packets whose
    /// checksum does not verify. (The IP header checksum Linux always computes.)
    static func completeChecksum(_ f: inout [UInt8]) {
        guard f.count >= 34, f[12] == 0x08, f[13] == 0x00, f[14] >> 4 == 4 else { return }
        let ihl = Int(f[14] & 0x0f) * 4
        let total = Int(f[16]) << 8 | Int(f[17])
        let proto = f[23]
        // A fragment's checksum covers the whole datagram: leave it alone.
        let fragment = (Int(f[20]) << 8 | Int(f[21])) & 0x3fff
        let l4 = 14 + ihl
        let end = 14 + total
        guard fragment == 0, ihl >= 20, end <= f.count, l4 < end else { return }
        let length = end - l4
        let field: Int
        switch proto {
        case 6: field = l4 + 16  // TCP
        case 17: field = l4 + 6  // UDP
        default: return
        }
        guard field + 1 < end else { return }
        f[field] = 0
        f[field + 1] = 0
        var sum: UInt32 = 0
        func add(_ start: Int, _ count: Int) {
            var i = start
            while i + 1 < start + count {
                sum &+= UInt32(f[i]) << 8 | UInt32(f[i + 1])
                i += 2
            }
            if i < start + count { sum &+= UInt32(f[i]) << 8 }
        }
        add(26, 8)  // source and destination addresses
        sum &+= UInt32(proto) &+ UInt32(length)
        add(l4, length)
        while sum > 0xffff { sum = (sum & 0xffff) &+ (sum >> 16) }
        var checksum = ~UInt16(sum)
        if proto == 17 && checksum == 0 { checksum = 0xffff }
        f[field] = UInt8(checksum >> 8)
        f[field + 1] = UInt8(checksum & 0xff)
    }

    private func kick() {
        var byte: UInt8 = 0
        _ = write(wakePipe[1], &byte, 1)
    }

    private func pollLoop() {
        while true {
            var timeout: UInt32 = 1000
            slirpLock.withLock {
                pollFds.removeAll(keepingCapacity: true)
                pollFds.append(pollfd(fd: wakePipe[0], events: Int16(POLLIN), revents: 0))
                slirp_pollfds_fill(
                    slirp, &timeout,
                    { fd, events, opaque in
                        let net = Unmanaged<NetworkHost>.fromOpaque(opaque!).takeUnretainedValue()
                        var e: Int32 = 0
                        if events & Int32(SLIRP_POLL_IN) != 0 { e |= Int32(POLLIN) }
                        if events & Int32(SLIRP_POLL_OUT) != 0 { e |= Int32(POLLOUT) }
                        if events & Int32(SLIRP_POLL_PRI) != 0 { e |= Int32(POLLPRI) }
                        net.pollFds.append(pollfd(fd: fd, events: Int16(e), revents: 0))
                        return Int32(net.pollFds.count - 1)
                    }, Unmanaged.passUnretained(self).toOpaque())
                let nowMs = Int64(Self.clockNs() / 1_000_000)
                for t in timers {
                    if let e = t.expireMs { timeout = min(timeout, UInt32(clamping: max(0, e - nowMs))) }
                }
            }

            let n = poll(&pollFds, nfds_t(pollFds.count), Int32(timeout))
            if pollFds[0].revents != 0 {
                var drain = [UInt8](repeating: 0, count: 256)
                while read(wakePipe[0], &drain, drain.count) > 0 {}
            }

            slirpLock.withLock {
                slirp_pollfds_poll(
                    slirp, n < 0 ? 1 : 0,
                    { idx, opaque in
                        let net = Unmanaged<NetworkHost>.fromOpaque(opaque!).takeUnretainedValue()
                        let r = Int32(net.pollFds[Int(idx)].revents)
                        var e: Int32 = 0
                        if r & Int32(POLLIN) != 0 { e |= Int32(SLIRP_POLL_IN) }
                        if r & Int32(POLLOUT) != 0 { e |= Int32(SLIRP_POLL_OUT) }
                        if r & Int32(POLLPRI) != 0 { e |= Int32(SLIRP_POLL_PRI) }
                        if r & Int32(POLLERR) != 0 { e |= Int32(SLIRP_POLL_ERR) }
                        if r & Int32(POLLHUP) != 0 { e |= Int32(SLIRP_POLL_HUP) }
                        return e
                    }, Unmanaged.passUnretained(self).toOpaque())

                let nowMs = Int64(Self.clockNs() / 1_000_000)
                for t in timers {
                    if let e = t.expireMs, e <= nowMs {
                        t.expireMs = nil
                        t.callback(t.opaque)
                    }
                }
            }
        }
    }
}
