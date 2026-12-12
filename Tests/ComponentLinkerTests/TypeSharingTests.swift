#if ComponentModel
    import ComponentLinker
    import Testing

    @Suite
    struct TypeSharingTests {

        private func expectReferenceBytes(_ source: String) throws {
            let ours = try ComponentTypeSerializer.encodeComponentType(
                context: buildContext(source), worldName: "my-world", producersVersion: "0.244.0")
            #expect(ours == (try referencePayload(source)))
        }

        @Test func funcTypeSharing() throws {
            try expectReferenceBytes(
                """
                package test:pkg;
                interface fa {
                    f1: func(a: u8) -> u8;
                    f2: func(a: u8) -> u8;
                    f3: func(b: u8) -> u8;
                    f4: func();
                    f5: func();
                    f6: func(a: u8);
                    f7: func(a: u8) -> u8;
                }
                world my-world { import fa; }
                """)
        }

        @Test func asyncFuncSharing() throws {
            let ctx = try buildContext(
                """
                package test:pkg;
                interface ndd {
                    f1: async func();
                    f2: func();
                    f3: async func();
                }
                world my-world { import ndd; }
                """)
            #expect(
                try instanceDeclarationLines(ctx, world: "my-world") == [
                    [
                        "type func()",
                        "export f1 func type 0",
                        "type func()",
                        "export f2 func type 1",
                        "export f3 func type 0",
                    ]
                ])
        }

        @Test func nestedCompositeSharing() throws {
            try expectReferenceBytes(
                """
                package test:pkg;
                interface cc {
                    f1: func(a: list<u8>, b: option<u8>, c: result<u8, string>, d: tuple<u8, u8>);
                    f2: func() -> list<u8>;
                    f3: func() -> option<u8>;
                    f4: func() -> result<u8, string>;
                    f5: func() -> tuple<u8, u8>;
                    f8: func(x: list<list<u8>>);
                    f9: func(x: option<list<u8>>) -> list<option<u8>>;
                }
                world my-world { import cc; }
                """)
        }

        @Test func streamFutureSharing() throws {
            try expectReferenceBytes(
                """
                package test:pkg;
                interface sf {
                    f1: func(a: stream<u8>) -> future<list<u8>>;
                    f2: func(b: stream<u8>);
                    f3: func() -> future<list<u8>>;
                    f4: func(c: list<u8>);
                }
                world my-world { import sf; }
                """)
        }

        @Test func postOrderHoisting() throws {
            try expectReferenceBytes(
                """
                package test:pkg;
                interface oe {
                    record rec { a: list<option<u8>>, b: tuple<u16, list<u32>> }
                    g: func(a: list<option<u64>>, b: list<s8>) -> option<list<s16>>;
                    h: func(a: tuple<option<u8>, list<string>>);
                    k: func(a: list<u8>, b: option<u16>) -> tuple<u32, u32>;
                }
                world my-world { import oe; }
                """)
        }

        @Test func resourceMethodOrder() throws {
            try expectReferenceBytes(
                """
                package test:pkg;
                interface hb {
                    resource r {
                        constructor(x: option<list<u8>>);
                        m3: func(x: list<list<u8>>);
                        m1: func();
                        m2: func();
                        m4: func(x: borrow<r>) -> r;
                    }
                }
                world my-world { import hb; }
                """)
        }

        @Test func worldScopeSharing() throws {
            let source = """
                package test:pkg;
                world my-world {
                    import i: interface { g: func(a: list<u8>); }
                    import f1: func(a: list<u8>);
                    import f5: func(a: list<u8>);
                    type t1 = list<u8>;
                    type t2 = list<u8>;
                    export f4: func(x: t1, y: list<u8>);
                    export f6: func(c: option<u8>) -> list<u8>;
                }
                """
            let ctx = try buildContext(source)
            #expect(
                try worldDeclarationLines(ctx, world: "my-world") == [
                    "type instance",
                    "import i instance type 0",
                    "type list u8",
                    "import t1 type eq 1",
                    "type list u8",
                    "import t2 type eq 3",
                    "type list u8",
                    "type func(a: 5)",
                    "import f1 func type 6",
                    "import f5 func type 6",
                    "type func(x: 2, y: 5)",
                    "export f4 func type 7",
                    "type option u8",
                    "type func(c: 8) -> 5",
                    "export f6 func type 9",
                ])
            #expect(
                try instanceDeclarationLines(ctx, world: "my-world") == [
                    ["type list u8", "type func(a: 0)", "export g func type 1"]
                ])
            try expectReferenceBytes(source)
        }
    }
#endif
