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
          (tag $e)
          (func $aot_plain (export "plain") (param i32) (result i32)
            (i32.add (local.get 0) (i32.load (i32.const 0))))
          (func $aot_throws (export "throws") (throw $e))
          (func $interpreted (export "interpreted") (result i32) (i32.const 7))
        )
        """

    @Test func leavesUnsupportedFunctionsToTheInterpreter() throws {
        let result = try generateAOT(module: wat2wasm(Self.wat), options: AOTOptions(name: "M"))
        #expect(result.compiledFunctions == [0, 2])
        #expect(result.skippedFunctions.map(\.index) == [1])
        #expect(result.skippedFunctions.first?.reason.contains("exception") == true)
    }

    @Test func selectsFunctionsByNamePrefix() throws {
        let bytes = try wat2wasm(Self.wat, options: EncodeOptions(nameSection: true))
        let result = try generateAOT(module: bytes, options: AOTOptions(name: "M", selection: .namePrefix("aot_")))
        #expect(result.compiledFunctions == [0])
        #expect(result.skippedFunctions.map(\.index) == [1])
    }

    @Test func strippedModuleIsPairedWithItsCode() throws {
        let result = try generateAOT(module: wat2wasm(Self.wat), options: AOTOptions(name: "M"))
        // The stripped module's `wasmkit.aot` section names the code by its identity.
        let identity = try #require(
            result.swiftSource.firstRange(of: "identity: UInt64 { 0x").map { range in
                UInt64(result.swiftSource[range.upperBound...].prefix { $0.isHexDigit }, radix: 16)
            } ?? nil)
        let identityBytes = (0..<8).map { UInt8(truncatingIfNeeded: identity >> (8 * UInt64($0))) }
        #expect(result.strippedModule.firstRange(of: identityBytes) != nil)
        // Its placeholder bodies trap, so it refuses to load without the precompiled code.
        #expect(throws: WasmKitError.self) { _ = try parseWasm(bytes: result.strippedModule) }
    }

    /// A module whose one function loads from an address written the way wasm-ld writes a
    /// relocation, padded to five bytes: `i32.const 1024` as `0x80 0x88 0x80 0x80 0x00`.
    static let paddedAddress: [UInt8] =
        [0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00]
        + [0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f]  // type () -> i32
        + [0x03, 0x02, 0x01, 0x00]  // one function
        + [0x05, 0x03, 0x01, 0x00, 0x01]  // memory 1
        + [0x0a, 0x0d, 0x01, 0x0b, 0x00, 0x41, 0x80, 0x88, 0x80, 0x80, 0x00, 0x28, 0x02, 0x00, 0x0b]

    @Test func readsLinkedAddressesFromTheLinkTable() throws {
        let result = try generateAOT(module: Self.paddedAddress, options: AOTOptions(name: "M", selection: .all))
        #expect(result.swiftSource.contains("UInt32(truncatingIfNeeded: L[0])"))
        #expect(!result.swiftSource.contains("0x400"))
    }

    @Test func fixesDataAddressesOnRequest() throws {
        let result = try generateAOT(
            module: Self.paddedAddress, options: AOTOptions(name: "M", selection: .all, relocatesData: false))
        #expect(!result.swiftSource.contains("L[0]"))
        #expect(result.swiftSource.contains("0x400"))
        #expect(result.swiftSource.contains("relocatesData: Bool { false }"))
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
