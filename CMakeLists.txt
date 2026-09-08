cmake_minimum_required(VERSION 3.19.6)

list(APPEND CMAKE_MODULE_PATH ${CMAKE_CURRENT_SOURCE_DIR}/cmake/modules)

project(WasmKit LANGUAGES C Swift)

set(SWIFT_VERSION 5)
set(CMAKE_Swift_LANGUAGE_VERSION ${SWIFT_VERSION})

# Enable whole module optimization for Release or RelWithDebInfo builds.
if(POLICY CMP0157)
  set(CMAKE_Swift_COMPILATION_MODE $<IF:$<CONFIG:Release,RelWithDebInfo>,wholemodule,incremental>)
else()
  add_compile_options($<$<AND:$<COMPILE_LANGUAGE:Swift>,$<CONFIG:Release,RelWithDebInfo>>:-wmo>)
endif()

# NOTE: On Linux x86_64, `swift build -c release` via SwiftPM appends
# `-fno-omit-frame-pointer` to both the swift-frontend and clang invocations,
# which adds a push/mov/pop frame-pointer prologue/epilogue to every
# interpreter dispatch handler and costs ~9% on the wasmi-suite geomean
# (see .track/issues/047-x86_64-handler-frame-pointers.md). SwiftPM exposes
# `swift build --omit-frame-pointers` to remove it, which observationally
# maps to passing `-Xcc -fomit-frame-pointer` to the Swift driver/frontend --
# but the same issue found that passing `-Xcc -fomit-frame-pointer` by hand
# (without the SwiftPM-level flag) had NO effect on Linux, so the fix isn't
# simply "add this Clang flag"; it likely depends on SwiftPM's own default
# flag ordering, which this CMake build does not necessarily replicate in
# the first place (CMake's Swift language support does not add
# `-fno-omit-frame-pointer` the way SwiftPM's Linux release build plan does,
# so this CMake build may not even have the problem -- unconfirmed).
# This could not be verified here (this checkout only has a macOS Swift
# toolchain available), so no flag is added below. Before adding one, on a
# Linux x86_64 box: build the WasmKit/CLI targets in Release with CMake,
# disassemble a hot handler (e.g. `wasmkit_tc_i32Add` in
# Sources/_CWasmKit/include/DirectThreadedCode.inc), and check whether
# `push %rbp` / `pop %rbp` appear around the handler body. If they do, the
# fix belongs here, scoped to
# `$<AND:$<COMPILE_LANGUAGE:Swift>,$<CONFIG:Release,RelWithDebInfo>>` and
# `CMAKE_SYSTEM_NAME STREQUAL Linux` (or restricted further to
# `CMAKE_SYSTEM_PROCESSOR STREQUAL x86_64`, since arm64 does not show this
# prologue), applied to the WasmKit and CLI targets. Do not apply this on
# macOS: the platform ABI always keeps the frame pointer there, and this
# has not been observed to be a problem on macOS release builds.

if(CMAKE_VERSION VERSION_LESS 3.21)
  get_property(parent_dir DIRECTORY PROPERTY PARENT_DIRECTORY)
  if(NOT parent_dir)
    set(PROJECT_IS_TOP_LEVEL TRUE)
  endif()
endif()

# The subdirectory into which host libraries will be installed.
set(SWIFT_HOST_LIBRARIES_SUBDIRECTORY "swift/host")

set(CMAKE_ARCHIVE_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/lib")
set(CMAKE_LIBRARY_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/lib/${SWIFT_HOST_LIBRARIES_SUBDIRECTORY}")
set(CMAKE_RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/bin")

set(CMAKE_MACOSX_RPATH YES)

set(BUILD_SHARED_LIBS OFF)

include(AddSwiftHostLibrary)

set(CMAKE_Swift_COMPILER_TARGET ${SWIFT_HOST_TRIPLE})

if("${SWIFT_HOST_MODULE_TRIPLE}" STREQUAL "")
  set(module_triple_command "${CMAKE_Swift_COMPILER}" -print-target-info)
  if(CMAKE_Swift_COMPILER_TARGET)
    list(APPEND module_triple_command -target ${CMAKE_Swift_COMPILER_TARGET})
  endif()
  execute_process(COMMAND ${module_triple_command} OUTPUT_VARIABLE target_info_json)
  string(JSON SWIFT_HOST_MODULE_TRIPLE GET "${target_info_json}" "target" "moduleTriple")
endif()
message(STATUS "Module triple: ${SWIFT_HOST_MODULE_TRIPLE}")

add_compile_definitions(
  $<$<COMPILE_LANGUAGE:Swift>:WASMKIT_BUILD_USING_CMAKE>
)

include(FetchContent)

option(WASMKIT_BUILD_CLI "Build wasmkit-cli" ON)
option(WASMKIT_ENABLE_FILESYSTEM "Enable FileSystem support" ON)

if(WASMKIT_BUILD_CLI)
  set(BUILD_TESTING OFF) # disable ArgumentParser tests
  find_package(ArgumentParser CONFIG)
  if(NOT ArgumentParser_FOUND)
    message("-- Vending ArgumentParser")
    FetchContent_Declare(ArgumentParser
            GIT_REPOSITORY https://github.com/apple/swift-argument-parser
            GIT_TAG 1.6.1
    )
    FetchContent_MakeAvailable(ArgumentParser)
  endif()
endif()

add_subdirectory(Sources)
add_subdirectory(cmake/modules)
