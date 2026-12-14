#if ComponentModel
    import ComponentLinker
    import ComponentModel
    import Testing
    import WIT
    import WasmTools

    /// `wasm-tools component wit` must accept the `component-type` sections for cross-package `use`.
    @Suite
    struct CrossPackageUseTests {

        private func context(root: String, deps: [String]) throws -> SemanticsContext {
            let resolver = PackageResolver()
            for dep in deps {
                let sf = try SourceFileSyntax.parse(dep, fileName: "dep.wit")
                _ = try resolver.register(packageSources: [sf])
            }
            let rootSF = try SourceFileSyntax.parse(root, fileName: "root.wit")
            let rootPkg = try resolver.register(packageSources: [rootSF])
            return SemanticsContext(rootPackage: rootPkg, packageResolver: resolver)
        }

        private func roundTrip(root: String, deps: [String], world: String) throws -> String {
            let ctx = try context(root: root, deps: deps)
            let wasm = try ComponentTypeSerializer.injectComponentTypeSection(
                coreModule: buildCoreModule(customSections: []),
                context: ctx, worldName: world
            )
            return try componentWit(
                packagePath: "/input.wasm", files: [WasmToolsInputFile(guestPath: "/input.wasm", content: wasm)])
        }

        private func importNames(root: String, deps: [String], world: String) throws -> [String] {
            let bytes = try ComponentTypeSerializer.encodeComponentType(
                context: try context(root: root, deps: deps), worldName: world)
            let module = buildCoreModule(customSections: [(name: "component-type", bytes: bytes)])
            return try ComponentTypeDecoder.decodeComponentTypeWorlds(from: module)[0].importNames
        }

        @Test func bareCrossPackageUse() throws {
            let dep = """
                package q:p;
                interface g { type t = u32; }
                interface f { use g.{t}; h: func() -> t; }
                """
            let root = """
                package r:p;
                world w { import q:p/f; }
                """
            let wit = try roundTrip(root: root, deps: [dep], world: "w")
            #expect(wit.contains("world"))
        }

        @Test func crossPackageWorldUse() throws {
            let dep = """
                package dep:lib;
                interface types { type t = string; }
                """
            let root = """
                package test:pkg;
                world my-world {
                    use dep:lib/types.{t};
                    export f: func() -> t;
                }
                """
            let lines = try worldDeclarationLines(context(root: root, deps: [dep]), world: "my-world")
            #expect(
                lines == [
                    "type instance",
                    "import dep:lib/types instance type 0",
                    "alias export 0 t",
                    "import t type eq 1",
                    "type func() -> 2",
                    "export f func type 3",
                ])
        }

        @Test func fileUseWorldUse() throws {
            let dep = """
                package foo:pkg1;
                interface y { type t = u32; }
                """
            let root = """
                package foo:root;
                use foo:pkg1/y;
                world my-world { use y.{t}; export f: func() -> t; }
                """
            let lines = try worldDeclarationLines(context(root: root, deps: [dep]), world: "my-world")
            #expect(
                lines == [
                    "type instance",
                    "import foo:pkg1/y instance type 0",
                    "alias export 0 t",
                    "import t type eq 1",
                    "type func() -> 2",
                    "export f func type 3",
                ])
        }

        @Test func fileUseWorldImport() throws {
            let dep = """
                package foo:pkg1;
                interface y { type t = u32; }
                """
            let root = """
                package foo:root;
                use foo:pkg1/y;
                world my-world { import y; }
                """
            let lines = try worldDeclarationLines(context(root: root, deps: [dep]), world: "my-world")
            #expect(lines == ["type instance", "import foo:pkg1/y instance type 0"])
        }

        @Test func fileUseSingleImport() throws {
            let dep = """
                package foo:pkg1;
                interface y { type t = u32; }
                """
            let root = """
                package foo:root;
                use foo:pkg1/y;
                world my-world { import y; use y.{t}; export f: func() -> t; }
                """
            let lines = try worldDeclarationLines(context(root: root, deps: [dep]), world: "my-world")
            #expect(
                lines == [
                    "type instance",
                    "import foo:pkg1/y instance type 0",
                    "alias export 0 t",
                    "import t type eq 1",
                    "type func() -> 2",
                    "export f func type 3",
                ])
        }

        @Test func crossPackageResource() throws {
            let dep = """
                package a:p;
                interface x { resource r; }
                """
            let root = """
                package c:p;
                interface z {
                  use a:p/x.{r};
                  make: func() -> r;
                  take: func(v: r);
                }
                world w { import a:p/x; import z; }
                """
            let wit = try roundTrip(root: root, deps: [dep], world: "w")
            #expect(wit.contains("world"))
        }

        @Test func usedResourceInMethod() throws {
            let dep = """
                package a:p;
                interface x { resource r; }
                """
            let root = """
                package c:p;
                interface z {
                  use a:p/x.{r};
                  resource s { grab: func() -> r; }
                }
                world w { import a:p/x; import z; }
                """
            let wit = try roundTrip(root: root, deps: [dep], world: "w")
            #expect(wit.contains("world"))
        }

        @Test func transitivelyUsedResource() throws {
            let depA = """
                package a:p;
                interface x { resource r; }
                """
            let depB = """
                package b:p;
                interface y { use a:p/x.{r}; take: func(v: r); }
                """
            let root = """
                package c:p;
                interface z { use b:p/y.{r}; make: func() -> r; }
                world w { import a:p/x; import b:p/y; import z; }
                """
            let wit = try roundTrip(root: root, deps: [depA, depB], world: "w")
            #expect(wit.contains("world"))
        }

        private let resourceDep = """
            package a:p;
            interface x { resource r; }
            """

        private func compositeRoot(_ ifaceBody: String) -> String {
            """
            package c:p;
            interface z {
              use a:p/x.{r};
            \(ifaceBody)
            }
            world w { import a:p/x; import z; }
            """
        }

        @Test func usedResourceInList() throws {
            let wit = try roundTrip(
                root: compositeRoot("  f: func(items: list<borrow<r>>);"),
                deps: [resourceDep], world: "w")
            #expect(wit.contains("world"))
        }

        @Test func usedResourceInRecord() throws {
            let wit = try roundTrip(
                root: compositeRoot(
                    """
                      record holder { item: own<r> }
                      g: func() -> holder;
                    """),
                deps: [resourceDep], world: "w")
            #expect(wit.contains("world"))
        }

        @Test func usedResourceInVariant() throws {
            let wit = try roundTrip(
                root: compositeRoot(
                    """
                      variant v { present(own<r>), absent }
                      h: func() -> v;
                    """),
                deps: [resourceDep], world: "w")
            #expect(wit.contains("world"))
        }

        @Test func usedResourceInOption() throws {
            let wit = try roundTrip(
                root: compositeRoot("  k: func() -> option<own<r>>;"),
                deps: [resourceDep], world: "w")
            #expect(wit.contains("world"))
        }

        @Test func usedResourceAsRename() throws {
            let root = """
                package c:p;
                interface z {
                  use a:p/x.{r as res};
                  make: func() -> res;
                  consume: func(items: list<borrow<res>>);
                }
                world w { import a:p/x; import z; }
                """
            let wit = try roundTrip(root: root, deps: [resourceDep], world: "w")
            #expect(wit.contains("world"))
        }

        @Test func aliasOfNamedType() throws {
            let depA = """
                package a:p;
                interface x { type t = u32; }
                """
            let depB = """
                package b:p;
                interface y { use a:p/x.{t}; type u = t; }
                """
            let root = """
                package c:p;
                interface z { use b:p/y.{u}; g: func() -> u; }
                world w { import b:p/y; import z; }
                """
            let wit = try roundTrip(root: root, deps: [depA, depB], world: "w")
            #expect(wit.contains("world"))
        }

        @Test func fileLevelForeignUse() throws {
            let root = """
                package foo:root;
                use foo:pkg1/y;
                interface x { use y.{r1}; get: func() -> r1; }
                world w { import x; }
                """
            let deps = ["package foo:pkg1;\ninterface y { record r1 { a: u32 } }"]
            #expect(try roundTrip(root: root, deps: deps, world: "w").contains("world"))
            #expect(try importNames(root: root, deps: deps, world: "w") == ["foo:pkg1/y", "foo:root/x"])
        }

        @Test func fileLevelLocalAlias() throws {
            let root = """
                package foo:bar;
                use x as y;
                interface x { type my-type = u8; }
                interface z { use y.{my-type}; get: func() -> my-type; }
                world w { import z; }
                """
            #expect(try roundTrip(root: root, deps: [], world: "w").contains("world"))
            #expect(try importNames(root: root, deps: [], world: "w") == ["foo:bar/x", "foo:bar/z"])
        }

        @Test func foreignBareUseChain() throws {
            let root = """
                package c:p;
                interface top { use a:p/mid.{t}; g: func() -> t; }
                world w { import top; }
                """
            let deps = ["package a:p;\ninterface base { type t = u32; }\ninterface mid { use base.{t}; f: func() -> t; }"]
            #expect(try roundTrip(root: root, deps: deps, world: "w").contains("world"))
            #expect(try importNames(root: root, deps: deps, world: "w") == ["a:p/base", "a:p/mid", "c:p/top"])
        }

        @Test func ownHandleAlias() throws {
            let root = """
                package t:p;
                interface a { resource r; }
                interface b { use a.{r}; type h = own<r>; }
                interface c { use b.{h}; make: func() -> h; }
                world my-world { import c; }
                """
            #expect(try roundTrip(root: root, deps: [], world: "my-world").contains("world"))
            #expect(try importNames(root: root, deps: [], world: "my-world") == ["t:p/a", "t:p/b", "t:p/c"])
            let payload = try ComponentTypeSerializer.encodeComponentType(
                context: context(root: root, deps: []), worldName: "my-world", producersVersion: "0.244.0")
            #expect(payload == (try referencePayload(root)))
        }

        @Test func resourceAlias() throws {
            let root = """
                package t:p;
                interface a { resource r; }
                interface b { use a.{r}; type r2 = r; }
                interface c { use b.{r2}; make: func() -> r2; }
                world my-world { import c; }
                """
            #expect(try roundTrip(root: root, deps: [], world: "my-world").contains("world"))
            #expect(try importNames(root: root, deps: [], world: "my-world") == ["t:p/a", "t:p/b", "t:p/c"])
            let payload = try ComponentTypeSerializer.encodeComponentType(
                context: context(root: root, deps: []), worldName: "my-world", producersVersion: "0.244.0")
            #expect(payload == (try referencePayload(root)))
        }

        @Test func namedResults() throws {
            let root = """
                package r:p;
                world w { export f: func() -> (a: u32, b: u32); }
                """
            let ctx = try context(root: root, deps: [])
            #expect(throws: ComponentTypeSerializer.Error.self) {
                _ = try ComponentTypeSerializer.encodeComponentType(context: ctx, worldName: "w")
            }
        }

        @Test func trailingGarbageWorld() throws {
            let root = """
                package r:p;
                world w { export f: func() -> u32; }
                """
            let ctx = try context(root: root, deps: [])
            #expect(throws: ComponentTypeSerializer.Error.self) {
                _ = try ComponentTypeSerializer.encodeComponentType(context: ctx, worldName: "w extra")
            }
        }

        @Test func keywordNamedWorld() throws {
            let root = """
                package r:p;
                world %enum { export f: func() -> u32; }
                """
            let ctx = try context(root: root, deps: [])
            #expect(throws: Never.self) {
                _ = try ComponentTypeSerializer.encodeComponentType(context: ctx, worldName: "enum")
            }
        }
    }
#endif
