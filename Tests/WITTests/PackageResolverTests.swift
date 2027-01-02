import Testing

@testable import WIT

@Suite

struct PackageResolverTests {
    class InMemoryLoader: PackageFileLoader {
        enum Node: ExpressibleByDictionaryLiteral, ExpressibleByStringLiteral {
            case directory(children: [String: Node])
            case file(String)

            init(dictionaryLiteral elements: (String, Node)...) {
                self = .directory(children: Dictionary(uniqueKeysWithValues: elements))
            }
            init(stringLiteral value: String) {
                self = .file(value)
            }
        }

        struct FilePath: CustomStringConvertible {
            let fileName: String
            let node: Node
            var description: String { fileName }
        }

        func convert(_ children: [String: Node]) -> [FilePath] {
            return children.map { key, value in
                return FilePath(fileName: key, node: value)
            }
        }

        func packageFiles(in packageDirectory: FilePath) throws -> [FilePath] {
            switch packageDirectory.node {
            case .directory(let children):
                return convert(children.filter { $0.key.hasSuffix(".wit") })
            case .file: fatalError()
            }
        }

        func contentsOfWITFile(at filePath: FilePath) throws -> String {
            switch filePath.node {
            case .directory: fatalError()
            case .file(let string): return string
            }
        }

        func dependencyDirectories(from packageDirectory: FilePath) throws -> [FilePath] {
            switch packageDirectory.node {
            case .directory(let children):
                switch children["deps"] {
                case .directory(let children): return convert(children)
                default: fatalError()
                }
            case .file: fatalError()
            }
        }
    }

    @Test func loadDependencies() throws {
        let loader = InMemoryLoader()
        let (mainPackage, packageResolver) = try PackageResolver.parse(
            directory: .init(
                fileName: "pkg",
                node: [
                    "apple.wit": """
                    package fruit:apple;

                    interface apple {
                      use fruit:banana/types.{size};
                      use fruit:peach/types.{color};
                      type check1 = size;
                      type check2 = color;
                    }
                    """,
                    "deps": [
                        "banana": [
                            "banana.wit": """
                            package fruit:banana;

                            interface types {
                              type size = u32;
                            }
                            """
                        ],
                        "peach-x": [
                            "peach.wit": """
                            package fruit:peach;

                            interface types {
                              type color = string;
                            }
                            """
                        ],
                    ],
                ]
            ),
            loader: loader
        )
        let context = SemanticsContext(rootPackage: mainPackage, packageResolver: packageResolver)
        let (appleIface, sourceFile) = try context.lookupInterface(name: "apple", contextPackage: mainPackage)
        let declContext = DeclContext(
            kind: .interface(appleIface, sourceFile: sourceFile, context: .package(mainPackage.packageName)),
            packageUnit: mainPackage,
            packageResolver: packageResolver
        )
        do {
            let lookup = TypeNameLookup(context: declContext, name: "check1", evaluator: context.evaluator)
            #expect(try lookup.lookup() == WITType.u32)
        }
        do {
            let lookup = TypeNameLookup(context: declContext, name: "check2", evaluator: context.evaluator)
            #expect(try lookup.lookup() == WITType.string)
        }
    }

    @Test func loadDependenciesWithVersion() throws {
        let loader = InMemoryLoader()
        let (mainPackage, packageResolver) = try PackageResolver.parse(
            directory: .init(
                fileName: "pkg",
                node: [
                    "apple.wit": """
                    package fruit:apple;

                    interface apple {
                      use fruit:banana/types@1.0.0.{size as size-1};
                      use fruit:banana/types@2.0.0.{size as size-2};
                      type check1 = size-1;
                      type check2 = size-2;
                    }
                    """,
                    "deps": [
                        "banana-1.0.0": [
                            "banana.wit": """
                            package fruit:banana@1.0.0;

                            interface types {
                              type size = u32;
                            }
                            """
                        ],
                        "banana-2.0.0": [
                            "banana.wit": """
                            package fruit:banana@2.0.0;

                            interface types {
                              type size = u8;
                            }
                            """
                        ],
                    ],
                ]
            ),
            loader: loader
        )
        let context = SemanticsContext(rootPackage: mainPackage, packageResolver: packageResolver)
        let (appleIface, sourceFile) = try context.lookupInterface(name: "apple", contextPackage: mainPackage)
        let declContext = DeclContext(
            kind: .interface(appleIface, sourceFile: sourceFile, context: .package(mainPackage.packageName)),
            packageUnit: mainPackage,
            packageResolver: packageResolver
        )

        do {
            let lookup = TypeNameLookup(context: declContext, name: "check1", evaluator: context.evaluator)
            #expect(try lookup.lookup() == .u32)
        }
        do {
            let lookup = TypeNameLookup(context: declContext, name: "check2", evaluator: context.evaluator)
            #expect(try lookup.lookup() == .u8)
        }
    }

    @Test(arguments: [
        "@since(version = 2.0.0) interface i {}",
        "@since(version = 2.0.0) world w {}",
        "interface i { @since(version = 2.0.0) f: func(); }",
        "interface i { @since(version = 2.0.0) type t = u32; }",
        "interface i { @since(version = 2.0.0) resource r; }",
        "interface i { resource r { @since(version = 2.0.0) constructor(); } }",
        "interface i { resource r { @since(version = 2.0.0) m: func(); } }",
        "interface i { resource r { @since(version = 2.0.0) s: static func(); } }",
        "interface i { type t = u32; } interface j { @since(version = 2.0.0) use i.{t}; }",
        "interface i {} world w { @since(version = 2.0.0) import i; }",
        "interface i {} world w { @since(version = 2.0.0) export i; }",
        "world w { @since(version = 2.0.0) import f: func(); }",
        "world w { import x: interface { @since(version = 2.0.0) f: func(); } }",
        "interface i { type t = u32; } world w { @since(version = 2.0.0) use i.{t}; }",
        "world w { @since(version = 2.0.0) type t = u32; }",
        "world v {} world w { @since(version = 2.0.0) include v; }",
    ])
    func unreleasedSinceVersion(items: String) throws {
        let source = try SourceFileSyntax.parse("package t:p@1.0.0;\n\(items)", fileName: "p.wit")
        let error = try #require(throws: SemanticsError.self) {
            _ = try PackageResolver().register(packageSources: [source])
        }
        #expect(error.description == "feature gate cannot reference unreleased version 2.0.0 of package [t:p@1.0.0] (current version 1.0.0)")
    }

    @Test(arguments: [
        ("1.0.0", "1.0.0"),
        ("2.0.0", "1.9.9"),
        ("1.0.0", "1.0.0-rc"),
        ("1.0.0-beta", "1.0.0-alpha"),
        ("1.0.0-alpha.10", "1.0.0-alpha.9"),
        ("1.0.0-a", "1.0.0-1"),
        ("1.0.0-a", "1.0.0-B"),
        ("1.0.0+b", "1.0.0+a"),
        ("1.0.0+10", "1.0.0+9"),
        ("1.0.0+a", "1.0.0+1"),
        ("1.0.0+a.b", "1.0.0+a"),
        ("1.0.0+01", "1.0.0+1"),
        ("1.0.0-rc.1+x", "1.0.0-rc.1"),
    ])
    func releasedSinceVersion(packageVersion: String, sinceVersion: String) throws {
        let source = try SourceFileSyntax.parse(
            "package t:p@\(packageVersion);\ninterface i { @since(version = \(sinceVersion)) f: func(); }", fileName: "p.wit")
        _ = try PackageResolver().register(packageSources: [source])
    }

    @Test(arguments: [
        ("1.2.0", "1.10.0"),
        ("1.0.0-rc", "1.0.0"),
        ("1.0.0-alpha", "1.0.0-beta"),
        ("1.0.0-alpha.9", "1.0.0-alpha.10"),
        ("1.0.0-alpha", "1.0.0-alpha.1"),
        ("1.0.0-1", "1.0.0-a"),
        ("1.0.0-rc+z", "1.0.0"),
        ("1.0.0", "1.0.0+b"),
        ("1.0.0+a", "1.0.0+b"),
        ("1.0.0+9", "1.0.0+10"),
        ("1.0.0+1", "1.0.0+a"),
        ("1.0.0+a", "1.0.0+a.b"),
        ("1.0.0+1", "1.0.0+01"),
        ("1.0.0+B", "1.0.0+a"),
    ])
    func unreleasedSinceOrdering(packageVersion: String, sinceVersion: String) throws {
        let source = try SourceFileSyntax.parse(
            "package t:p@\(packageVersion);\ninterface i { @since(version = \(sinceVersion)) f: func(); }", fileName: "p.wit")
        let error = try #require(throws: SemanticsError.self) {
            _ = try PackageResolver().register(packageSources: [source])
        }
        #expect(error.description == "feature gate cannot reference unreleased version \(sinceVersion) of package [t:p@\(packageVersion)] (current version \(packageVersion))")
    }

    @Test func sinceWithoutPackageVersion() throws {
        let error = try #require(throws: SemanticsError.self) {
            _ = try PackageResolver.parse(
                directory: .init(
                    fileName: "pkg",
                    node: ["p.wit": "package t:p;\ninterface i { @since(version = 1.0.0) f: func(); }", "deps": [:]]
                ),
                loader: InMemoryLoader()
            )
        }
        #expect(error.description == "package [t:p] contains a feature gate with a version specifier, so it must have a version")
    }

    @Test func unstableWithoutPackageVersion() throws {
        let source = try SourceFileSyntax.parse(
            "package t:p;\ninterface i { @unstable(feature = f) @deprecated(version = 1.0.0) f: func(); }", fileName: "p.wit")
        _ = try PackageResolver().register(packageSources: [source])
    }
}
