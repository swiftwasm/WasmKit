;; `v128` values crossing between compiled and interpreted code, and reaching a global.
;;
;; In this directory only the functions named `$aot_...` are compiled ahead of time, so every
;; call here goes between the two tiers, where a `v128` occupies two frame slots rather than one.

(module
  (memory 1)
  (table 1 funcref)
  (elem (i32.const 0) $interp_add_two)
  (global $g (mut v128) (v128.const i32x4 1 2 3 4))

  (func $aot_add_one (export "aot_add_one") (param v128) (result v128)
    (i32x4.add (local.get 0) (v128.const i32x4 1 1 1 1)))

  (func $interp_add_two (param v128) (result v128)
    (i32x4.add (local.get 0) (v128.const i32x4 2 2 2 2)))

  ;; Compiled code calling interpreted code with a `v128` argument and result.
  (func $aot_via_interp (export "aot_via_interp") (param v128) (result v128)
    (call $interp_add_two (local.get 0)))

  ;; And the other way around.
  (func $interp_via_aot (export "interp_via_aot") (param v128) (result v128)
    (call $aot_add_one (local.get 0)))

  ;; Through the table, where the callee is interpreted.
  (func $aot_via_table (export "aot_via_table") (param v128) (result v128)
    (call_indirect (type 0) (local.get 0) (i32.const 0)))

  ;; A frame header whose parameters and results mix widths.
  (func $aot_mixed (export "aot_mixed") (param v128 i32 v128) (result v128 i32)
    (i16x8.add (local.get 0) (local.get 2))
    (i32.add (local.get 1) (i32.const 1)))

  (func $interp_mixed (export "interp_mixed") (param v128 i32 v128) (result v128 i32)
    (call $aot_mixed (local.get 0) (local.get 1) (local.get 2)))

  (func $aot_global_xor (export "aot_global_xor") (param v128) (result v128)
    (global.set $g (v128.xor (global.get $g) (local.get 0)))
    (global.get $g))

  (func $aot_roundtrip (export "aot_roundtrip") (param v128) (result v128)
    (v128.store (i32.const 16) (local.get 0))
    (v128.load (i32.const 16)))
)

(assert_return (invoke "aot_add_one" (v128.const i32x4 1 2 3 4)) (v128.const i32x4 2 3 4 5))
(assert_return (invoke "aot_via_interp" (v128.const i32x4 1 2 3 4)) (v128.const i32x4 3 4 5 6))
(assert_return (invoke "interp_via_aot" (v128.const i32x4 1 2 3 4)) (v128.const i32x4 2 3 4 5))
(assert_return (invoke "aot_via_table" (v128.const i32x4 1 2 3 4)) (v128.const i32x4 3 4 5 6))
(assert_return
  (invoke "aot_mixed" (v128.const i32x4 1 1 1 1) (i32.const 5) (v128.const i32x4 2 2 2 2))
  (v128.const i32x4 3 3 3 3) (i32.const 6))
(assert_return
  (invoke "interp_mixed" (v128.const i32x4 1 1 1 1) (i32.const 5) (v128.const i32x4 2 2 2 2))
  (v128.const i32x4 3 3 3 3) (i32.const 6))
(assert_return (invoke "aot_global_xor" (v128.const i32x4 1 1 1 1)) (v128.const i32x4 0 3 2 5))
(assert_return (invoke "aot_global_xor" (v128.const i32x4 1 1 1 1)) (v128.const i32x4 1 2 3 4))
(assert_return
  (invoke "aot_roundtrip" (v128.const i8x16 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15))
  (v128.const i8x16 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15))
