add_wasmkit_library(WasmKitAOT
  AOTGenerator.swift
  FunctionEmitter.swift
  Selection.swift
)

target_link_wasmkit_libraries(WasmKitAOT PUBLIC
  WasmKit
  WasmParser
  WasmTypes
)
