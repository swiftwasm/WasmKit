add_wasmkit_library(WasmKitDynamicLoader
  DynamicLoader.swift
  WasmKitError+DynamicLoader.swift
)

target_link_wasmkit_libraries(WasmKitDynamicLoader PUBLIC
  WasmKit WasmParser)
