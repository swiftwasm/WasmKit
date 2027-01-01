import Foundation
import WasmKit
import WasmParser

/// The function type of each function import, as "module.name". Reads only
/// the sections up to the import section.
func functionImportTypes(_ bytes: [UInt8]) throws -> [String: FunctionType] {
    var parser = WasmParser.Parser(bytes: bytes)
    var types: [FunctionType?] = []
    var result: [String: FunctionType] = [:]
    while let payload = try parser.parseNext() {
        switch payload {
        case .typeSection(let groups):
            for group in groups {
                for sub in group.types {
                    if case .function(let type) = sub.body { types.append(type) } else { types.append(nil) }
                }
            }
        case .importSection(let imports):
            for entry in imports {
                if case .function(let index) = entry.descriptor, Int(index) < types.count, let type = types[Int(index)] {
                    result["\(entry.module).\(entry.name)"] = type
                }
            }
            return result
        default: continue
        }
    }
    return result
}

let usage = """
    usage: unkernel-wasmkit <unkernel.wasm> [options]

    Boots unkernel (Linux compiled to WebAssembly) on WasmKit.

      --distro <image>    a distro image (.erofs) as the read-only root's lower layer (/dev/wda)
      --disk <image>[:ro] another disk (/dev/wdb, ...), read-write unless :ro
      --mem <MiB>         guest memory (default 256)
      --net               user-mode networking (NAT through the host's sockets; DHCP and DNS)
      --forward <h>:<g>   with --net, forward host TCP port 127.0.0.1:h to guest port g
      --append <args>     add to the kernel command line
      --cmdline <args>    replace the bundled kernel command line
      --no-jit            run user code on kwemu's interpreter only
      --verbose           host diagnostics on stderr

    Without --distro the kernel boots its bundled base system (busybox).
    Press Ctrl-] to quit.
    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("unkernel-wasmkit: \(message)\n".utf8))
    exit(255)
}

var arguments = CommandLine.arguments.dropFirst()
var kernelPath: String?
var options = KernelHost.Options()
var distro: String?
var diskSpecs: [String] = []
var append: [String] = []
var cmdlineOverride: String?
var forwards: [NetworkHost.Forward] = []

while let arg = arguments.popFirst() {
    func value() -> String {
        guard let v = arguments.popFirst() else { fail("\(arg) needs a value") }
        return v
    }
    switch arg {
    case "--distro": distro = value()
    case "--disk": diskSpecs.append(value())
    case "--net": options.network = options.network ?? []
    case "--forward":
        let parts = value().split(separator: ":")
        guard parts.count == 2, let h = UInt16(parts[0]), let g = UInt16(parts[1]) else {
            fail("--forward takes HOSTPORT:GUESTPORT")
        }
        forwards.append(NetworkHost.Forward(hostPort: h, guestPort: g))
    case "--mem":
        guard let mib = Int(value()), mib >= 48 else { fail("--mem takes MiB, at least 48") }
        options.memoryMiB = mib
    case "--append": append.append(value())
    case "--cmdline": cmdlineOverride = value()
    case "--no-jit": options.jitCaps = 0
    case "--verbose", "-v": options.verbose = true
    case "--help", "-h":
        print(usage)
        exit(0)
    case _ where arg.hasPrefix("-"): fail("unknown option \(arg)\n\(usage)")
    default:
        if kernelPath != nil { fail("one kernel only\n\(usage)") }
        kernelPath = arg
    }
}
// UNKERNEL_JIT_CAPS: the kw_host_jit_caps answer, for experiments.
if let caps = ProcessInfo.processInfo.environment["UNKERNEL_JIT_CAPS"].flatMap({ UInt32($0) }), options.jitCaps != 0 {
    options.jitCaps = caps
}
guard let kernelPath else { fail("no kernel given\n\(usage)") }
if !forwards.isEmpty {
    guard options.network != nil else { fail("--forward needs --net") }
    options.network = forwards
}

do {
    let parseStart = Date()
    guard let data = FileManager.default.contents(atPath: kernelPath) else { fail("cannot read \(kernelPath)") }
    let bytes = [UInt8](data)
    let module = try parseWasm(bytes: bytes)
    let importTypes = try functionImportTypes(bytes)

    // kernel/tools/bundle.mjs puts the base initramfs and the command line
    // into custom sections of the kernel module.
    func section(_ name: String) -> ArraySlice<UInt8>? {
        module.customSections.first { $0.name == name }?.bytes
    }
    options.initrd = section("unkernel.initrd").map(Array.init) ?? []
    let bundled = section("unkernel.cmdline").map { String(decoding: $0, as: UTF8.self) } ?? ""
    options.cmdline = ([cmdlineOverride ?? bundled] + append).filter { !$0.isEmpty }.joined(separator: " ")

    if let distro { options.disks.append(try BlockDisk(path: distro, readOnly: true)) }
    for spec in diskSpecs {
        let readOnly = spec.hasSuffix(":ro")
        options.disks.append(try BlockDisk(path: readOnly ? String(spec.dropLast(3)) : spec, readOnly: readOnly))
    }

    let host = try KernelHost(options: options)
    if options.verbose {
        host.log("parsed \(kernelPath) in \(Int(Date().timeIntervalSince(parseStart) * 1000)) ms")
        host.log("memory \(options.memoryMiB) MiB, initrd \(options.initrd.count) bytes, cmdline \"\(options.cmdline)\"")
    }
    try host.run(module: module, importTypes: importTypes)
} catch {
    fail("\(error)")
}
