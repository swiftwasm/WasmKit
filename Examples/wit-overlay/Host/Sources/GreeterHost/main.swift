import Foundation
import WasmKit
import WasmKitWASI

guard CommandLine.arguments.count == 2 else {
    print("usage: GreeterHost <path/to/Greeter.wasm>")
    exit(1)
}
let modulePath = CommandLine.arguments[1]

let engine = Engine()
let store = Store(engine: engine)
let module = try parseWasm(filePath: modulePath)

// The guest is built against WASI, so it imports WASI functions.
let wasi = try WASIBridgeToHost(args: [modulePath])
var imports = Imports()
wasi.link(to: &imports, store: store)
// Link the imports declared by the world, if any.
Greeter.link(to: &imports, store: store)

// Don't call the reactor's `_initialize`: each generated export runs the
// guest's static constructors on its first call.
let instance = try module.instantiate(store: store, imports: imports)

// `Greeter` is generated from `wit/world.wit` and wraps the instance's exports
// with Swift types.
let greeter = Greeter(instance: instance)

let alice = Greeter.Person(name: "Alice", age: 30)
let bob = Greeter.Person(name: "Bob", age: 42)

print(try greeter.greet(who: alice, mood: .cheerful))
print(try greeter.greet(who: bob, mood: .grumpy))
print("Vowels in \"WebAssembly\":", try greeter.countVowels(text: "WebAssembly"))
if let oldest = try greeter.oldest(people: [alice, bob]) {
    print("Oldest:", oldest.name)
}
