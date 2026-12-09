#if os(macOS) || os(Linux) || os(FreeBSD)

    import Foundation

    struct TestSupport {
        static func withTemporaryDirectory<Result>(
            _ body: (String) throws -> Result
        ) throws -> Result {
            let tempdir = URL(fileURLWithPath: NSTemporaryDirectory())
            let templatePath = tempdir.appendingPathComponent("WasmKit.XXXXXX")
            var template = [UInt8](templatePath.path.utf8).map({ Int8($0) }) + [Int8(0)]

            if mkdtemp(&template) == nil {
                throw Error(errno: errno)
            }

            let path = String(decoding: template.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            defer { _ = try? FileManager.default.removeItem(atPath: path) }
            return try body(path)
        }

        struct Error: Swift.Error, CustomStringConvertible {
            let description: String

            init(description: String) {
                self.description = description
            }

            init(errno: Int32) {
                self.init(description: String(cString: strerror(errno)))
            }
        }
    }

    struct ExtractResult {
        let witContents: String
        /// SwiftPM does not forward command-plugin stderr; diagnostics come via the output-mapping JSON.
        let diagnostics: String
    }

    /// `xcrun --find swift` honors the TOOLCHAINS env var.
    private func hostSwiftExecutable() throws -> URL {
        if let override = ProcessInfo.processInfo.environment["WASMKIT_TEST_SWIFT"] {
            return URL(fileURLWithPath: override)
        }
        #if os(macOS)
            return URL(fileURLWithPath: try captureStdout("/usr/bin/xcrun", ["--find", "swift"]))
        #else
            return URL(fileURLWithPath: try captureStdout("/usr/bin/env", ["which", "swift"]))
        #endif
    }

    private func captureStdout(_ launchPath: String, _ arguments: [String]) throws -> String {
        // Single-line output: reading after waitUntilExit cannot fill the pipe and deadlock.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw TestSupport.Error(
                description: "\(launchPath) \(arguments.joined(separator: " ")) failed (\(process.terminationStatus))")
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func fixtureURL(_ fixturePackage: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
            .appendingPathComponent(fixturePackage)
    }

    /// Writes output to a log file: a large build log would fill a pipe and deadlock waitUntilExit.
    private func runSwift(_ swift: URL, _ arguments: [String], buildDir: String) throws {
        let logURL = URL(fileURLWithPath: buildDir).appendingPathComponent("swift.log")
        // libdispatch on Linux can use a freed epoll registration after a watched pipe hangs up, which SwiftPM hits
        // when a plugin or child process exits, and dies with SIGSEGV (swiftlang/swift-corelibs-libdispatch#949).
        // Rerunning the same idempotent command is the only workaround available here.
        #if os(Linux)
            let maxAttempts = 3
        #else
            let maxAttempts = 1
        #endif
        for attempt in 1...maxAttempts {
            _ = FileManager.default.createFile(atPath: logURL.path, contents: nil)
            let logHandle = try FileHandle(forWritingTo: logURL)
            defer { try? logHandle.close() }
            let process = Process()
            process.executableURL = swift
            process.arguments = arguments
            process.standardOutput = logHandle
            process.standardError = logHandle
            try process.run()
            process.waitUntilExit()
            if process.terminationStatus == 0 {
                return
            }
            if process.terminationReason == .uncaughtSignal, process.terminationStatus == SIGSEGV, attempt < maxAttempts {
                FileHandle.standardError.write(
                    Data("swift \(arguments.joined(separator: " ")) crashed with SIGSEGV (attempt \(attempt)); retrying\n".utf8))
                continue
            }
            let log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
            throw TestSupport.Error(
                description: "swift \(arguments.joined(separator: " ")) failed (\(process.terminationStatus)):\n\(log)")
        }
    }

    /// One SwiftPM scratch directory for every fixture build in this process, removed when it exits.
    ///
    /// Each `extract-wit` run builds `WITTool` and its dependencies, swift-syntax among them, before it can
    /// extract anything. A scratch directory per test repeated that build once per test, all in parallel,
    /// which starves a CI runner with few cores. SwiftPM locks its scratch directory, so tests that share one
    /// run one after another and reuse the build products.
    private let sharedScratchDirectory: Result<String, TestSupport.Error> = {
        var template =
            [UInt8](
                URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("WasmKit-plugin-tests.XXXXXX").path.utf8
            ).map({ Int8($0) }) + [Int8(0)]
        if mkdtemp(&template) == nil {
            return .failure(TestSupport.Error(errno: errno))
        }
        atexit {
            if case .success(let path) = sharedScratchDirectory {
                _ = try? FileManager.default.removeItem(atPath: path)
            }
        }
        return .success(String(decoding: template.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
    }()

    /// SwiftPM copies downloaded swift-syntax prebuilts into its shared cache without inter-process locking, so
    /// concurrent resolutions on a cold cache race and one fails with "... already exists in file system".
    /// Resolve once up front so the parallel tests only read from the warm cache. A global `let` is initialized
    /// exactly once, and concurrent readers wait for it.
    private let sharedCacheWarmUp: Result<Void, TestSupport.Error> = {
        do {
            let swift = try hostSwiftExecutable()
            let scratch = try sharedScratchDirectory.get()
            try TestSupport.withTemporaryDirectory { logDir in
                try runSwift(
                    swift,
                    ["package", "--package-path", fixtureURL("CrossModulePackage").path, "--scratch-path", scratch, "resolve"],
                    buildDir: logDir)
            }
            return .success(())
        } catch {
            return .failure(TestSupport.Error(description: "warming up the SwiftPM cache failed: \(error)"))
        }
    }()

    func assertSwiftPackage(fixturePackage: String, _ trailingArguments: [String]) throws -> ExtractResult {
        try sharedCacheWarmUp.get()
        let swift = try hostSwiftExecutable()
        let scratch = try sharedScratchDirectory.get()
        return try TestSupport.withTemporaryDirectory { buildDir in
            let outputMappingPath = URL(fileURLWithPath: buildDir).appendingPathComponent("output-mapping.json").path
            let arguments =
                [
                    "package", "--package-path", fixtureURL(fixturePackage).path, "--scratch-path", scratch,
                    "extract-wit", "--output-mapping", outputMappingPath,
                ] + trailingArguments
            try runSwift(swift, arguments, buildDir: buildDir)
            struct Output: Codable {
                let witOutputPath: String
                let swiftOutputPath: String
                let diagnostics: String?
            }
            let jsonOutput = try JSONDecoder().decode(
                Output.self, from: try Data(contentsOf: URL(fileURLWithPath: outputMappingPath)))
            return ExtractResult(
                witContents: try String(contentsOfFile: jsonOutput.witOutputPath, encoding: .utf8),
                diagnostics: jsonOutput.diagnostics ?? "")
        }
    }

    func assertSwiftBuilds(fixturePackage: String) throws {
        try sharedCacheWarmUp.get()
        let swift = try hostSwiftExecutable()
        let scratch = try sharedScratchDirectory.get()
        try TestSupport.withTemporaryDirectory { logDir in
            try runSwift(
                swift, ["build", "--package-path", fixtureURL(fixturePackage).path, "--scratch-path", scratch],
                buildDir: logDir)
        }
    }

#endif
