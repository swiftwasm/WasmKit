import Foundation
import Testing
import WASTRunner
import WasmKit

@Suite struct WASTRunnerTests {
    private static let script = """
        (module
          (func (export "answer") (result i32) (i32.const 42))
        )
        (assert_return (invoke "answer") (i32.const 42))
        (assert_return (invoke "answer") (i32.const 7))
        """

    @Test func evaluateTalliesPassingAndFailingAssertions() throws {
        try withScript(Self.script) { script in
            let outcome = try SpectestRunner(configuration: EngineConfiguration())
                .evaluate(test: script, reporter: NullSpectestProgressReporter())

            // The module directive counts as a pass alongside the one passing assertion.
            #expect(outcome.passed == 2)
            #expect(outcome.failed == 1)
            #expect(outcome.failures.count == 1)
            #expect(outcome.failures.first?.reason.contains("result mismatch") == true)
        }
    }

    @Test func runReportsAFailingAssertionAsAnError() throws {
        try withScript(Self.script) { script in
            #expect(throws: (any Error).self) {
                try SpectestRunner(configuration: EngineConfiguration())
                    .run(test: script, reporter: NullSpectestProgressReporter())
            }
        }
    }

    /// A module that fails to parse on line 3, used by the assertion on line 4.
    private static let unparsableModuleScript = """
        (module (func (export "a") (result i32) (i32.const 1)))
        (assert_return (invoke "a") (i32.const 1))
        (module (func (export "b") (result i32) (no.such.instruction)))
        (assert_return (invoke "b") (i32.const 2))
        (module (func (export "c") (result i32) (i32.const 3)))
        (assert_return (invoke "c") (i32.const 3))
        """

    @Test func aDirectiveThatFailsToParseDoesNotEndTheScript() throws {
        try withScript(Self.unparsableModuleScript) { script in
            let outcome = try SpectestRunner(configuration: EngineConfiguration())
                .evaluate(test: script, reporter: NullSpectestProgressReporter())

            #expect(outcome.passed == 4)
            #expect(outcome.failures.map { $0.0.computeLineAndColumn().line } == [3, 4])
        }
    }

    @Test func skippingAModuleSkipsTheDirectivesThatUseIt() throws {
        try withScript(Self.unparsableModuleScript) { script in
            let outcome = try SpectestRunner(configuration: EngineConfiguration())
                .evaluate(test: script, reporter: NullSpectestProgressReporter(), skip: [3: "unsupported"])

            #expect(outcome.passed == 4)
            #expect(outcome.skipped == 2)
            #expect(outcome.failures.isEmpty)
        }
    }

    @Test func skippingADefinitionSkipsItsInstances() throws {
        let script = """
            (module (func (export "a") (result i32) (i32.const 1)))
            (module definition $M (func (export "m") (result i32) (no.such.instruction)))
            (assert_return (invoke "a") (i32.const 1))
            (module instance $I $M)
            (assert_return (invoke $I "m") (i32.const 2))
            """
        try withScript(script) { script in
            let outcome = try SpectestRunner(configuration: EngineConfiguration())
                .evaluate(test: script, reporter: NullSpectestProgressReporter(), skip: [2: "unsupported"])

            // The assertion on line 3 still runs against the module on line 1.
            #expect(outcome.passed == 2)
            #expect(outcome.skipped == 3)
            #expect(outcome.failures.isEmpty)
        }
    }

    @Test func refusesRefHostArgument() throws {
        let script = """
            (module (func (export "f")))
            (invoke "f" (ref.host 1))
            """
        try withScript(script) { script in
            let outcome = try SpectestRunner(configuration: EngineConfiguration())
                .evaluate(test: script, reporter: NullSpectestProgressReporter())
            #expect(outcome.failures.map { $0.reason } == ["ref.host is not supported yet"])
        }
    }

    @Test func hostTable64Refuses32BitImport() throws {
        try withScript(#"(module (table (import "spectest" "table64") 0 funcref))"#) { script in
            let outcome = try SpectestRunner(configuration: EngineConfiguration())
                .evaluate(test: script, reporter: NullSpectestProgressReporter())

            #expect(outcome.failed == 1)
            #expect(outcome.failures.first?.reason.contains("incompatible import type") == true)
        }
    }

    @Test(arguments: [
        (
            "(assert_trap (module (func)) \"not a reason WasmKit reports\")",
            "trap expected: not a reason WasmKit reports"
        ),
        (
            "(assert_unlinkable (module (func)) \"not a reason WasmKit reports\")",
            "link failure expected: not a reason WasmKit reports"
        ),
    ])
    func unmetModuleExpectationFails(script: String, reason: String) throws {
        try withScript(script) { script in
            let outcome = try SpectestRunner(configuration: EngineConfiguration())
                .evaluate(test: script, reporter: NullSpectestProgressReporter())
            #expect(outcome.failed == 1)
            #expect(outcome.failures.first?.reason == reason)
        }
    }

    /// Keeps the script out of `ExtraSuite`, which `SpectestTests` scans and would fail on it.
    private func withScript(_ text: String, _ body: (TestCase) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wast-runner-\(UUID().uuidString).wast")
        try Data(text.utf8).write(to: url)
        do {
            let script = try #require(TestCase.load(include: [], exclude: [], in: [url.path]).first)
            try body(script)
        } catch {
            try FileManager.default.removeItem(at: url)
            throw error
        }
        try FileManager.default.removeItem(at: url)
    }
}
