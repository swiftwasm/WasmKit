//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift open source project
//
// Copyright (c) 2024 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See http://swift.org/LICENSE.txt for license information
// See http://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

#if SWIFT_PLUGIN_SERVER_SUPPORTS_WASM

import Glibc
import SystemPackage
@_spi(WASIPlatform) import WASI
import WasmKit
import WasmKitWASI

typealias DefaultWasmEngine = WasmKitEngine

struct WasmKitEngine: WasmEngine {
  /// The most bytes a plugin may write in answer to one message.
  static let defaultOutputLimit = 1 << 30

  private let engine: Engine
  private let functions: [String: Function]
  private let stdin: WasmStdioBuffer
  private let stdout: WasmStdioBuffer
  private let wasi: WASIBridgeToHost

  init(pluginPath: FilePath) throws {
    try self.init(pluginPath: pluginPath, outputLimit: Self.defaultOutputLimit)
  }

  init(pluginPath: FilePath, outputLimit: Int) throws {
    #if WASMKIT_MAIN
    let module = try parseWasm(filePath: pluginPath.string)
    #else
    // Map the plugin instead of reading it: a module of tens of megabytes is then
    // parsed without being copied. Toolchains replace plugin files rather than
    // rewriting them in place, which is what a mapping needs.
    let module = try parseWasm(bytes: ByteSlice(mappingFileAt: pluginPath.string))
    #endif
    let stdin = WasmStdioBuffer(accessMode: .read)
    let stdout = WasmStdioBuffer(accessMode: .write, writeLimit: outputLimit)
    let wasi = try WASIBridgeToHost(
      fileSystem: .host().withStdio(stdin: stdin, stdout: stdout, stderr: WasmStandardError())
    )
    do {
      var configuration = EngineConfiguration()
      configuration.stackSize = 1 << 20
      #if !WASMKIT_MAIN
      configuration.nativeRegions = true
      #endif
      self.engine = Engine(configuration: configuration)
      let store = Store(engine: engine)
      var moduleImports = Imports()
      wasi.link(to: &moduleImports, store: store)
      #if WASMKIT_MAIN
      let instance = try module.instantiate(store: store, imports: moduleImports)
      #else
      let instance: Instance
      if getenv("WASM_MACRO_ENGINE").map({ String(cString: $0) }) == "aot" {
        let accelerator = try Accelerator(path: requiredEnvironment("WASM_MACRO_AOT_LIBRARY"))
        instance = try module.instantiate(store: store, imports: moduleImports, accelerator: accelerator)
      } else {
        instance = try module.instantiate(store: store, imports: moduleImports)
      }
      #endif
      var functions = [String: Function]()
      for (name, export) in instance.exports {
        guard case let .function(function) = export else { continue }
        functions[name] = function
      }
      self.functions = functions
    } catch {
      try Cleanup.throwAfterRunning(wasi.close, error: error)
    }
    self.stdin = stdin
    self.stdout = stdout
    self.wasi = wasi
  }

  func function(named name: String) throws -> WasmFunction? {
    guard let function = functions[name] else { return nil }
    return { _ = try function.invoke() }
  }

  func writeToPlugin(_ storage: some Sequence<UInt8>) throws {
    self.stdin.append(storage)
  }

  func readFromPlugin(into storage: UnsafeMutableRawBufferPointer) throws -> Int {
    self.stdout.take(into: storage)
  }

  func discardUnreadData() -> Int {
    _ = self.stdin.discardUnread()
    return self.stdout.discardUnread()
  }

  func shutDown() throws {
    try self.wasi.close()
  }
}

#endif // SWIFT_PLUGIN_SERVER_SUPPORTS_WASM
