//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift open source project
//
// Copyright (c) 2026 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See http://swift.org/LICENSE.txt for license information
// See http://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

#if SWIFT_PLUGIN_SERVER_SUPPORTS_WASM

import Glibc
@_spi(PluginMessage) import SwiftCompilerPluginMessageHandling

/// Listens to the compiler like `CompilerPluginMessageListener`, but hands a macro expansion
/// request for a Wasm plugin to the plugin as the bytes the compiler sent, and the plugin's
/// answer to the compiler as the bytes the plugin wrote.
///
/// Decoding a request only to encode it again for the guest, and the same for its answer,
/// costs more than everything else the server does per message: the requests carry whole
/// declarations and the build configuration. The server needs two things from a request, its
/// kind and the module of its macro, and `JSONScanner` finds both without building values.
final class WasmForwardingMessageListener<Base: PluginMessageHandler> {
  private let inputFileDescriptor: CInt
  private let outputFileDescriptor: CInt
  private let handler: WasmInterceptingMessageHandler<Base>

  /// Takes over standard input and output the way `StandardIOMessageConnection.init()` does:
  /// the messages use duplicates of both, standard input is closed, and standard output goes
  /// to standard error.
  init(messageHandler: WasmInterceptingMessageHandler<Base>) throws {
    let input = dup(STDIN_FILENO)
    guard input >= 0 else { throw WasmEngineError(message: "dup(stdin) failed: errno \(errno)") }
    guard close(STDIN_FILENO) >= 0 else { throw WasmEngineError(message: "close(stdin) failed: errno \(errno)") }
    let output = dup(STDOUT_FILENO)
    guard output >= 0 else { throw WasmEngineError(message: "dup(stdout) failed: errno \(errno)") }
    guard dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else {
      throw WasmEngineError(message: "dup2(stderr, stdout) failed: errno \(errno)")
    }
    self.inputFileDescriptor = input
    self.outputFileDescriptor = output
    self.handler = messageHandler
  }

  /// Runs until the compiler closes the connection. Like `CompilerPluginMessageListener`,
  /// prints an error and exits when a message can't be read, decoded or written.
  func main() throws {
    while handleNextMessage() {}
    try handler.shutDown()
  }

  private func handleNextMessage() -> Bool {
    do {
      guard let request = try readMessage() else { return false }
      if let response = try handler.forwardExpansionRequest(request) {
        try send(response)
        return true
      }
      let message = try request.withUnsafeBufferPointer { try JSON.decode(HostToPluginMessage.self, from: $0) }
      try send(JSON.encode(handler.handleMessage(message)))
      return true
    } catch {
      var report = "Internal Error: \(error)\n"
      report.withUTF8 { _ = Glibc.write(STDERR_FILENO, $0.baseAddress, $0.count) }
      exit(1)
    }
  }

  /// The next message's JSON, or nil when the connection was closed or an empty message
  /// asked the server to stop.
  private func readMessage() throws -> [UInt8]? {
    var header: UInt64 = 0
    guard try withUnsafeMutableBytes(of: &header, { try read(into: $0) }) else { return nil }
    let count = Int(UInt64(littleEndian: header))
    if count == 0 { return nil }
    return try [UInt8](unsafeUninitializedCapacity: count) { buffer, initializedCount in
      guard try read(into: UnsafeMutableRawBufferPointer(buffer)) else {
        throw WasmEngineError(message: "read(2) reached end-of-file")
      }
      initializedCount = count
    }
  }

  /// Fills `buffer`. Returns false when the input ended before its first byte.
  private func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Bool {
    var offset = 0
    while offset < buffer.count {
      let count = Glibc.read(inputFileDescriptor, buffer.baseAddress! + offset, buffer.count - offset)
      if count < 0 {
        if errno == EINTR { continue }
        throw WasmEngineError(message: "read(_:_:_:) failed: errno \(errno)")
      }
      if count == 0 {
        if offset == 0 { return false }
        throw WasmEngineError(message: "read(2) reached end-of-file")
      }
      offset += count
    }
    return true
  }

  private func send(_ payload: [UInt8]) throws {
    var header = UInt64(payload.count).littleEndian
    try withUnsafeBytes(of: &header) { try write($0) }
    try payload.withUnsafeBytes { try write($0) }
  }

  private func write(_ buffer: UnsafeRawBufferPointer) throws {
    var offset = 0
    while offset < buffer.count {
      let count = Glibc.write(outputFileDescriptor, buffer.baseAddress! + offset, buffer.count - offset)
      if count < 0 {
        if errno == EINTR { continue }
        throw WasmEngineError(message: "write(_:_:_:) failed: errno \(errno)")
      }
      offset += count
    }
  }
}

/// Reads just enough of a JSON text to tell where a plugin message goes, and checks that a
/// text is well-formed JSON, in both cases without building any value.
struct JSONScanner {
  private let bytes: UnsafeBufferPointer<UInt8>
  private var index = 0

  /// Arrays and objects nested deeper than this are rejected instead of being followed.
  private static var depthLimit: Int { 256 }

  private init(_ bytes: UnsafeBufferPointer<UInt8>) {
    self.bytes = bytes
  }

  /// The module of the macro that `request` asks to expand: `<kind>.macro.moduleName`, for
  /// the two kinds of expansion request.
  ///
  /// Nil for every other message, and for a request written in a way this scanner doesn't
  /// follow (escapes in the names it looks at); those take the decoding path.
  static func macroModuleName(ofExpansionRequest request: UnsafeBufferPointer<UInt8>) -> String? {
    var scanner = JSONScanner(request)
    guard scanner.consume(UInt8(ascii: "{")), let kind = scanner.scanPlainString(), scanner.consume(UInt8(ascii: ":")),
      scanner.equals(kind, "expandAttachedMacro") || scanner.equals(kind, "expandFreestandingMacro")
    else { return nil }
    return scanner.scanMember("macro") { scanner in
      scanner.scanMember("moduleName") { scanner in
        scanner.scanPlainString().map { String(decoding: UnsafeBufferPointer(rebasing: scanner.bytes[$0]), as: UTF8.self) }
      }
    }
  }

  /// Whether `response` is one JSON object with a single member whose name is one of the
  /// messages a plugin sends, and nothing else follows it.
  static func isPluginResponse(_ response: UnsafeBufferPointer<UInt8>) -> Bool {
    var scanner = JSONScanner(response)
    guard scanner.consume(UInt8(ascii: "{")), let kind = scanner.scanPlainString(), scanner.consume(UInt8(ascii: ":")) else {
      return false
    }
    let kinds: [StaticString] = [
      "expandMacroResult", "expandFreestandingMacroResult", "expandAttachedMacroResult", "getCapabilityResult",
      "loadPluginLibraryResult",
    ]
    guard kinds.contains(where: { scanner.equals(kind, $0) }), scanner.skipValue(depth: 1), scanner.consume(UInt8(ascii: "}")) else {
      return false
    }
    scanner.skipWhitespace()
    return scanner.index == response.count
  }

  /// With the scanner at an object, scans the value of its first member called `name` with
  /// `body`. Nil when there is none or the object is malformed before it.
  private mutating func scanMember<T>(_ name: StaticString, _ body: (inout JSONScanner) -> T?) -> T? {
    guard consume(UInt8(ascii: "{")) else { return nil }
    repeat {
      guard let key = scanString(), consume(UInt8(ascii: ":")) else { return nil }
      // A name with escapes could spell `name` too: leave such a message to the decoder.
      if key.hasEscapes { return nil }
      if equals(key.contents, name) { return body(&self) }
      guard skipValue(depth: 1) else { return nil }
    } while consume(UInt8(ascii: ","))
    return nil
  }

  private func equals(_ range: Range<Int>, _ string: StaticString) -> Bool {
    guard range.count == string.utf8CodeUnitCount else { return false }
    return memcmp(bytes.baseAddress! + range.lowerBound, string.utf8Start, range.count) == 0
  }

  private mutating func skipWhitespace() {
    while index < bytes.count {
      switch bytes[index] {
      case 0x20, 0x09, 0x0A, 0x0D: index += 1
      default: return
      }
    }
  }

  /// Skips whitespace, then `byte` if it is next.
  private mutating func consume(_ byte: UInt8) -> Bool {
    skipWhitespace()
    guard index < bytes.count, bytes[index] == byte else { return false }
    index += 1
    return true
  }

  /// Scans a string without escapes and returns the range of its contents.
  private mutating func scanPlainString() -> Range<Int>? {
    guard let string = scanString(), !string.hasEscapes else { return nil }
    return string.contents
  }

  /// Scans a string and returns the range between its quotes. Nil when it is malformed.
  private mutating func scanString() -> (contents: Range<Int>, hasEscapes: Bool)? {
    guard consume(UInt8(ascii: "\"")) else { return nil }
    let start = index
    var hasEscapes = false
    while index < bytes.count {
      let byte = bytes[index]
      index += 1
      if byte == UInt8(ascii: "\"") { return (start..<index - 1, hasEscapes) }
      if byte < 0x20 { return nil }
      guard byte == UInt8(ascii: "\\") else { continue }
      hasEscapes = true
      guard index < bytes.count else { return nil }
      let escaped = bytes[index]
      index += 1
      switch escaped {
      case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"), UInt8(ascii: "b"), UInt8(ascii: "f"), UInt8(ascii: "n"),
        UInt8(ascii: "r"), UInt8(ascii: "t"):
        break
      case UInt8(ascii: "u"):
        guard index + 4 <= bytes.count, bytes[index..<index + 4].allSatisfy(Self.isHexDigit) else { return nil }
        index += 4
      default:
        return nil
      }
    }
    return nil
  }

  private static func isHexDigit(_ byte: UInt8) -> Bool {
    byte &- UInt8(ascii: "0") < 10 || (byte | 0x20) &- UInt8(ascii: "a") < 6
  }

  private mutating func skipDigits() -> Bool {
    let start = index
    while index < bytes.count, bytes[index] &- UInt8(ascii: "0") < 10 { index += 1 }
    return index > start
  }

  private mutating func skipNumber() -> Bool {
    if index < bytes.count, bytes[index] == UInt8(ascii: "-") { index += 1 }
    let start = index
    guard skipDigits(), bytes[start] != UInt8(ascii: "0") || index == start + 1 else { return false }
    if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
      index += 1
      guard skipDigits() else { return false }
    }
    if index < bytes.count, bytes[index] | 0x20 == UInt8(ascii: "e") {
      index += 1
      if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") { index += 1 }
      guard skipDigits() else { return false }
    }
    return true
  }

  private mutating func skipLiteral(_ literal: StaticString) -> Bool {
    let count = literal.utf8CodeUnitCount
    guard index + count <= bytes.count, equals(index..<index + count, literal) else { return false }
    index += count
    return true
  }

  /// Skips one value. False when it is malformed or nested too deeply.
  private mutating func skipValue(depth: Int) -> Bool {
    skipWhitespace()
    guard index < bytes.count, depth < Self.depthLimit else { return false }
    switch bytes[index] {
    case UInt8(ascii: "\""):
      return scanString() != nil
    case UInt8(ascii: "{"):
      index += 1
      if consume(UInt8(ascii: "}")) { return true }
      repeat {
        guard scanString() != nil, consume(UInt8(ascii: ":")), skipValue(depth: depth + 1) else { return false }
      } while consume(UInt8(ascii: ","))
      return consume(UInt8(ascii: "}"))
    case UInt8(ascii: "["):
      index += 1
      if consume(UInt8(ascii: "]")) { return true }
      repeat {
        guard skipValue(depth: depth + 1) else { return false }
      } while consume(UInt8(ascii: ","))
      return consume(UInt8(ascii: "]"))
    case UInt8(ascii: "t"): return skipLiteral("true")
    case UInt8(ascii: "f"): return skipLiteral("false")
    case UInt8(ascii: "n"): return skipLiteral("null")
    default: return skipNumber()
    }
  }
}

#endif // SWIFT_PLUGIN_SERVER_SUPPORTS_WASM
