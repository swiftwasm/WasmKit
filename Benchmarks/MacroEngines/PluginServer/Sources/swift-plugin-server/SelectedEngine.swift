import CJSC
import Glibc
import SystemPackage

/// Picks the Wasm engine for this benchmark build: `aot`, `jsc`, or by default the interpreter.
func makeSelectedWasmPlugin(path: FilePath) throws -> any WasmPlugin {
  switch getenv("WASM_MACRO_ENGINE").map({ String(cString: $0) }) {
  case "jsc": return try JSCPlugin(path: path)
  case "aot", "interpreter", nil: return try DefaultWasmPlugin(path: path)
  case let name?: throw WasmEngineError(message: "unknown WASM_MACRO_ENGINE '\(name)'")
  }
}

func requiredEnvironment(_ name: String) throws -> String {
  guard let value = getenv(name) else { throw WasmEngineError(message: "set \(name)") }
  return String(cString: value)
}

struct JSCPlugin: WasmPlugin {
  private let instance: OpaquePointer

  init(path: FilePath) throws {
    let file = try FileDescriptor.open(path, .readOnly)
    defer { try? file.close() }
    let size = Int(try file.seek(offset: 0, from: .end))
    guard let bytes = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE, file.rawValue, 0), bytes != MAP_FAILED else {
      throw WasmEngineError(message: "could not map \(path)")
    }
    // Compilation threads may keep reading the module, so it stays mapped.
    self.instance = try Self.check { error, count in
      wkjsc_create(try requiredEnvironment("WASM_MACRO_JSC"), Self.script, bytes.assumingMemoryBound(to: UInt8.self), size, error, count)
    }
  }

  func handleMessage(_ json: [UInt8]) throws -> [UInt8] {
    var message = withUnsafeBytes(of: UInt64(json.count).littleEndian) { Array($0) }
    message.append(contentsOf: json)
    return try message.withUnsafeBufferPointer { message in
      var count = 0
      let reply = try Self.check { wkjsc_pump(instance, message.baseAddress!, message.count, &count, $0, $1) }
      let length = count < 8 ? nil : UnsafeRawPointer(reply).loadUnaligned(as: UInt64.self)
      guard length == UInt64(count - 8) else { throw WasmEngineError(message: "Wasm plugin sent invalid response") }
      return Array(UnsafeBufferPointer(start: reply + 8, count: count - 8))
    }
  }

  func shutDown() throws {}

  private static func check<T>(_ body: (UnsafeMutablePointer<CChar>, Int) throws -> T?) throws -> T {
    try withUnsafeTemporaryAllocation(of: CChar.self, capacity: 1024) { error in
      error[0] = 0
      guard let result = try body(error.baseAddress!, error.count) else {
        throw WasmEngineError(message: "JavaScriptCore: \(String(cString: error.baseAddress!))")
      }
      return result
    }
  }

  private static let script = #"""
    (function (bytes) {
      "use strict";
      let memory, input = new Uint8Array(0), offset = 0, written = 0, output = new Uint8Array(1 << 20);
      const view = () => new DataView(memory.buffer);
      const put = (ptr, value) => view().setUint32(ptr, value, true);
      const wasi = {
        args_get: () => 0,
        args_sizes_get(argc, size) { put(argc, 0); put(size, 0); return 0; },
        environ_get: () => 0,
        environ_sizes_get(count, size) { put(count, 0); put(size, 0); return 0; },
        clock_res_get(id, ptr) { if (id > 1) return 28; view().setBigUint64(ptr, 1000000n, true); return 0; },
        clock_time_get(id, _precision, ptr) {
          if (id > 1) return 28;
          view().setBigUint64(ptr, BigInt(Date.now()) * 1000000n, true);
          return 0;
        },
        fd_close: () => 0,
        fd_fdstat_get(fd, ptr) {
          if (fd > 2) return 8;
          new Uint8Array(memory.buffer, ptr, 24).fill(0);
          view().setUint8(ptr, 2);
          view().setBigUint64(ptr + 8, fd === 0 ? 2n : 64n, true);
          return 0;
        },
        fd_prestat_get: () => 8,
        fd_prestat_dir_name: () => 8,
        fd_read(fd, iov, count, result) {
          if (fd !== 0) return 8;
          const start = offset, data = view();
          for (let i = 0; i < count; ++i, iov += 8) {
            const length = Math.min(data.getUint32(iov + 4, true), input.length - offset);
            new Uint8Array(memory.buffer, data.getUint32(iov, true), length).set(input.subarray(offset, offset + length));
            offset += length;
          }
          put(result, offset - start);
          return 0;
        },
        fd_write(fd, iov, count, result) {
          if (fd !== 1 && fd !== 2) return 8;
          const data = view();
          let total = 0;
          for (let i = 0; i < count; ++i, iov += 8) {
            const chunk = new Uint8Array(memory.buffer, data.getUint32(iov, true), data.getUint32(iov + 4, true));
            if (fd === 2) throw new Error("guest stderr: " + String.fromCharCode(...chunk));
            while (written + chunk.length > output.length) {
              const larger = new Uint8Array(output.length * 2);
              larger.set(output);
              output = larger;
            }
            output.set(chunk, written);
            written += chunk.length;
            total += chunk.length;
          }
          put(result, total);
          return 0;
        },
        fd_seek: () => 70,
        proc_exit(code) { throw new Error("guest exited with " + code); },
        random_get(ptr, length) {
          const target = new Uint8Array(memory.buffer, ptr, length);
          for (let i = 0; i < length; ++i) target[i] = Math.random() * 256;
          return 0;
        },
      };
      const module = new WebAssembly.Module(bytes);
      const imports = {};
      for (const { name } of WebAssembly.Module.imports(module))
        imports[name] = wasi[name] ?? (() => { throw new Error("unexpected WASI call: " + name); });
      const { exports } = new WebAssembly.Instance(module, { wasi_snapshot_preview1: imports });
      memory = exports.memory;
      exports._start();
      return function (message) {
        input = new Uint8Array(message);
        offset = written = 0;
        exports.swift_wasm_macro_v1_pump();
        if (offset !== input.length) throw new Error("the plugin did not read its whole message");
        return output.subarray(0, written);
      };
    })
    """#
}
