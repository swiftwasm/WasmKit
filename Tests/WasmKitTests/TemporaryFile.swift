import Foundation
import Testing

/// Passes `body` the path of a temporary file holding `bytes`, and removes the file afterwards.
///
/// When `body` throws, a failed removal is recorded as an issue and `body`'s error is rethrown.
func withTemporaryFile<Result>(
    pathExtension: String,
    containing bytes: [UInt8],
    sourceLocation: SourceLocation = #_sourceLocation,
    _ body: (String) throws -> Result
) throws -> Result {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("wasmkit-\(UUID().uuidString)")
        .appendingPathExtension(pathExtension)
    try Data(bytes).write(to: url)
    let result: Result
    do {
        result = try body(url.path)
    } catch {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let removalError {
            Issue.record(removalError, "removing \(url.lastPathComponent)", sourceLocation: sourceLocation)
        }
        throw error
    }
    try FileManager.default.removeItem(at: url)
    return result
}
