import Foundation
import WasmKit

#if canImport(Glibc)
    import Glibc
#elseif canImport(Darwin)
    import Darwin
#endif

/// A kwblk disk (`/dev/wda`, `wdb`, ... in the order given), backed by a file.
struct BlockDisk {
    let path: String
    let readOnly: Bool
    let fd: Int32
    let size: UInt64

    init(path: String, readOnly: Bool) throws {
        let fd = open(path, readOnly ? O_RDONLY : O_RDWR)
        guard fd >= 0 else { throw HostError("cannot open disk \(path): \(String(cString: strerror(errno)))") }
        var st = stat()
        fstat(fd, &st)
        self.path = path
        self.readOnly = readOnly
        self.fd = fd
        // kwblk counts in 512-byte sectors.
        self.size = UInt64(st.st_size) & ~511
    }
}

/// kwblk's host side (unkernel's js/core/block.ts). Every request completes
/// synchronously with `pread`/`pwrite`, so `wasm_driver_block_submit` always
/// returns the status and the asynchronous path (`wasm_driver_block_reap`
/// and the block IRQ) stays idle.
final class BlockHost {
    private let disks: [BlockDisk]
    var raise: () -> Void = {}

    // struct kwblk_req (packed): dev u32 @0, op u32 @4, sector u64 @8, bytes u64 @16,
    // nr_segs u32 @24, status s32 @28, segs[] {addr u64, len u64} @32.
    private enum Op: UInt32 {
        case read = 0
        case write, flush, discard, writeZeroes
    }
    private static let flagReadOnly: UInt32 = 1, flagFlush: UInt32 = 2
    private static let eio: Int32 = 5, erofs: Int32 = 30, enodev: Int32 = 19, eopnotsupp: Int32 = 95

    init(disks: [BlockDisk]) {
        self.disks = disks
    }

    func handlers(host: KernelHost) -> [String: KernelHost.Handler] {
        [
            "wasm_driver_block_info": { [unowned self, unowned host] a in
                let dev = Int(a[0].i32)
                guard dev < disks.count else { return [.i32(UInt32(bitPattern: -Self.enodev))] }
                let d = disks[dev]
                let p = Int(a[1].i64)
                host.store64(p, d.size)
                host.store32(p + 8, d.readOnly ? Self.flagReadOnly : Self.flagFlush)
                host.store32(p + 12, 512)
                return [.i32(0)]
            },
            "wasm_driver_block_submit": { [unowned self, unowned host] a in
                [.i32(UInt32(bitPattern: submit(host: host, request: Int(a[0].i64))))]
            },
            "wasm_driver_block_reap": { _ in [.i64(0)] },
        ]
    }

    private func submit(host: KernelHost, request p: Int) -> Int32 {
        let dev = Int(host.load32(p))
        guard dev < disks.count else { return -Self.enodev }
        let d = disks[dev]
        guard let op = Op(rawValue: host.load32(p + 4)) else { return -Self.eopnotsupp }
        var offset = Int64(host.load64(p + 8) * 512)
        let total = host.load64(p + 16)
        let segments = Int(host.load32(p + 24))
        if op != .flush, UInt64(offset) + total > d.size { return -Self.eio }

        switch op {
        case .read, .write:
            if op == .write, d.readOnly { return -Self.erofs }
            for i in 0..<segments {
                let address = Int(host.load64(p + 32 + 16 * i))
                let length = Int(host.load64(p + 32 + 16 * i + 8))
                let buffer = host.bytes(address, length)
                var done = 0
                while done < length {
                    let n =
                        op == .read
                        ? pread(d.fd, buffer.baseAddress! + done, length - done, off_t(offset) + off_t(done))
                        : pwrite(d.fd, buffer.baseAddress! + done, length - done, off_t(offset) + off_t(done))
                    if n < 0, errno == EINTR { continue }
                    if n < 0 { return -Self.eio }
                    if n == 0 {
                        // Past the end of the file (its size was rounded down): zeros.
                        (buffer.baseAddress! + done).initializeMemory(as: UInt8.self, repeating: 0, count: length - done)
                        break
                    }
                    done += n
                }
                offset += Int64(length)
            }
            return 0
        case .flush:
            return fsync(d.fd) == 0 ? 0 : -Self.eio
        case .discard, .writeZeroes:
            return -Self.eopnotsupp
        }
    }
}
