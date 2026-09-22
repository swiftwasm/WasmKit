// This example runs a WASI module whose functions were compiled to Swift at build time.
//
// `WasmKitAOTPlugin` turns `hello.wasm` into the `Hello` type, which holds the compiled functions,
// and bundles the module stripped of their bodies as a resource. `Hello.module()` loads the two
// together; from there on the module is used like any other.

import Foundation
import WasmKit
import WasmKitWASI

@main
struct Example {
    static func main() throws {
        let module = try Hello.module()
        let wasi = try WASIBridgeToHost()
        let exitCode = try wasi.runAndClose { wasi in
            let store = Store(engine: Engine())
            var imports = Imports()
            wasi.link(to: &imports, store: store)
            let instance = try module.instantiate(store: store, imports: imports)
            return try wasi.start(instance)
        }
        exit(Int32(exitCode))
    }
}
