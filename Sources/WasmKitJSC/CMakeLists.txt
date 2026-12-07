add_wasmkit_library(WasmKitJSC
  JSCContextGroup.swift
  JSCEngine.swift
  JSCEngine+Values.swift
  JSCError.swift
  JSCInstance.swift
  JSCModule.swift
  JSCTrap.swift)

target_link_wasmkit_libraries(WasmKitJSC PUBLIC WasmTypes)
if(APPLE)
  target_link_libraries(WasmKitJSC PUBLIC "-framework JavaScriptCore")
else()
  message(FATAL_ERROR
    "WASMKIT_ENABLE_JAVASCRIPTCORE is ON but JavaScriptCore is only resolvable on "
    "Apple platforms, so the backend would be silently absent. Configure with "
    "-DWASMKIT_ENABLE_JAVASCRIPTCORE=OFF.")
endif()
