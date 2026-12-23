import Testing
import WAT
import WasmKit
import WasmParser

func instantiateWat(
    _ wat: String, in store: Store, imports: Imports = [:],
    features: WasmFeatureSet = .default
) throws -> Instance {
    try parseWasm(bytes: wat2wasm(wat, features: features), engine: store.engine, features: features)
        .instantiate(store: store, imports: imports)
}

func expectImportTypeMismatch(
    _ wat: String, in store: Store, imports: Imports = [:], features: WasmFeatureSet = .default,
    entity: String, mismatch: String
) throws {
    let error = try #require(throws: WasmKitError.self) {
        try instantiateWat(wat, in: store, imports: imports, features: features)
    }
    #expect(error.description.contains("incompatible import type: \(entity), \(mismatch)"))
}
