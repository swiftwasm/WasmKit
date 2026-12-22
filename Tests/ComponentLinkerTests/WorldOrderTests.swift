#if ComponentModel
    import ComponentLinker
    import ComponentModel
    import Testing
    import WIT

    struct WorldOrderCase: Sendable, CustomTestStringConvertible {
        let name: String
        let wit: String
        /// Whether the whole payload must equal the reference, beyond the order of world-level names.
        var comparesBytes = false

        var testDescription: String { name }
    }

    private let fiveInterfaces = """
        interface s { type w = u8; }
        interface e { use s.{w}; fe: func(a: w); }
        interface t { type u = u32; ft: func(); }
        interface t2 { type v = u16; }
        interface a { type at = u32; fa: func(); }
        interface b { use a.{at}; fb: func(x: at); }
        interface k { fk: func(); }
        interface z { fz: func(); }
        """

    private let plainInterfaces = """
        interface a { fa: func(); }
        interface b { fb: func(); }
        interface c { fc: func(); }
        interface d { fd: func(); }
        interface e { fe: func(); }
        interface k { fk: func(); }
        interface m { fm: func(); }
        interface n { fn: func(); }
        world base { import b; import fbase: func(); export d; export gbase: func(); }
        """

    private let chainInterfaces = """
        interface c { type ct = u32; fc: func(); }
        interface a { use c.{ct}; type at = u32; fa: func(a: ct); }
        interface b { use a.{at}; type bt = u32; fb: func(a: at); }
        """

    private let sharedInterfaces = """
        interface a { type at = u32; fa: func(); }
        interface b { use a.{at}; fb: func(x: at); }
        interface h { use a.{at}; fh: func(x: at); }
        """

    private let inlineInterfaces = """
        interface p1 { fp: func(); }
        interface t { type u = u32; ft: func(); }
        interface s { type w = u8; }
        interface e { use s.{w}; fe: func(a: w); }
        interface e1 { fe1: func(); }
        """

    private let usedExports = """
        interface d { type dt = u8; }
        interface e { type t = u32; fe: func(); }
        interface e2 { use d.{dt}; type t2 = u32; fe2: func(a: dt); }
        """

    private let gUsesE = """
        interface e { type t = u32; fe: func(); }
        interface g { use e.{t}; fg: func(x: t); }
        interface a { fa: func(); }
        interface k { fk: func(); }
        interface z { fz: func(); }
        """

    private func world(_ interfaces: String, _ body: String) -> String {
        "package test:pkg;\n\(interfaces)\n\(body)\n"
    }

    let worldOrderCases: [WorldOrderCase] = [
        WorldOrderCase(
            name: "e1",
            wit: world(
                """
                interface a { use b.{t}; fa: func(x: t); }
                interface c { use d.{u}; fc: func(x: u); }
                interface b { type t = u32; }
                interface d { type u = u8; }
                """, "world my-world { import c; import a; }"), comparesBytes: true),
        WorldOrderCase(
            name: "e2",
            wit: world(
                """
                interface a { use c.{tc}; use b.{tb}; fa: func(x: tb, y: tc); }
                interface b { use d.{td}; type tb = td; }
                interface c { use d.{td}; type tc = td; }
                interface d { type td = u32; }
                """, "world my-world { import a; }"), comparesBytes: true),
        WorldOrderCase(
            name: "e3",
            wit: world(
                """
                interface e { use d.{td}; fe: func(x: td); }
                interface d { type td = u32; }
                interface i { fi: func(); }
                interface j { fj: func(); }
                """, "world my-world { import i; export e; import j; }"), comparesBytes: true),
        WorldOrderCase(
            name: "e4",
            wit: world(
                """
                interface a { use b.{t}; fa: func(x: t); }
                interface z { fz: func(); }
                interface b { type t = u32; }
                """, "world my-world { import a; import z; import b; }"), comparesBytes: true),
        WorldOrderCase(
            name: "c8",
            wit: world(
                """
                interface a { use b.{t}; g: func(x: t); }
                interface b { type t = u32; }
                interface c { type u = u8; }
                """, "world my-world { import a; export h: func(); use c.{u}; type w = u32; }"), comparesBytes: true),
        WorldOrderCase(
            name: "e5",
            wit: world(
                """
                interface a { use b.{t}; fa: func(x: t); }
                interface b { type t = u32; }
                interface c { type u = u8; }
                """, "world my-world { import g: func(); use c.{u}; type w = u32; import a; export h: func(); }")),
        WorldOrderCase(
            name: "e6",
            wit: world(
                """
                interface a { type ua = u8; fa: func(); }
                interface c2 { type u2 = u16; }
                interface z { fz: func(); }
                interface e { use d.{td}; fe: func(x: td); }
                interface d { type td = u32; }
                """,
                """
                world my-world {
                    import g: func(); export e; import a; type w = u32; import k: func(); use c2.{u2};
                    export f: func(); import m: func(); type w2 = u8; use a.{ua}; import z; export h: func(x: w, y: u2);
                }
                """)),
        WorldOrderCase(
            name: "e7", wit: world("", "world my-world { type w = u32; import k: func(x: w); }"), comparesBytes: true),
        WorldOrderCase(
            name: "e8",
            wit: world(
                """
                interface x { fx: func(); }
                interface y { use z.{tz}; fy: func(a: tz); }
                interface z { type tz = u32; }
                interface v { fv: func(); }
                """,
                "world my-world { export x; export f1: func(); export y; export f2: func(); export v; export f3: func(); }")),
        WorldOrderCase(
            name: "b1",
            wit: world(
                """
                interface a { use b.{tb}; use c.{tc}; type ta = tb; }
                interface b { use d.{td}; type tb = td; }
                interface c { type tc = u32; }
                interface d { type td = u32; }
                interface z { fz: func(); }
                """, "world my-world { use a.{ta}; import z; }"), comparesBytes: true),
        WorldOrderCase(
            name: "b2",
            wit: world(
                """
                interface e { use d.{td}; use f.{tf}; fe: func(x: td, y: tf); }
                interface d { use c.{tc}; type td = tc; }
                interface c { type tc = u32; }
                interface f { type tf = u8; }
                interface e3 { use g.{tg}; fe3: func(x: tg); }
                interface g { type tg = u8; }
                interface z { fz: func(); }
                """, "world my-world { export e; export e3; import z; }"), comparesBytes: true),
        WorldOrderCase(
            name: "b3",
            wit: world(
                "interface e1 { type t1 = u32; }\ninterface e2 { use e1.{t1}; f: func(x: t1); }",
                "world my-world { export e2; export e1; }"), comparesBytes: true),
        WorldOrderCase(
            name: "b5",
            wit: world(
                """
                interface d { type td = u32; }
                interface e { use d.{td}; fe: func(x: td); }
                interface z { fz: func(); }
                """, "world my-world { export e; import d; import z; }"), comparesBytes: true),
        WorldOrderCase(
            name: "b6",
            wit: world(
                """
                interface a { use b.{tb}; type ta = tb; }
                interface b { type tb = u32; }
                interface e { use a.{ta}; fe: func(x: ta); }
                interface z { fz: func(); }
                """, "world my-world { export e; use a.{ta}; import z; }"), comparesBytes: true),
        WorldOrderCase(
            name: "b7",
            wit: world(
                """
                interface c { type tc = u32; }
                interface e1 { use c.{tc}; type t1 = tc; }
                interface e2 { use e1.{t1}; f: func(x: t1); }
                interface x { fx: func(); }
                interface y { fy: func(); }
                """, "world my-world { export x; export e2; export y; export e1; }"), comparesBytes: true),
        WorldOrderCase(
            name: "b8",
            wit: world(
                """
                interface c { type tc = u32; }
                interface e1 { use c.{tc}; type t1 = tc; }
                interface e2 { use e1.{t1}; use k.{tk}; f: func(x: t1, y: tk); }
                interface k { type tk = u8; }
                interface x { use m.{tm}; fx: func(a: tm); }
                interface m { type tm = u8; }
                """, "world my-world { export x; export e2; export e1; import z: func(); export h: func(); }")),
        WorldOrderCase(
            name: "i1",
            wit: world(
                plainInterfaces,
                "world my-world { include base; import a; import fmy: func(); export c; export gmy: func(); }")),
        WorldOrderCase(
            name: "i2",
            wit: world(
                plainInterfaces,
                """
                world my-world {
                    import a; import fmy: func(); export c; export gmy: func(); include base;
                    import e; import fmy2: func(); export k; export gmy2: func();
                }
                """)),
        WorldOrderCase(
            name: "i4",
            wit: world(
                plainInterfaces,
                """
                world base2 { import m; import fb2: func(); export n; export gb2: func(); }
                world base1 { import e; include base2; import fb1: func(); export k; export gb1: func(); }
                world my-world { import a; import fmy: func(); include base1; export c; export gmy: func(); }
                """)),
        WorldOrderCase(
            name: "i5",
            wit: world(
                """
                interface t { type u = u32; ft: func(); }
                interface t2 { type v = u16; ft2: func(); }
                interface a { fa: func(); }
                world base { use t.{u}; type bt = u8; import fb: func(x: u, y: bt); }
                """,
                "world my-world { include base; use t2.{v}; type mt = u64; import a; import fm: func(x: v, y: mt); }"
            ), comparesBytes: true),
        WorldOrderCase(
            name: "i6a",
            wit: world(plainInterfaces, "world base3 { import b; import a; }\nworld my-world { import a; import c; include base3; }"),
            comparesBytes: true),
        WorldOrderCase(
            name: "i6b",
            wit: world(plainInterfaces, "world base3 { import b; import a; }\nworld my-world { include base3; import c; import a; }"),
            comparesBytes: true),
        WorldOrderCase(
            name: "i7",
            wit: world(
                """
                interface a { fa: func(); }
                interface c { fc: func(); }
                interface p { type pt = u32; fp: func(); }
                interface q { use p.{pt}; fq: func(x: pt); }
                world base { import q; }
                """, "world my-world { import a; include base; import c; }"), comparesBytes: true),
        WorldOrderCase(
            name: "i9",
            wit: world(
                """
                world base {
                    import fb: func(); import ib: interface { h: func(); } export gb: func(); export fb2: func();
                }
                """,
                """
                world my-world {
                    import fm: func(); include base with { fb as zz, gb as yy, ib as xx } import fm2: func(); export gm: func();
                }
                """)),
        WorldOrderCase(
            name: "i10",
            wit: world(
                """
                interface t { type u = u32; ft: func(); }
                interface t2 { type v = u16; ft2: func(); }
                interface a { fa: func(); }
                interface b { fb: func(); }
                interface k { fk: func(); }
                world base { import b; use t.{u}; import k; import fb: func(x: u); }
                """, "world my-world { use t2.{v}; import a; import fm: func(x: v); include base; }"), comparesBytes: true),
        WorldOrderCase(
            name: "i11",
            wit: world(
                fiveInterfaces, "world base { export e; }\nworld my-world { use t2.{v}; import a; include base; import fm: func(x: v); }"),
            comparesBytes: true),
        WorldOrderCase(
            name: "i12",
            wit: world(
                fiveInterfaces,
                """
                world bz { import z; import fz2: func(); }
                world ba { import a; import fa2: func(); }
                world my-world { include bz; include ba; import k; }
                """)),
        WorldOrderCase(
            name: "i13",
            wit: world(fiveInterfaces, "world base { export a; }\nworld my-world { export b; include base; export k; }"),
            comparesBytes: true),
        WorldOrderCase(
            name: "i15",
            wit: world(fiveInterfaces, "world base { import k; import t; }\nworld my-world { use t.{u}; import a; include base; }"),
            comparesBytes: true),
        WorldOrderCase(
            name: "i16",
            wit: world(fiveInterfaces, "world base { import k; use t.{u}; }\nworld my-world { export e; include base; import a; }"),
            comparesBytes: true),
        WorldOrderCase(
            name: "i17",
            wit: world(
                gUsesE, "world bz { import z; import k; }\nworld ba { import a; import z; }\nworld my-world { include bz; include ba; }"),
            comparesBytes: true),
        WorldOrderCase(
            name: "i18",
            wit: world(gUsesE, "world base { import k; import g; }\nworld my-world { export k; export e; include base; }"),
            comparesBytes: true),
        WorldOrderCase(
            name: "n1",
            wit: world(
                "interface p1 { fp: func(); }\ninterface p2 { fq: func(); }",
                """
                world my-world {
                    import f1: func(); import x: interface { fx: func(); } import p1; import x2: interface { fx2: func(); }
                    import f2: func(); export g1: func(); export y: interface { fy: func(); } export p2;
                    export y2: interface { fy2: func(); } export g2: func();
                }
                """)),
        WorldOrderCase(
            name: "n2",
            wit: world(
                inlineInterfaces, "world my-world { import p1; import x: interface { use t.{u}; fx: func(a: u); } import f1: func(); }"),
            comparesBytes: true),
        WorldOrderCase(
            name: "n2b",
            wit: world(inlineInterfaces, "world my-world { import x: interface { use t.{u}; fx: func(a: u); } import p1; import t; }"),
            comparesBytes: true),
        WorldOrderCase(
            name: "n3",
            wit: world(
                inlineInterfaces,
                "world my-world { import p1; export e1; export y: interface { use t.{u}; fy: func(a: u); } export g: func(); }"),
            comparesBytes: true),
        WorldOrderCase(
            name: "n3b",
            wit: world(inlineInterfaces, "world my-world { export y: interface { use t.{u}; fy: func(a: u); } export t; }"),
            comparesBytes: true),
        WorldOrderCase(
            name: "n5",
            wit: world(inlineInterfaces, "world my-world { export e; use t.{u}; import x: interface { fx: func(); } import p1; }"),
            comparesBytes: true),
        WorldOrderCase(
            name: "n6",
            wit: world(inlineInterfaces, "world my-world { export y: interface { use e.{w}; fy: func(a: w); } import p1; }"),
            comparesBytes: true),
        WorldOrderCase(
            name: "w1", wit: world(usedExports, "world my-world { export e; use e.{t}; import f: func(x: t); }"),
            comparesBytes: true),
        WorldOrderCase(
            name: "w3", wit: world(usedExports, "world my-world { export e2; use e2.{t2}; import f: func(x: t2); }"),
            comparesBytes: true),
        WorldOrderCase(
            name: "w4", wit: world(gUsesE, "world my-world { export e; export g; use e.{t}; }"), comparesBytes: true),
        WorldOrderCase(name: "x1", wit: world(chainInterfaces, "world my-world { export b; import a; }"), comparesBytes: true),
        WorldOrderCase(name: "x2", wit: world(chainInterfaces, "world my-world { export a; import b; }"), comparesBytes: true),
        WorldOrderCase(
            name: "x3", wit: world(chainInterfaces, "world my-world { import a; export b; use b.{bt}; import f: func(x: bt); }"),
            comparesBytes: true),
        WorldOrderCase(name: "x4", wit: world(chainInterfaces, "world my-world { import a; export a; }"), comparesBytes: true),
        WorldOrderCase(
            name: "x5", wit: world(chainInterfaces, "world my-world { import a; export a; export b; }"), comparesBytes: true),
        WorldOrderCase(
            name: "x6", wit: world(sharedInterfaces, "world my-world { import a; export a; export b; use a.{at}; }"),
            comparesBytes: true),
        WorldOrderCase(
            name: "x7", wit: world(sharedInterfaces, "world my-world { import a; import h; export a; export b; }"),
            comparesBytes: true),
        WorldOrderCase(
            name: "twoUsesOneSource",
            wit: world(
                """
                interface dep { type d1 = u8; type d2 = u16; }
                interface i { use dep.{d1}; use dep.{d2}; f: func(x: d1, y: d2); }
                """, "world my-world { import i; }"), comparesBytes: true),
    ]

    @Suite struct WorldOrderTests {
        private func worldNames(_ module: [UInt8]) throws -> [String] {
            try #require(ComponentTypeDecoder.decodeComponentTypeWorlds(from: module).first).typeDecl.declarations.compactMap { declaration in
                switch declaration {
                case .importDecl(let imp): return "import \(imp.name)"
                case .instanceDecl(.exportDecl(let exp)): return "export \(exp.name)"
                case .instanceDecl(.alias(let alias)):
                    guard case .export(let instance, let name) = alias.target else { return nil }
                    return "alias \(instance) \(name)"
                default: return nil
                }
            }
        }

        @Test(arguments: worldOrderCases)
        func matchesEmbed(_ testCase: WorldOrderCase) throws {
            let reference = try referenceModule(testCase.wit)
            let context = try buildContext(testCase.wit)
            let ours = try ComponentTypeSerializer.injectComponentTypeSection(
                coreModule: buildCoreModule(customSections: []), context: context, worldName: "my-world")
            #expect(try worldNames(ours) == worldNames(reference))
            if testCase.comparesBytes {
                let payload = try ComponentTypeSerializer.encodeComponentType(
                    context: context, worldName: "my-world", producersVersion: "0.244.0")
                let section = try #require(ComponentTypeDecoder.extractComponentTypeSections(from: reference).first)
                #expect(payload == Array(section.bytes))
            }
        }
    }
#endif
