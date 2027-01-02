#if ComponentModel
    import ComponentLinker
    import Testing
    import WIT

    @Suite struct FeatureGateTests {
        struct GateCase: CustomTestStringConvertible {
            let label: String
            let body: String
            var error: ComponentTypeSerializer.Error?
            var wit: String { "package t:p@1.0.0;\n" + body }
            var testDescription: String { label }
        }

        static let excludedType = "found a reference to a type which is excluded due to its feature not being activated"
        static let excludedInterface =
            "found a reference to a interface which is excluded due to its feature not being activated"
        static let excludedInterfaceOfType = excludedInterface + "; this type is not gated by a feature but its interface is"
        static let excludedWorld = "found a reference to a world which is excluded due to its feature not being activated"

        static let gatedItems: [GateCase] = [
            GateCase(
                label: "interface import",
                body: """
                    interface gated-i { f1: func(); }
                    world my-world { import base: func(); @unstable(feature = f) import gated-i; }
                    """),
            GateCase(
                label: "function export",
                body: "world my-world { import base: func(); @unstable(feature = f) export gated-e: func(); }"),
            GateCase(
                label: "function import",
                body: "world my-world { import base: func(); @unstable(feature = f) import gated-g: func(); }"),
            GateCase(
                label: "interface and import",
                body: """
                    @unstable(feature = f) interface gated-i { f1: func(); }
                    world my-world { import base: func(); @unstable(feature = f) import gated-i; }
                    """),
            GateCase(
                label: "interface use",
                body: """
                    interface types { type gated-u = u32; }
                    interface i { @unstable(feature = f) use types.{gated-u}; base: func(); }
                    world my-world { import i; }
                    """),
            GateCase(
                label: "type alias",
                body: "interface i { @unstable(feature = f) type gated-t = u32; base: func(); }\nworld my-world { import i; }"),
            GateCase(
                label: "record",
                body: """
                    interface i { @unstable(feature = f) record gated-rec { a: u32 } base: func(); }
                    world my-world { import i; }
                    """),
            GateCase(
                label: "resource with gated members",
                body: """
                    interface i {
                        @unstable(feature = f) resource gated-res {
                            @unstable(feature = f) m: func();
                            @unstable(feature = f) constructor();
                        }
                        base: func();
                    }
                    world my-world { import i; }
                    """),
            GateCase(
                label: "resource method",
                body: """
                    interface i { resource r { @unstable(feature = f) gated-m: func(); } base: func(); }
                    world my-world { import i; }
                    """),
            GateCase(
                label: "resource constructor",
                body: """
                    interface i { resource r { @unstable(feature = f) constructor(); } base: func(); }
                    world my-world { import i; }
                    """),
            GateCase(
                label: "resource static",
                body: """
                    interface i { resource r { @unstable(feature = f) gated-s: static func(); } base: func(); }
                    world my-world { import i; }
                    """),
            GateCase(
                label: "interface function",
                body: "interface i { @unstable(feature = f) gated-fn: func(); base: func(); }\nworld my-world { import i; }"),
            GateCase(
                label: "inline interface function",
                body: """
                    world my-world {
                        import base: func();
                        import x: interface { @unstable(feature = f) gated-fn: func(); g: func(); }
                    }
                    """),
            GateCase(
                label: "include",
                body: """
                    world other { import gated-g: func(); }
                    world my-world { import base: func(); @unstable(feature = f) include other; }
                    """),
            GateCase(
                label: "item in included world",
                body: """
                    world other { @unstable(feature = f) import gated-g: func(); import h: func(); }
                    world my-world { import base: func(); include other; }
                    """),
            GateCase(
                label: "interface in included world",
                body: """
                    interface gated-i { f1: func(); }
                    world other { @unstable(feature = f) import gated-i; }
                    world my-world { import base: func(); include other; }
                    """),
            GateCase(
                label: "gated include of gated world",
                body: """
                    @unstable(feature = f) world other { import gated-g: func(); }
                    world my-world { import base: func(); @unstable(feature = f) include other; }
                    """),
            GateCase(
                label: "unstable and deprecated",
                body: """
                    interface i { @unstable(feature = f) @deprecated(version = 1.0.0) gated-fn: func(); base: func(); }
                    world my-world { import i; }
                    """),
            GateCase(
                label: "since",
                body: """
                    interface i { @since(version = 1.0.0) gated-fn: func(); base: func(); }
                    world my-world { import i; }
                    """),
        ]

        static let rejected: [GateCase] = [
            GateCase(
                label: "world",
                body: "@unstable(feature = f) world my-world { import gated-g: func(); }",
                error: .worldExcluded(name: "my-world", package: "t:p@1.0.0")),
            GateCase(
                label: "world use",
                body: """
                    interface types { type gated-u = u32; }
                    world my-world { import base: func(); @unstable(feature = f) use types.{gated-u}; }
                    """,
                error: .invalidWIT(excludedType)),
            GateCase(
                label: "world type",
                body: "world my-world { import base: func(); @unstable(feature = f) type gated-t = u32; }",
                error: .invalidWIT(excludedType)),
            GateCase(
                label: "resource with ungated member",
                body: """
                    interface i { @unstable(feature = f) resource gated-res { m: func(); } base: func(); }
                    world my-world { import i; }
                    """,
                error: .invalidWIT(excludedType)),
            GateCase(
                label: "function using gated type",
                body: """
                    interface i { @unstable(feature = f) type gated-t = u32; user: func(x: gated-t); base: func(); }
                    world my-world { import i; }
                    """,
                error: .invalidWIT(excludedType)),
            GateCase(
                label: "import of gated interface",
                body: """
                    @unstable(feature = f) interface gated-i { f1: func(); }
                    world my-world { import base: func(); import gated-i; }
                    """,
                error: .invalidWIT(excludedInterface)),
            GateCase(
                label: "use of gated type",
                body: """
                    interface types { @unstable(feature = f) type gated-t = u32; base2: func(); }
                    interface i { use types.{gated-t}; base: func(); }
                    world my-world { import i; }
                    """,
                error: .invalidWIT(excludedType)),
            GateCase(
                label: "use from gated interface",
                body: """
                    @unstable(feature = f) interface gated-types { type t = u32; }
                    interface i { use gated-types.{t}; base: func(); }
                    world my-world { import i; }
                    """,
                error: .invalidWIT(excludedInterfaceOfType)),
            GateCase(
                label: "borrow of gated resource",
                body: """
                    interface i {
                        @unstable(feature = f) resource gated-res;
                        user: func(x: borrow<gated-res>);
                        base: func();
                    }
                    world my-world { import i; }
                    """,
                error: .invalidWIT(excludedType)),
            GateCase(
                label: "world function using gated use",
                body: """
                    interface types { type gated-u = u32; }
                    world my-world {
                        import base: func();
                        @unstable(feature = f) use types.{gated-u};
                        import user: func(x: gated-u);
                    }
                    """,
                error: .invalidWIT(excludedType)),
            GateCase(
                label: "export of gated interface",
                body: """
                    @unstable(feature = f) interface gated-i { f1: func(); }
                    world my-world { import base: func(); export gated-i; }
                    """,
                error: .invalidWIT(excludedInterface)),
            GateCase(
                label: "gated use from gated interface",
                body: """
                    @unstable(feature = f) interface gated-types { type t = u32; }
                    interface i { @unstable(feature = f) use gated-types.{t}; base: func(); }
                    world my-world { import i; }
                    """,
                error: .invalidWIT(excludedInterfaceOfType)),
            GateCase(
                label: "world use from gated interface",
                body: """
                    @unstable(feature = f) interface gated-types { type t = u32; }
                    world my-world { import base: func(); use gated-types.{t}; }
                    """,
                error: .invalidWIT(excludedInterfaceOfType)),
            GateCase(
                label: "gated type from gated interface",
                body: """
                    @unstable(feature = f) interface gated-types { @unstable(feature = f) type t = u32; }
                    interface i { use gated-types.{t}; base: func(); }
                    world my-world { import i; }
                    """,
                error: .invalidWIT(excludedType)),
            GateCase(
                label: "world gated type from gated interface",
                body: """
                    @unstable(feature = f) interface gated-types { @unstable(feature = f) type t = u32; }
                    world my-world { import base: func(); use gated-types.{t}; }
                    """,
                error: .invalidWIT(excludedType)),
            GateCase(
                label: "second used type gated",
                body: """
                    @unstable(feature = f) interface gated-types { type t = u32; @unstable(feature = f) type u = u32; }
                    interface i { use gated-types.{t, u}; base: func(); }
                    world my-world { import i; }
                    """,
                error: .invalidWIT(excludedType)),
            GateCase(
                label: "include of gated world",
                body: """
                    @unstable(feature = f) world other { import gated-g: func(); }
                    world my-world { import base: func(); include other; }
                    """,
                error: .invalidWIT(excludedWorld)),
        ]

        private func payload(_ wit: String, _ features: ComponentTypeSerializer.FeatureSet) throws -> [UInt8] {
            try ComponentTypeSerializer.encodeComponentType(
                context: buildContext(wit), worldName: "my-world", features: features, producersVersion: "0.244.0")
        }

        @Test(arguments: gatedItems)
        func gatedItemPayloads(_ gate: GateCase) throws {
            #expect(try payload(gate.wit, .named([])) == referencePayload(gate.wit))
            #expect(try payload(gate.wit, .named(["f"])) == referencePayload(gate.wit, flags: ["--features", "f"]))
        }

        @Test func twoFeatures() throws {
            let wit = """
                package t:p@1.0.0;
                interface i { @unstable(feature = f) gated-f1: func(); @unstable(feature = g) gated-g1: func(); base: func(); }
                world my-world { import i; }
                """
            let modes: [(ComponentTypeSerializer.FeatureSet, [String])] = [
                (.named([]), []),
                (.named(["f"]), ["--features", "f"]),
                (.named(["g"]), ["--features", "g"]),
                (.named(["f", "g"]), ["--features", "f,g"]),
                (.all, ["--all-features"]),
            ]
            for (features, flags) in modes {
                #expect(try payload(wit, features) == referencePayload(wit, flags: flags), "\(flags)")
            }
        }

        @Test(arguments: rejected)
        func excludedReferences(_ gate: GateCase) throws {
            let expected = try #require(gate.error)
            #expect(throws: expected) {
                try payload(gate.wit, .named([]))
            }
            #expect(try payload(gate.wit, .named(["f"])) == referencePayload(gate.wit, flags: ["--features", "f"]))
        }
    }
#endif
