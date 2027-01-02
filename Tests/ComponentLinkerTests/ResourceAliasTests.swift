#if ComponentModel
    import ComponentLinker
    import Testing

    @Suite
    struct ResourceAliasTests {

        private func expectReferenceBytes(_ source: String) throws {
            let ours = try ComponentTypeSerializer.encodeComponentType(
                context: buildContext(source), worldName: "my-world", producersVersion: "0.244.0")
            #expect(ours == (try referencePayload(source)))
        }

        @Test func localResourceAlias() throws {
            try expectReferenceBytes(
                """
                package test:pkg;
                interface i {
                  record r { x: res2 }
                  resource res1 { m: func(a: res2); }
                  resource res2;
                  type t = res1;
                }
                world my-world { import i; }
                """)
        }

        @Test func usedResourceAlias() throws {
            try expectReferenceBytes(
                """
                package test:pkg;
                interface a { resource r; }
                interface b {
                  use a.{r};
                  type r2 = r;
                  f: func(x: r2);
                }
                world my-world { import b; }
                """)
        }

        @Test func aliasOfAlias() throws {
            try expectReferenceBytes(
                """
                package test:pkg;
                interface i {
                  resource r;
                  type t = r;
                  type t2 = t;
                  f: func(x: t2);
                }
                world my-world { import i; }
                """)
        }

        @Test func worldResourceAlias() throws {
            try expectReferenceBytes(
                """
                package test:pkg;
                interface a { resource r; }
                world my-world {
                  use a.{r};
                  type t = r;
                  import f: func(x: t);
                }
                """)
        }

        @Test func aliasValuePositions() throws {
            try expectReferenceBytes(
                """
                package test:pkg;
                interface i {
                  resource r;
                  type t = r;
                  record rec { f: t }
                  f1: func(x: t);
                  f2: func(x: borrow<t>);
                  f3: func(x: own<t>);
                  f4: func(x: rec);
                }
                world my-world { import i; }
                """)
        }

        @Test func useOfResourceAlias() throws {
            try expectReferenceBytes(
                """
                package test:pkg;
                interface a { resource r; }
                interface b {
                  use a.{r};
                  type r2 = r;
                }
                interface c {
                  use b.{r2};
                  f: func(x: r2, y: borrow<r2>);
                }
                world my-world { import c; }
                """)
        }

        @Test func usedAliasChain() throws {
            try expectReferenceBytes(
                """
                package test:pkg;
                interface a { resource r; type t = r; }
                interface b { use a.{t}; type t2 = t; }
                interface c { use b.{t2}; f: func(x: t2); }
                world my-world { import c; }
                """)
        }

        @Test func worldRecordAlias() throws {
            try expectReferenceBytes(
                """
                package test:pkg;
                interface a { record rec { x: u32 } }
                world my-world {
                  use a.{rec};
                  type t = rec;
                  import f: func(x: t);
                }
                """)
        }
    }
#endif
