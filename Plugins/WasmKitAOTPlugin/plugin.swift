import Foundation
import PackagePlugin

/// Compiles the functions of each `.wasm` file in a target ahead of time into Swift.
///
/// For `Foo.wasm` it generates `Foo.swift`, a `PrecompiledCode` type named `Foo`, and bundles
/// `Foo.stripped.wasm` as a resource; load both with `try Foo.module()`. Options go in an
/// optional `Foo.aot.json` next to the module; see `Sources/WasmKitAOTTool/main.swift`.
@main
struct WasmKitAOTPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        guard let target = target as? SourceModuleTarget else { return [] }
        let tool = try context.tool(named: "WasmKitAOTTool")
        let optionFiles = Set(target.sourceFiles(withSuffix: "aot.json").map(\.url))
        return target.sourceFiles(withSuffix: "wasm").map { file in
            let stem = file.url.deletingPathExtension().lastPathComponent
            let directory = context.pluginWorkDirectoryURL.appending(path: stem)
            var arguments = [file.url.path, "--output-dir", directory.path, "--bundle-resource"]
            var inputs = [file.url]
            let options = file.url.deletingPathExtension().appendingPathExtension("aot.json")
            if optionFiles.contains(options) {
                arguments += ["--options", options.path]
                inputs.append(options)
                if let profile = Self.option("profile", in: options) {
                    inputs.append(options.deletingLastPathComponent().appending(path: profile))
                }
            }
            // The type name names the outputs, which a build command has to declare up front.
            let name = (optionFiles.contains(options) ? Self.option("name", in: options) : nil) ?? Self.typeName(from: stem)
            return .buildCommand(
                displayName: "Compiling \(file.url.lastPathComponent) ahead of time",
                executable: tool.url,
                arguments: arguments + ["--name", name],
                inputFiles: inputs,
                outputFiles: [
                    directory.appending(path: "\(name).swift"),
                    directory.appending(path: "\(name).stripped.wasm"),
                ]
            )
        }
    }

    /// A string an options file sets, if any.
    static func option(_ key: String, in url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
            let options = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return options[key] as? String
    }

    /// A Swift type name derived from a file name, as `wasmkit-aot` derives it.
    static func typeName(from fileName: String) -> String {
        let parts = fileName.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        var name = parts.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
        if name.first?.isLetter != true { name = "Module" + name }
        return name
    }
}
