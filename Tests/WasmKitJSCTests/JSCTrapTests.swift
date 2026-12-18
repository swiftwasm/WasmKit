#if canImport(JavaScriptCore)

    import Testing
    import WasmKitJSC

    @Suite
    struct JSCTrapTests {

        private static var trapModule: [UInt8] {
            get throws {
                try TestSupport.wasm(
                    #"""
                    (module
                      (type $v (func))
                      (type $r (func (result i32)))
                      (type $s (struct (field i32)))
                      (type $pair (struct (field i32) (field i32)))
                      (type $a (array (mut i32)))
                      (type $b (array (mut i8)))
                      (type $fa (array (mut funcref)))
                      (tag $tag)
                      (memory 1)
                      (table $t 2 funcref)
                      (elem $ae (table $t) (i32.const 1) func $ret)
                      (elem $e func $ret)
                      (data $ad (i32.const 8) "y")
                      (data $d "x")
                      (func $ret (type $r) (i32.const 1))
                      (func $recurse (result i32) (i32.add (call $recurse) (i32.const 1)))
                      (func (export "oobMemory") (drop (i32.load (i32.const 65536))))
                      (func (export "oobFill") (memory.fill (i32.const 65536) (i32.const 0) (i32.const 1)))
                      (func (export "oobCopy") (memory.copy (i32.const 65536) (i32.const 0) (i32.const 1)))
                      (func (export "oobCopySource") (memory.copy (i32.const 0) (i32.const 65536) (i32.const 1)))
                      (func (export "oobInit") (memory.init $d (i32.const 65536) (i32.const 0) (i32.const 1)))
                      (func (export "oobInitSource") (memory.init $d (i32.const 0) (i32.const 1) (i32.const 1)))
                      (func (export "oobInitDropped") (data.drop $d) (memory.init $d (i32.const 0) (i32.const 0) (i32.const 1)))
                      (func (export "oobInitActive") (memory.init $ad (i32.const 0) (i32.const 0) (i32.const 1)))
                      (func (export "unaligned") (drop (i32.atomic.load (i32.const 1))))
                      (func (export "oobTable") (drop (table.get $t (i32.const 5))))
                      (func (export "oobTableSet") (table.set $t (i32.const 2) (ref.null func)))
                      (func (export "oobTableFill") (table.fill $t (i32.const 2) (ref.null func) (i32.const 1)))
                      (func (export "oobTableCopy") (table.copy $t $t (i32.const 2) (i32.const 0) (i32.const 1)))
                      (func (export "oobTableCopySource") (table.copy $t $t (i32.const 0) (i32.const 2) (i32.const 1)))
                      (func (export "oobTableInit") (table.init $t $e (i32.const 2) (i32.const 0) (i32.const 1)))
                      (func (export "oobTableInitSource") (table.init $t $e (i32.const 0) (i32.const 1) (i32.const 1)))
                      (func (export "oobTableInitDropped") (elem.drop $e) (table.init $t $e (i32.const 0) (i32.const 0) (i32.const 1)))
                      (func (export "oobTableInitActive") (table.init $t $ae (i32.const 0) (i32.const 0) (i32.const 1)))
                      (func (export "oobCallIndirect") (call_indirect $t (type $v) (i32.const 5)))
                      (func (export "nullEntry") (call_indirect $t (type $v) (i32.const 0)))
                      (func (export "badSignature") (call_indirect $t (type $v) (i32.const 1)))
                      (func (export "unreachable") (unreachable))
                      (func (export "divZero") (drop (i32.div_s (i32.const 1) (i32.const 0))))
                      (func (export "intOverflow") (drop (i32.div_s (i32.const 0x80000000) (i32.const -1))))
                      (func (export "truncNaN") (drop (i32.trunc_f32_s (f32.const nan))))
                      (func (export "truncRange") (drop (i32.trunc_f32_s (f32.const 3e9))))
                      (func (export "stackOverflow") (drop (call $recurse)))
                      (func (export "nullStruct") (drop (struct.get $s 0 (ref.null $s))))
                      (func (export "callRefNull") (call_ref $v (ref.null $v)))
                      (func (export "throwRefNull") (throw_ref (ref.null exn)))
                      (func (export "asNonNull") (drop (ref.as_non_null (ref.null func))))
                      (func (export "throwTag") (throw $tag))
                      (func (export "badAllocation") (drop (array.new_default $a (i32.const -1))))
                      (func (export "arrayGet") (drop (array.get $a (array.new_default $a (i32.const 1)) (i32.const 5))))
                      (func (export "arraySet") (array.set $a (array.new_default $a (i32.const 1)) (i32.const 5) (i32.const 0)))
                      (func (export "arrayFill") (array.fill $a (array.new_default $a (i32.const 1)) (i32.const 0) (i32.const 0) (i32.const 5)))
                      (func (export "arrayCopy") (array.copy $a $a (array.new_default $a (i32.const 1)) (i32.const 0) (array.new_default $a (i32.const 8)) (i32.const 0) (i32.const 5)))
                      (func (export "arrayCopySource") (array.copy $a $a (array.new_default $a (i32.const 8)) (i32.const 0) (array.new_default $a (i32.const 1)) (i32.const 0) (i32.const 5)))
                      (func (export "arrayInitData") (array.init_data $b $d (array.new_default $b (i32.const 1)) (i32.const 1) (i32.const 0) (i32.const 1)))
                      (func (export "arrayInitDataSource") (array.init_data $a $d (array.new_default $a (i32.const 8)) (i32.const 0) (i32.const 0) (i32.const 5)))
                      (func (export "arrayInitElem") (array.init_elem $fa $e (array.new_default $fa (i32.const 1)) (i32.const 1) (i32.const 0) (i32.const 1)))
                      (func (export "arrayInitElemSource") (array.init_elem $fa $e (array.new_default $fa (i32.const 8)) (i32.const 0) (i32.const 0) (i32.const 5)))
                      (func (export "arrayNewData") (drop (array.new_data $a $d (i32.const 0) (i32.const 5))))
                      (func (export "arrayNewElem") (drop (array.new_elem $fa $e (i32.const 0) (i32.const 5))))
                      (func (export "i31Null") (drop (i31.get_s (ref.null i31))))
                      (func (export "castFailStruct") (local $x anyref)
                        (local.set $x (struct.new $pair (i32.const 1) (i32.const 2)))
                        (drop (ref.cast (ref $s) (local.get $x))))
                      (func (export "castFailI31") (local $x anyref)
                        (local.set $x (ref.i31 (i32.const 1)))
                        (drop (ref.cast (ref $s) (local.get $x))))
                      (func (export "arrayLenNull") (drop (array.len (ref.null $a))))
                      (func (export "castNull") (local $x anyref)
                        (drop (ref.cast (ref $s) (local.get $x))))
                      (func (export "arrayGetNull") (drop (array.get $a (ref.null $a) (i32.const 0))))
                      (func (export "arraySetNull") (array.set $a (ref.null $a) (i32.const 0) (i32.const 0)))
                      (func (export "arrayFillNull") (array.fill $a (ref.null $a) (i32.const 0) (i32.const 0) (i32.const 0)))
                      (func (export "arrayCopyNull") (array.copy $a $a (ref.null $a) (i32.const 0) (array.new_default $a (i32.const 1)) (i32.const 0) (i32.const 0)))
                      (func (export "arrayCopySourceNull") (array.copy $a $a (array.new_default $a (i32.const 1)) (i32.const 0) (ref.null $a) (i32.const 0) (i32.const 0)))
                      (func (export "arrayInitDataNull") (array.init_data $a $d (ref.null $a) (i32.const 0) (i32.const 0) (i32.const 0)))
                      (func (export "arrayInitElemNull") (array.init_elem $fa $e (ref.null $fa) (i32.const 0) (i32.const 0) (i32.const 0)))
                      (func (export "noTrap") (result i32) (i32.const 1)))
                    """#)
            }
        }

        private static let namedTraps: [(String, JSCTrap.Kind)] = [
            ("oobMemory", .outOfBoundsMemoryAccess),
            ("oobFill", .outOfBoundsMemoryAccess),
            ("oobCopy", .outOfBoundsMemoryAccess),
            ("oobCopySource", .outOfBoundsMemoryAccess),
            ("oobInit", .outOfBoundsMemoryAccess),
            ("oobInitSource", .outOfBoundsMemoryAccess),
            ("oobInitDropped", .outOfBoundsMemoryAccess),
            ("oobInitActive", .outOfBoundsMemoryAccess),
            ("unaligned", .unalignedMemoryAccess),
            ("oobTable", .outOfBoundsTableAccess),
            ("oobTableSet", .outOfBoundsTableAccess),
            ("oobTableFill", .outOfBoundsTableAccess),
            ("oobTableCopy", .outOfBoundsTableAccess),
            ("oobTableCopySource", .outOfBoundsTableAccess),
            ("oobTableInit", .outOfBoundsTableAccess),
            ("oobTableInitSource", .outOfBoundsTableAccess),
            ("oobTableInitDropped", .outOfBoundsTableAccess),
            ("oobTableInitActive", .outOfBoundsTableAccess),
            ("oobCallIndirect", .outOfBoundsCallIndirect),
            ("nullEntry", .badSignature),
            ("badSignature", .badSignature),
            ("unreachable", .unreachable),
            ("divZero", .divisionByZero),
            ("intOverflow", .integerOverflow),
            ("truncNaN", .outOfBoundsTrunc),
            ("truncRange", .outOfBoundsTrunc),
            ("stackOverflow", .stackOverflow),
            ("nullStruct", .nullAccess),
            ("arrayLenNull", .nullAccess),
            ("arrayGetNull", .nullAccess),
            ("arraySetNull", .nullAccess),
            ("arrayFillNull", .nullAccess),
            ("arrayCopyNull", .nullAccess),
            ("arrayCopySourceNull", .nullAccess),
            ("arrayInitDataNull", .nullAccess),
            ("arrayInitElemNull", .nullAccess),
            ("castNull", .nullAccess),
            ("callRefNull", .nullFunctionReference),
            ("throwRefNull", .nullExceptionReference),
            ("asNonNull", .nullRefAsNonNull),
        ]

        private func makeInstance() throws -> JSCInstance {
            try JSCEngine().compile(bytes: Self.trapModule).instantiate()
        }

        @Test(arguments: namedTraps)
        func namedTrap(export: String, kind: JSCTrap.Kind) throws {
            let instance = try makeInstance()
            TestSupport.expectTrap(kind) { try instance.invoke(export) }
        }

        private static let unmappedTraps: [(String, String)] = [
            ("badAllocation", "Failed to allocate new array"),
            ("arrayGet", "Out of bounds array.get"),
            ("arraySet", "Out of bounds array.set"),
            ("arrayFill", "Out of bounds array.fill"),
            ("arrayCopy", "Out of bounds array.copy"),
            ("arrayCopySource", "Out of bounds array.copy"),
            ("arrayInitData", "Out of bounds array.init_data"),
            ("arrayInitDataSource", "Out of bounds array.init_data"),
            ("arrayInitElem", "Out of bounds array.init_elem"),
            ("arrayInitElemSource", "Out of bounds array.init_elem"),
            ("arrayNewData", "Out of bounds or failed to allocate in array.new_data"),
            ("arrayNewElem", "Out of bounds or failed to allocate in array.new_elem"),
            ("i31Null", "i31.get_<sx> to a null reference"),
            ("castFailStruct", "ref.cast failed to cast reference to target heap type"),
            ("castFailI31", "ref.cast failed to cast reference to target heap type"),
        ]

        @Test(arguments: unmappedTraps)
        func trapWithoutKind(export: String, text: String) throws {
            let instance = try makeInstance()
            let trap = TestSupport.expectTrap(.other) { try instance.invoke(export) }
            #expect(trap?.text == text)
            #expect(trap?.description == text)
        }

        @Test(arguments: [
            ("divZero", JSCTrap.Kind.divisionByZero, "Division by zero"),
            ("stackOverflow", .stackOverflow, "Maximum call stack size exceeded."),
        ])
        func trapText(export: String, kind: JSCTrap.Kind, text: String) throws {
            let instance = try makeInstance()
            let trap = TestSupport.expectTrap(kind) { try instance.invoke(export) }
            #expect(trap?.text == text)
            #expect(trap?.description == text)
        }

        private static let truncInstructions = [
            "i32.trunc_f32_s", "i32.trunc_f32_u", "i32.trunc_f64_s", "i32.trunc_f64_u",
            "i64.trunc_f32_s", "i64.trunc_f32_u", "i64.trunc_f64_s", "i64.trunc_f64_u",
        ]

        @Test(arguments: truncInstructions, ["nan", "1e30", "-1e30"])
        func truncTrap(instruction: String, operand: String) throws {
            let source = instruction.split(separator: "_")[1]
            let module = try TestSupport.wasm(
                "(module (func (export \"run\") (drop (\(instruction) (\(source).const \(operand))))))")
            let instance = try JSCEngine().compile(bytes: module).instantiate()
            TestSupport.expectTrap(.outOfBoundsTrunc) { try instance.invoke("run") }
        }

        @Test
        func guestException() throws {
            let instance = try makeInstance()
            #expect(throws: JSCGuestException.self) { try instance.invoke("throwTag") }
        }

        @Test
        func noTrap() throws {
            #expect(try makeInstance().invoke("noTrap") == [.i32(1)])
        }
    }

#endif
