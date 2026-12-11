import Testing

@testable import WIT

@Suite
struct RequestEvaluatorTests {
    struct MyRequest<T>: EvaluationRequest {
        let key: Int
        let evaluate: (Evaluator) throws(SemanticsError) -> T

        init(key: Int, evaluate: @escaping (Evaluator) throws(SemanticsError) -> T = { _ in }) {
            self.key = key
            self.evaluate = evaluate
        }

        func evaluate(evaluator: Evaluator) throws(SemanticsError) -> T {
            return try self.evaluate(evaluator)
        }

        static func == (lhs: MyRequest, rhs: MyRequest) -> Bool {
            return lhs.key == rhs.key
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(key)
        }
    }

    @Test func memoization() throws {
        var invoked = 0
        let request = MyRequest(key: 1) { _ in
            invoked += 1
            return invoked
        }
        let evaluator = Evaluator()
        #expect(try evaluator.evaluate(request: request) == 1)
        // Ensure it returns the same value
        #expect(try evaluator.evaluate(request: request) == 1)
        // Ensure the evaluation method is called only once
        #expect(invoked == 1)
    }

    @Test func cycleDetection() throws {
        let evaluator = Evaluator()
        var capturedError: SemanticsError?
        do throws(SemanticsError) {
            try evaluator.evaluate(
                request: MyRequest(
                    key: 1,
                    evaluate: { evaluator throws(SemanticsError) in
                        try evaluator.evaluate(
                            request: MyRequest(
                                key: 2,
                                evaluate: { evaluator throws(SemanticsError) in
                                    try evaluator.evaluate(request: MyRequest(key: 1))  // again request key=1
                                }
                            )
                        )
                    }
                )
            )
            Issue.record("expected a cycle")
        } catch {
            capturedError = error
        }

        guard case .cycle(let activeRequestDescriptions) = try #require(capturedError) else {
            Issue.record("expected a cycle, got \(String(describing: capturedError))")
            return
        }
        #expect(activeRequestDescriptions.count == 3)
    }

    @Test func throwingRequest() throws {
        var invoked = 0
        let failure = SemanticsError.diagnostic(Diagnostic(message: "failed", textRange: nil))
        let request = MyRequest(key: 1) { _ throws(SemanticsError) in
            invoked += 1
            throw failure
        }
        let evaluator = Evaluator()
        #expect(throws: failure) {
            try evaluator.evaluate(request: request)
        }
        #expect(throws: failure) {
            try evaluator.evaluate(request: request)
        }
        // Ensure the evaluation method is called only once even though
        // the request throws error
        #expect(invoked == 1)
    }
}
