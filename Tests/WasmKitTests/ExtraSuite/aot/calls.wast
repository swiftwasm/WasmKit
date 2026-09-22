;; Calls between functions compiled ahead of time and interpreted ones.
;;
;; The AOT spec test run compiles only the functions named `$aot_...` in this directory, so each
;; call below crosses from one tier into the other. In the ordinary spec test run everything is
;; interpreted, and the results must be the same.

(module
  (import "spectest" "print_i32" (func $print (param i32)))
  (type $unary (func (param i32) (result i32)))
  (memory 1)
  (global $g (mut i32) (i32.const 0))
  (table 3 funcref)
  (elem (i32.const 0) $aot_double $interp_double $interp_square)

  (func $aot_double (type $unary) (i32.mul (local.get 0) (i32.const 2)))
  (func $interp_double (type $unary) (i32.mul (local.get 0) (i32.const 2)))
  (func $interp_square (type $unary) (i32.mul (local.get 0) (local.get 0)))

  (func $aot_calls_interp (export "aot_calls_interp") (param i32) (result i32)
    (call $interp_double (local.get 0)))
  (func $interp_calls_aot (export "interp_calls_aot") (param i32) (result i32)
    (call $aot_double (local.get 0)))
  (func $aot_calls_host (export "aot_calls_host") (param i32) (result i32)
    (call $print (local.get 0))
    (local.get 0))

  ;; `call_indirect` from compiled code to a compiled, an interpreted and a missing target.
  (func $aot_indirect (export "aot_indirect") (param i32 i32) (result i32)
    (call_indirect (type $unary) (local.get 1) (local.get 0)))

  ;; Mutual recursion that changes tier on every call.
  (func $aot_even (export "aot_even") (param i32) (result i32)
    (if (result i32) (i32.eqz (local.get 0))
      (then (i32.const 1))
      (else (call $interp_odd (i32.sub (local.get 0) (i32.const 1))))))
  (func $interp_odd (param i32) (result i32)
    (if (result i32) (i32.eqz (local.get 0))
      (then (i32.const 0))
      (else (call $aot_even (i32.sub (local.get 0) (i32.const 1))))))

  ;; The interpreted callee grows the memory the compiled caller then writes past the old end of.
  (func $interp_grow (result i32) (memory.grow (i32.const 1)))
  (func $aot_store_after_grow (export "aot_store_after_grow") (result i32)
    (drop (call $interp_grow))
    (i32.store (i32.const 65536) (i32.const 42))
    (i32.add (i32.load (i32.const 65536)) (memory.size)))

  ;; Globals written by one tier and read by the other.
  (func $aot_bump (export "aot_bump") (result i32)
    (global.set $g (i32.add (global.get $g) (i32.const 1)))
    (call $interp_read_g))
  (func $interp_read_g (result i32) (global.get $g))

  ;; Traps raised in one tier and propagating through the other.
  (func $interp_trap (unreachable))
  (func $aot_calls_trap (export "aot_calls_trap") (call $interp_trap))
  (func $aot_divide (param i32 i32) (result i32) (i32.div_s (local.get 0) (local.get 1)))
  (func $interp_calls_divide (export "interp_calls_divide") (param i32 i32) (result i32)
    (call $aot_divide (local.get 0) (local.get 1)))

  ;; Runaway recursion across tiers raises a trap instead of overflowing the machine stack.
  (func $aot_forever (export "aot_forever") (call $interp_forever))
  (func $interp_forever (call $aot_forever))
  (func $aot_self_forever (export "aot_self_forever") (call $aot_self_forever))
)

(assert_return (invoke "aot_calls_interp" (i32.const 21)) (i32.const 42))
(assert_return (invoke "interp_calls_aot" (i32.const 21)) (i32.const 42))
(assert_return (invoke "aot_calls_host" (i32.const 7)) (i32.const 7))
(assert_return (invoke "aot_indirect" (i32.const 0) (i32.const 5)) (i32.const 10))
(assert_return (invoke "aot_indirect" (i32.const 1) (i32.const 5)) (i32.const 10))
(assert_return (invoke "aot_indirect" (i32.const 2) (i32.const 5)) (i32.const 25))
(assert_trap (invoke "aot_indirect" (i32.const 3) (i32.const 5)) "undefined element")
(assert_return (invoke "aot_even" (i32.const 100)) (i32.const 1))
(assert_return (invoke "aot_even" (i32.const 7)) (i32.const 0))
(assert_return (invoke "aot_store_after_grow") (i32.const 44))
(assert_return (invoke "aot_bump") (i32.const 1))
(assert_return (invoke "aot_bump") (i32.const 2))
(assert_trap (invoke "aot_calls_trap") "unreachable")
(assert_return (invoke "interp_calls_divide" (i32.const 7) (i32.const 2)) (i32.const 3))
(assert_trap (invoke "interp_calls_divide" (i32.const 7) (i32.const 0)) "integer divide by zero")
(assert_exhaustion (invoke "aot_forever") "call stack exhausted")
(assert_exhaustion (invoke "aot_self_forever") "call stack exhausted")

;; An exported compiled function of one instance, called through a table by another.
(module $provider
  (func $aot_triple (export "triple") (param i32) (result i32) (i32.mul (local.get 0) (i32.const 3)))
  (table (export "table") 1 funcref)
  (elem (i32.const 0) $aot_triple))
(register "provider" $provider)

(module
  (import "provider" "triple" (func $triple (param i32) (result i32)))
  (import "provider" "table" (table 1 funcref))
  (type $unary (func (param i32) (result i32)))
  (func $aot_import (export "aot_import") (param i32) (result i32) (call $triple (local.get 0)))
  (func $aot_foreign_indirect (export "aot_foreign_indirect") (param i32) (result i32)
    (call_indirect (type $unary) (local.get 0) (i32.const 0))))

(assert_return (invoke "aot_import" (i32.const 5)) (i32.const 15))
(assert_return (invoke "aot_foreign_indirect" (i32.const 5)) (i32.const 15))
