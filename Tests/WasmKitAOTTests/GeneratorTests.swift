import Testing
import WAT
import WasmKitAOT

@_spi(AOT) import WasmKit

/// The parts of `wasmkit aot` that do not need the generated Swift to be compiled: which
/// functions it takes, and the stripped module it writes. The generated code itself is exercised
/// by compiling and running it (see `Examples/aot-hello` and the AOT spec test run).
@Suite
struct GeneratorTests {
    static let wat = """
        (module
          (memory 1)
          (func $aot_plain (export "plain") (param i32) (result i32)
            (i32.add (local.get 0) (i32.load (i32.const 0))))
          (func $aot_simd (export "simd") (result i32)
            (i32x4.extract_lane 0 (v128.const i32x4 1 2 3 4)))
          (func $interpreted (export "interpreted") (result i32) (i32.const 7))
        )
        """

    @Test func leavesUnsupportedFunctionsToTheInterpreter() throws {
        let result = try generateAOT(module: wat2wasm(Self.wat), options: AOTOptions(name: "M"))
        #expect(result.compiledFunctions == [0, 2])
        #expect(result.skippedFunctions.map(\.index) == [1])
        #expect(result.skippedFunctions.first?.reason.contains("v128") == true)
    }

    @Test func selectsFunctionsByNamePrefix() throws {
        let bytes = try wat2wasm(Self.wat, options: EncodeOptions(nameSection: true))
        let result = try generateAOT(module: bytes, options: AOTOptions(name: "M", selection: .namePrefix("aot_")))
        #expect(result.compiledFunctions == [0])
        #expect(result.skippedFunctions.map(\.index) == [1])
    }

    @Test func strippedModuleIsPairedWithItsCode() throws {
        let result = try generateAOT(module: wat2wasm(Self.wat), options: AOTOptions(name: "M"))
        let hash = result.strippedModule.withUnsafeBytes { wasmKitAOTModuleHash($0) }
        #expect(result.swiftSource.contains("moduleHash: UInt64 { 0x\(String(hash, radix: 16)) }"))
        // Its placeholder bodies trap, so it refuses to load without the precompiled code.
        #expect(throws: WasmKitError.self) { _ = try parseWasm(bytes: result.strippedModule) }
    }

    @Test func selectsHotFunctionsAndTheirHotCallees() throws {
        let wat = """
            (module
              (func $hot (export "hot") (param i32) (result i32) (call $callee (local.get 0)))
              (func $callee (param i32) (result i32) (i32.add (local.get 0) (i32.const 1)))
              (func $cold (export "cold") (result i32) (i32.const 0)))
            """
        // `$hot` has almost all the time; `$callee` has little of its own, but `$hot` calls it
        // on every call, so it is compiled too; `$cold` is not.
        let profile = try AOTProfile(
            text: """
                wasmkit-aot-profile 1
                f 0 100 900000
                f 1 100000 1000
                f 2 1 0
                e 0 1 100000

                """)
        let result = try generateAOT(module: wat2wasm(wat), options: AOTOptions(name: "M", selection: .profile(profile)))
        #expect(result.compiledFunctions == [0, 1])
    }

    @Test func rejectsMalformedProfiles() {
        #expect(throws: AOTGeneratorError.self) { try AOTProfile(text: "f 0 1 2\n") }
        #expect(throws: AOTGeneratorError.self) { try AOTProfile(text: "wasmkit-aot-profile 1\nf zero 1 2\n") }
    }

    @Test func rejectsInvalidModules() throws {
        let invalid = try wat2wasm("(module (func (result i32) (i64.const 0)))")
        #expect(throws: (any Error).self) { _ = try generateAOT(module: invalid, options: AOTOptions(name: "M")) }
    }
}
