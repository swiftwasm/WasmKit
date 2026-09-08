import ArgumentParser
@_spi(OnlyForCLI) import WasmKit

package struct Explore: ParsableCommand {

    package static let configuration = CommandConfiguration(
        abstract: "Explore the compiled functions of a WebAssembly module",
        discussion: """
            This command will parse a WebAssembly module and dump the compiled functions.
            """,
        // This command is just for debugging purposes, so it should be hidden by default
        shouldDisplay: false
    )

    @Argument
    var path: String

    struct Stdout: TextOutputStream {
        func write(_ string: String) {
            print(string, terminator: "")
        }
    }

    package init() {}

    package func run() throws {
        let module = try parseWasm(filePath: path)
        // Instruction dumping requires token threading model for now
        var configuration = EngineConfiguration(threadingModel: .token)
        // ... but the translator's integer superinstructions are otherwise
        // emitted only under direct threading, and this command exists to show
        // what the default engine compiles a module to, so ask for them anyway.
        configuration.foldsIntegerOperationPairs = true
        configuration.usesAccumulator = true
        // The accumulator forms of the loads and stores exist only for the
        // two-code-slot encoding, which is likewise direct-threading-only.
        configuration.emitsNarrowMemoryAccess = true
        configuration.emitsImmediateOperands = true
        let engine = Engine(configuration: configuration)
        let store = Store(engine: engine)

        var imports: Imports = [:]
        for importEntry in module.imports {
            switch importEntry.descriptor {
            case .function(let typeIndex):
                let type = module.types[Int(typeIndex)]
                imports.define(
                    module: importEntry.module,
                    name: importEntry.name,
                    Function(store: store, type: type) { _, _ in
                        fatalError("unreachable")
                    }
                )
            default:
                fatalError("Import \(importEntry) not supported in explore mode yet")
            }
        }
        let instance = try module.instantiate(store: store, imports: imports)
        var stdout = Stdout()
        try instance.dumpFunctions(to: &stdout, module: module)
    }
}
