#if ComponentModel
    import Foundation
    import Testing
    import WAT

    struct ComponentTypeScopeTests {
        @Test
        func aliasesAndInlineTypesKeepTheirAssignedOrder() throws {
            let shorthand = """
                (component
                  (type $a u32)
                  (type $b u8)
                  (type (instance
                    (export "f" (func (param "x" (list $a)) (param "y" $b))))))
                """
            let explicit = """
                (component
                  (type $a u32)
                  (type $b u8)
                  (type (instance
                    (alias outer 1 0 (type $local-a))
                    (type $list (list $local-a))
                    (alias outer 1 1 (type $local-b))
                    (type $f (func (param "x" $list) (param "y" $local-b)))
                    (export "f" (func (type $f))))))
                """
            #expect(try wat2wasm(shorthand) == wat2wasm(explicit))
        }

        @Test
        func nestedReferencesUseTheActualScopeDistance() throws {
            let shorthand = """
                (component
                  (type $a u32)
                  (type (component
                    (type $b u8)
                    (type (instance
                      (type (list $a))
                      (type (list $b)))))))
                """
            let explicit = """
                (component
                  (type $a u32)
                  (type (component
                    (type $b u8)
                    (type (instance
                      (alias outer 2 0 (type $local-a))
                      (type (list $local-a))
                      (alias outer 1 0 (type $local-b))
                      (type (list $local-b)))))))
                """
            #expect(try wat2wasm(shorthand) == wat2wasm(explicit))
        }

        @Test
        func namedOuterAliasUsesTheSelectedScopeDespiteShadowing() throws {
            let template = """
                (component $root
                  (type u32)
                  (type $t u8)
                  (component $child
                    (type $t s32)
                    (type (instance
                      (alias outer TARGET (type $local))
                      (type (list $local))))))
                """
            let named = template.replacingOccurrences(of: "TARGET", with: "$root $t")
            let numeric = template.replacingOccurrences(of: "TARGET", with: "2 1")
            #expect(try wat2wasm(named) == wat2wasm(numeric))
        }

        @Test
        func namedOuterAliasCannotReachACompletedSiblingType() {
            let text = """
                (component
                  (type $closed (instance (type $t u32)))
                  (type (instance (alias outer $closed $t (type)))))
                """
            #expect(throws: WatParserError.self) { try wat2wasm(text) }
        }

        @Test
        func moduleTypeNamesCountTypesAndAliasesButNotImports() throws {
            let named = """
                (component
                  (core type $outer (func))
                  (core type (module
                    (import "m" "a" (func (param i32)))
                    (alias outer 1 $outer (type $alias))
                    (type $t (func (result i32)))
                    (export "a" (func (type $alias)))
                    (export "b" (func (type $t))))))
                """
            let numeric =
                named
                .replacingOccurrences(of: "(func (type $alias))", with: "(func (type 1))")
                .replacingOccurrences(of: "(func (type $t))", with: "(func (type 2))")
            #expect(try wat2wasm(named) == wat2wasm(numeric))
        }

        @Test
        func localCoreTypeNamesResolveToTheirOwnIndexSpace() throws {
            let named = """
                (component
                  (type (component
                    (core type $m (module))
                    (import "m" (core module (type $m))))))
                """
            let numeric = named.replacingOccurrences(of: "(type $m)", with: "(type 0)")
            #expect(try wat2wasm(named) == wat2wasm(numeric))
        }
    }
#endif
