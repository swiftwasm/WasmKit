#!/bin/bash
# Builds everything the benchmarks need into .work/. See README.md.
#   build.sh [sources|server|server-main|plugins|optimize|aot]...   (default: all, in this order)
set -euo pipefail
cd "$(dirname "$0")"; here=$PWD; root=$(cd ../.. && pwd); work=$here/.work; mkdir -p "$work"
PLUGIN_SWIFT=${PLUGIN_SWIFT:-swift}            # Swift 6.2.3 builds the plugins
SERVER_SWIFT=${SERVER_SWIFT:-swift}            # a recent main snapshot builds the server and WasmKit
WASM_SDK=${WASM_SDK:-swift-6.2.3-RELEASE_wasm}
WASM_OPT=${WASM_OPT:-wasm-opt}                 # Binaryen 123
JOBS=${JOBS:-4}
UNMODIFIED=6a7b5285c994a1aeed7c247c7d00f01ea04597a3
OPTIMIZED=c3fe7e60557007e5fab6f9c90f39a036255ecc66
WASMKIT_MAIN_COMMIT=0d09f3ac6d3f2d257b738ea8ab1e1fc7db19a3c5

# checkout <directory> <url> <commit> [<sparse path>]
checkout() {
  [ -d "$1/.git" ] || { git init -q "$1"; git -C "$1" remote add origin "$2"; }
  [ -z "${4:-}" ] || git -C "$1" sparse-checkout set --no-cone "$4"
  git -C "$1" cat-file -e "$3^{commit}" 2>/dev/null || git -C "$1" fetch -q --depth 1 ${4:+--filter=blob:none} origin "$3"
  git -C "$1" checkout -q --detach "$3"
}
sources() {
  checkout "$work/unmodified/swift-syntax" https://github.com/swiftlang/swift-syntax $UNMODIFIED
  checkout "$work/optimized/swift-syntax" https://github.com/kateinoigakukun/swift-syntax $OPTIMIZED
  checkout "$work/server-deps/swift-syntax" https://github.com/swiftlang/swift-syntax 51d9b4a7d007e6e63c95ab1ce9e34c3cced6ffee
  checkout "$work/server-deps/swift-system" https://github.com/apple/swift-system 869129b7bf4ecc57b97d0193ad29690ca2134750
  checkout "$work/main/WasmKit" https://github.com/swiftwasm/WasmKit $WASMKIT_MAIN_COMMIT
  checkout "$work/src/swift-testing" https://github.com/swiftlang/swift-testing 862937a120c520323ad12f956998e471e56392da /Sources/TestingMacros
  checkout "$work/src/swift-mmio" https://github.com/apple/swift-mmio 8fc35562726f9ad90b847704b288729ed60f4e7f /Sources
  checkout "$work/src/swift-foundation" https://github.com/swiftlang/swift-foundation e4c5579d5cfe4cd02947e7f4d793a237ce5c4b3a /Sources/FoundationMacros
  checkout "$work/src/swift" https://github.com/swiftlang/swift cf7481b28905381b1324b401bae51fff711d8ae7 /lib/Macros/Sources/ObservationMacros
  for v in unmodified optimized; do
    p=$work/$v/plugins; rm -rf "$p/Sources"; mkdir -p "$p"
    cp -r Plugins/. "$p/"; ln -sfn "$work/$v/swift-syntax" "$p/swift-syntax"
    cp -r "$work/src/swift-testing/Sources/TestingMacros" "$work/src/swift-mmio/Sources/MMIOMacros" "$work/src/swift-mmio/Sources/MMIOUtilities" \
      "$work/src/swift-foundation/Sources/FoundationMacros" "$p/Sources/"
    cp "$work"/src/swift/lib/Macros/Sources/ObservationMacros/*.swift "$p/Sources/ObservationMacros/"
    find "$p/Sources" -name CMakeLists.txt -delete
  done
  cp -r "$work/src/swift-mmio/Sources/MMIO" "$work/src/swift-mmio/Sources/MMIOVolatile" Client/Sources/
}
swift_build() { swift=$1; shift; nice "$swift" build -c release --build-system native -j "$JOBS" "$@"; }
server() {
  swift_build "$SERVER_SWIFT" --package-path PluginServer --scratch-path "$work/server" --product swift-plugin-server
}
server-main() {
  WASMKIT_MAIN=1 WASMKIT_PATH="$work/main/WasmKit" swift_build "$SERVER_SWIFT" --package-path PluginServer --scratch-path "$work/server-main" --product swift-plugin-server
}
plugins() {
  for v in ${VARIANTS:-unmodified optimized}; do
    swift_build "$PLUGIN_SWIFT" --package-path "$work/$v/plugins" --scratch-path "$work/$v/native"
    swift_build "$PLUGIN_SWIFT" --package-path "$work/$v/plugins" --scratch-path "$work/$v/wasm" --swift-sdk "$WASM_SDK" \
      -Xlinker --stack-first -Xlinker -z -Xlinker stack-size=8388608 -Xlinker --global-base=8388608
  done
}
optimize() {
  mkdir -p "$work/optimized/wasm-opt"
  for p in Testing Foundation Observation MMIO; do
    nice "$WASM_OPT" -O3 --low-memory-unused --enable-bulk-memory --enable-multivalue --enable-mutable-globals --enable-reference-types \
      --enable-sign-ext --enable-nontrapping-float-to-int --strip-debug "$work/optimized/wasm/release/${p}Macros.wasm" -o "$work/optimized/wasm-opt/${p}Macros.wasm"
  done
}
aot() {
  swift_build "$SERVER_SWIFT" --package-path "$root" --scratch-path "$work/cli" --product wasmkit-cli
  o=$work/optimized/wasm-opt
  # MMIOMacros is left out on purpose, to see how a plugin the library was not built from does.
  nice "$work/cli/release/wasmkit-cli" build-accelerator "$o/TestingMacros.wasm" "$o/FoundationMacros.wasm" "$o/ObservationMacros.wasm" \
    -o "$work/aot.so" --engine-include "$root/Sources/_CWasmKit/include" --jobs "$JOBS"
}
[ $# -gt 0 ] || set -- sources server server-main plugins optimize aot
for step; do echo "== $step"; $step; done
