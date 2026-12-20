import ArgumentParser
import CLICommands

@main
struct CLI: AsyncParsableCommand {
    private static var aotCommands: [any ParsableCommand.Type] {
        #if os(Linux) && !hasFeature(Embedded)
            [AOT.self, AOTMacro.self, BuildAccelerator.self, AcceleratorCoverage.self, ProfileAccelerator.self]
        #else
            []
        #endif
    }

    static let configuration = CommandConfiguration(
        commandName: "wasmkit",
        abstract: "WasmKit WebAssembly Runtime",
        version: "0.5.1",
        subcommands: [
            Explore.self,
            Run.self,
            WAST.self,
            Wat2wasm.self,
            Wasm2wat.self,
        ] + aotCommands
    )
}
