//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift open source project
//
// Copyright (c) 2023 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See http://swift.org/LICENSE.txt for license information
// See http://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

@_spi(PluginMessage) import SwiftCompilerPluginMessageHandling
@_spi(PluginMessage) import SwiftLibraryPluginProvider

@main
enum SwiftPluginServer {
  static func main() throws {
    let libraryHandler = PluginProviderMessageHandler(provider: LibraryPluginProvider.shared)
    #if SWIFT_PLUGIN_SERVER_SUPPORTS_WASM
    let messageHandler = WasmInterceptingMessageHandler(
      base: libraryHandler, makePlugin: makeSelectedWasmPlugin)
    try WasmForwardingMessageListener(messageHandler: messageHandler).main()
    #else
    let listener = CompilerPluginMessageListener(
      connection: try StandardIOMessageConnection(),
      messageHandler: libraryHandler
    )
    try listener.main()
    #endif
  }
}
