import WasmKit

extension WasmKitError.Message {
    static let missingFunctionTable = Self("main module neither imports nor exports __indirect_function_table")
    static let table64FunctionTable = Self("main module's __indirect_function_table is a table64, which wasm32 side modules cannot import")
    static let missingDylinkSection = Self("module has no dylink.0 section")
    static let missingMalloc = Self("main module does not export malloc")
    static let mallocTypeMismatch = Self("main module's malloc is not (i32) -> i32")
    static let freeTypeMismatch = Self("main module's free is not (i32) -> ()")

    static func unresolvedImports(_ names: [String]) -> Self {
        Self("unresolved imports: \(names.joined(separator: ", "))")
    }

    static func alignmentTooLarge(_ log2Alignment: UInt32) -> Self {
        Self("dylink.0 alignment 2^\(log2Alignment) is too large")
    }

    static func allocationTooLarge(size: UInt32, log2Alignment: UInt32) -> Self {
        Self("cannot allocate \(size) bytes aligned to 2^\(log2Alignment) in a 32-bit memory")
    }

    static func allocationFailed(bytes: UInt32) -> Self {
        Self("main module's malloc returned 0 for \(bytes) bytes")
    }

    static func tableGrowthRefused(by count: UInt64) -> Self {
        Self("function table cannot grow by \(count) elements")
    }

    static func neededLibraries(_ names: [String]) -> Self {
        Self("side module needs shared libraries \(names.joined(separator: ", ")), which DynamicLoader does not load")
    }

    static func threadLocalExport(_ name: String) -> Self {
        Self("side module exports thread-local symbol \(name), which DynamicLoader does not support")
    }

    static func ownDataNotI32(_ name: String) -> Self {
        Self("GOT.mem.\(name) needs an i32 global, but the side module exports a global of another type under that name")
    }

    static func releaseFailed(loadFailure: String, freeFailure: String) -> Self {
        Self("loading the side module failed with \(loadFailure), and the main module's free then failed with \(freeFailure)")
    }
}
