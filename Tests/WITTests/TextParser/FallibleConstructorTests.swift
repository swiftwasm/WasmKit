import Testing
import WIT

@Suite
struct FallibleConstructorTests {

    private func constructorResults(_ source: String) throws -> [String: String] {
        let file = try SourceFileSyntax.parse(source, fileName: "test.wit")
        var results: [String: String] = [:]
        for case .interface(let interface) in file.items {
            for case .typeDef(let typeDef) in interface.items {
                guard case .resource(let resource) = typeDef.body else { continue }
                for case .constructor(let constructor) in resource.functions {
                    results[typeDef.name.text] = describe(constructor.function.results)
                }
            }
        }
        return results
    }

    private func describe(_ results: ResultListSyntax) -> String {
        switch results {
        case .named(let named):
            return "named \(named.count)"
        case .anon(.result(let result)):
            let ok: String
            switch result.ok {
            case .name(let name): ok = name.text
            case .handle(.own(let name)): ok = "own<\(name.text)>"
            default: return "result ok \(String(describing: result.ok))"
            }
            return "result<\(ok), \(result.error.map { "\($0)" } ?? "none")>"
        case .anon(let type):
            return "anon \(type)"
        }
    }

    private func validationMessages(_ source: String) throws -> [String] {
        let file = try SourceFileSyntax.parse(source, fileName: "test.wit")
        let resolver = PackageResolver()
        let unit = try resolver.register(packageSources: [file])
        let context = SemanticsContext(rootPackage: unit, packageResolver: resolver)
        return try context.validate(package: unit).flatMap(\.value).map(\.message)
    }

    @Test func fallibleConstructorAST() throws {
        let results = try constructorResults(
            """
            package test:pkg;
            interface i {
              resource blob {
                constructor(init: list<u8>) -> result<blob, u32>;
              }
              resource blob2 {
                constructor(init: list<u8>) -> result<blob2>;
              }
              resource blob3 {
                constructor() -> result<own<blob3>, u32>;
              }
              resource plain {
                constructor();
              }
            }
            """)
        #expect(
            results == [
                "blob": "result<blob, u32>", "blob2": "result<blob2, none>", "blob3": "result<own<blob3>, u32>",
                "plain": "named 0",
            ])
    }

    @Test(arguments: [
        ("u32", "constructor result must be a `result` type"),
        ("blob", "constructor result must be a `result` type"),
        ("option<blob>", "constructor result must be a `result` type"),
        ("result<other>", "`ok` type of constructor result must be `blob`"),
        ("result<_, u32>", "`ok` type of constructor result must be `blob`"),
        ("result", "`ok` type of constructor result must be `blob`"),
        ("result<own<other>>", "`ok` type of constructor result must be `blob`"),
        ("result<borrow<blob>>", "`ok` type of constructor result must be `blob`"),
    ])
    func rejectedConstructorResults(result: String, message: String) throws {
        let error = try #require(throws: (any Error).self) {
            try SourceFileSyntax.parse(
                """
                package test:pkg;
                interface i {
                  resource other;
                  resource blob {
                    constructor() -> \(result);
                  }
                }
                """, fileName: "test.wit")
        }
        #expect("\(error)" == message)
    }

    @Test func unknownErrorType() throws {
        let messages = try validationMessages(
            """
            package test:pkg;
            interface i {
              resource blob {
                constructor() -> result<blob, nope>;
              }
            }
            """)
        #expect(messages == ["Cannot find type 'nope' in scope"])
    }

    @Test func fallibleConstructorRoundTrip() throws {
        let text = """
            package test:pkg;

            interface i {
              resource blob {
                constructor(init: list<u8>) -> result<blob, u32>;
              }

              resource blob2 {
                constructor(init: list<u8>) -> result<blob2>;
              }

              resource blob3 {
                constructor() -> result<own<blob3>>;
              }
            }

            """
        let file = try SourceFileSyntax.parse(text, fileName: "test.wit")
        #expect(WITFormatter.format(sourceFile: file.syntax) == text)
    }
}
