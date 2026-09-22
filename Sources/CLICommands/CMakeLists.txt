add_wasmkit_library(CLICommands
    AOT.swift
    Explore.swift
    Platform.swift
    Run.swift
    WAST.swift
    Wat2wasm.swift
)

target_link_wasmkit_libraries(CLICommands PUBLIC
  WAT WasmKitAOT WasmKitWASI WasmKitWASIThreads WASI WASTRunner)

add_dependencies(
  CLICommands

  ArgumentParser
)

target_link_libraries(CLICommands

  PUBLIC
  ArgumentParser
)
