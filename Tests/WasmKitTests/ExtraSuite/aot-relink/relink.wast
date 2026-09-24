;; Code compiled ahead of time for one build of a module, running in a later build.
;;
;; The AOT spec test run compiles every function of the first module with `$aot_` functions in a
;; script in this directory (the baseline), and loads each later such module, whole, with the
;; baseline's code. There, the functions named `$aot_...` must run natively and the others must
;; not. The later module moves everything a linker moves: its function, global, type, table and
;; segment indices all differ from the baseline's, so native code that had kept the baseline's
;; indices would compute other results than the ones asserted here. In the ordinary spec test run
;; everything is interpreted, and the results must be the same.

(module
  (func (export "add1") (param i32) (result i32) (i32.add (local.get 0) (i32.const 1)))
  (func (export "mul10") (param i32) (result i32) (i32.mul (local.get 0) (i32.const 10)))
)
(register "helper")

;; The baseline.
(module
  (import "helper" "add1" (func $add1 (param i32) (result i32)))
  (type $unary (func (param i32) (result i32)))
  (memory 1)
  (global $counter (mut i32) (i32.const 0))
  (table $functions 2 funcref)
  (table $spare 3 funcref)
  (elem $callees (i32.const 0) $aot_square $aot_twice)
  (elem $declared func $aot_twice)
  (elem $pieces func $aot_square $aot_twice)
  (data $greeting "hello")

  (func $aot_square (param i32) (result i32) (i32.mul (local.get 0) (local.get 0)))
  (func $aot_twice (param i32) (result i32) (i32.add (local.get 0) (local.get 0)))
  ;; The same body as `$aot_twice`: each gets its own code.
  (func $aot_twice_again (export "twice_again") (param i32) (result i32) (i32.add (local.get 0) (local.get 0)))
  (func $aot_bump (export "bump") (result i32)
    (global.set $counter (i32.add (global.get $counter) (i32.const 1)))
    (global.get $counter))
  (func $aot_sum_squares (export "sum_squares") (param $n i32) (result i32)
    (local $sum i32)
    (block $done
      (loop $next
        (br_if $done (i32.eqz (local.get $n)))
        (local.set $sum (i32.add (local.get $sum) (call $aot_square (local.get $n))))
        (local.set $n (i32.sub (local.get $n) (i32.const 1)))
        (br $next)))
    (local.get $sum))
  (func $aot_apply (export "apply") (param i32 i32) (result i32)
    (call_indirect $functions (type $unary) (local.get 0) (local.get 1)))
  (func $aot_calls_import (export "calls_import") (param i32) (result i32) (call $add1 (i32.add (local.get 0) (i32.const 3))))
  (func $aot_spare_size (export "spare_size") (result i32) (table.size $spare))
  (func $aot_ref_twice (export "ref_twice") (param i32) (result i32)
    (table.set $spare (i32.const 0) (ref.func $aot_twice))
    (call_indirect $spare (type $unary) (local.get 0) (i32.const 0)))
  (func $aot_greeting (export "greeting") (result i32)
    (memory.init $greeting (i32.const 100) (i32.const 0) (i32.const 4))
    (i32.load (i32.const 100)))
  (func $aot_copy_callees (export "copy_callees") (result i32)
    (table.init $spare $pieces (i32.const 1) (i32.const 0) (i32.const 2))
    (call_indirect $spare (type $unary) (i32.const 7) (i32.const 1)))
  ;; The same code as `$aot_square` and `$aot_sum_squares`: a direct call may be satisfied by
  ;; either copy of the callee.
  (func $aot_square_again (param i32) (result i32) (i32.mul (local.get 0) (local.get 0)))
  (func $aot_sum_squares_again (export "sum_squares_again") (param $n i32) (result i32)
    (local $sum i32)
    (block $done
      (loop $next
        (br_if $done (i32.eqz (local.get $n)))
        (local.set $sum (i32.add (local.get $sum) (call $aot_square_again (local.get $n))))
        (local.set $n (i32.sub (local.get $n) (i32.const 1)))
        (br $next)))
    (local.get $sum))
  (func $user (param i32) (result i32) (i32.add (local.get 0) (i32.const 100)))
  (func $aot_calls_user (export "calls_user") (param i32) (result i32) (call $user (local.get 0)))
  (func $aot_calls_calls_user (export "calls_calls_user") (param i32) (result i32)
    (i32.add (call $aot_calls_user (local.get 0)) (i32.const 1)))
)
(assert_return (invoke "sum_squares" (i32.const 3)) (i32.const 14))
(assert_return (invoke "apply" (i32.const 5) (i32.const 0)) (i32.const 25))
(assert_return (invoke "calls_import" (i32.const 5)) (i32.const 9))
(assert_return (invoke "bump") (i32.const 1))
(assert_return (invoke "spare_size") (i32.const 3))
(assert_return (invoke "ref_twice" (i32.const 3)) (i32.const 6))
(assert_return (invoke "greeting") (i32.const 0x6c6c6568))
(assert_return (invoke "copy_callees") (i32.const 49))
(assert_return (invoke "sum_squares_again" (i32.const 4)) (i32.const 30))
(assert_return (invoke "calls_user" (i32.const 1)) (i32.const 101))
(assert_return (invoke "calls_calls_user" (i32.const 1)) (i32.const 102))

;; The same program after an edit to `$user`, linked again: an import, a global, a type, a table
;; and a data and element segment come first now, the table's elements are in another order, the
;; functions are in another order, and the functions that call `$user` directly, and those that
;; call them, cannot keep their code.
(module
  (import "helper" "mul10" (func $mul10 (param i32) (result i32)))
  (import "helper" "add1" (func $add1 (param i32) (result i32)))
  (type $binary (func (param i32 i32) (result i32)))
  (type $unary (func (param i32) (result i32)))
  (memory 1)
  (global $limit i32 (i32.const 7))
  (global $counter (mut i32) (i32.const 1000))
  (table $first 1 funcref)
  (table $functions 2 funcref)
  (table $spare 5 funcref)
  (elem $unrelated (table $first) (i32.const 0) func $aot_square)
  (elem $callees (table $functions) (i32.const 0) func $aot_twice $aot_square)
  (elem $declared func $aot_twice)
  (elem $spare_pieces func $aot_square)
  (elem $pieces func $aot_twice $aot_square)
  (data $unrelated "xxxx")
  (data $greeting "world")

  (func $user (param i32) (result i32) (i32.add (local.get 0) (i32.const 200)))
  (func $interp_calls_calls_user (export "calls_calls_user") (param i32) (result i32)
    (i32.add (call $interp_calls_user (local.get 0)) (i32.const 1)))
  (func $interp_calls_user (export "calls_user") (param i32) (result i32) (call $user (local.get 0)))
  (func $aot_copy_callees (export "copy_callees") (result i32)
    (table.init $spare $pieces (i32.const 1) (i32.const 0) (i32.const 2))
    (call_indirect $spare (type $unary) (i32.const 7) (i32.const 1)))
  (func $aot_greeting (export "greeting") (result i32)
    (memory.init $greeting (i32.const 100) (i32.const 0) (i32.const 4))
    (i32.load (i32.const 100)))
  (func $aot_ref_twice (export "ref_twice") (param i32) (result i32)
    (table.set $spare (i32.const 0) (ref.func $aot_twice))
    (call_indirect $spare (type $unary) (local.get 0) (i32.const 0)))
  (func $aot_spare_size (export "spare_size") (result i32) (table.size $spare))
  (func $aot_calls_import (export "calls_import") (param i32) (result i32) (call $add1 (i32.add (local.get 0) (i32.const 3))))
  (func $aot_apply (export "apply") (param i32 i32) (result i32)
    (call_indirect $functions (type $unary) (local.get 0) (local.get 1)))
  (func $aot_sum_squares (export "sum_squares") (param $n i32) (result i32)
    (local $sum i32)
    (block $done
      (loop $next
        (br_if $done (i32.eqz (local.get $n)))
        (local.set $sum (i32.add (local.get $sum) (call $aot_square (local.get $n))))
        (local.set $n (i32.sub (local.get $n) (i32.const 1)))
        (br $next)))
    (local.get $sum))
  (func $aot_bump (export "bump") (result i32)
    (global.set $counter (i32.add (global.get $counter) (i32.const 1)))
    (global.get $counter))
  (func $aot_twice_again (export "twice_again") (param i32) (result i32) (i32.add (local.get 0) (local.get 0)))
  (func $aot_twice (param i32) (result i32) (i32.add (local.get 0) (local.get 0)))
  (func $aot_square (param i32) (result i32) (i32.mul (local.get 0) (local.get 0)))
  (func $aot_sum_squares_again (export "sum_squares_again") (param $n i32) (result i32)
    (local $sum i32)
    (block $done
      (loop $next
        (br_if $done (i32.eqz (local.get $n)))
        (local.set $sum (i32.add (local.get $sum) (call $aot_square_again (local.get $n))))
        (local.set $n (i32.sub (local.get $n) (i32.const 1)))
        (br $next)))
    (local.get $sum))
  (func $aot_square_again (param i32) (result i32) (i32.mul (local.get 0) (local.get 0)))
  ;; Not in the baseline, but the same code as `$aot_calls_import` with another callee: it runs
  ;; that code with a link-table region of its own.
  (func $aot_calls_other_import (export "calls_other_import") (param i32) (result i32)
    (call $mul10 (i32.add (local.get 0) (i32.const 3))))
  ;; Not in the baseline at all.
  (func $interp_new (export "new") (param i32 i32) (result i32) (i32.sub (local.get 0) (local.get 1)))
)
(assert_return (invoke "sum_squares" (i32.const 3)) (i32.const 14))
(assert_return (invoke "apply" (i32.const 5) (i32.const 0)) (i32.const 10))
(assert_return (invoke "apply" (i32.const 5) (i32.const 1)) (i32.const 25))
(assert_return (invoke "calls_import" (i32.const 5)) (i32.const 9))
(assert_return (invoke "bump") (i32.const 1001))
(assert_return (invoke "bump") (i32.const 1002))
(assert_return (invoke "spare_size") (i32.const 5))
(assert_return (invoke "ref_twice" (i32.const 4)) (i32.const 8))
(assert_return (invoke "greeting") (i32.const 0x6c726f77))
(assert_return (invoke "copy_callees") (i32.const 14))
(assert_return (invoke "twice_again" (i32.const 21)) (i32.const 42))
(assert_return (invoke "calls_user" (i32.const 1)) (i32.const 201))
(assert_return (invoke "calls_calls_user" (i32.const 1)) (i32.const 202))
(assert_return (invoke "new" (i32.const 5) (i32.const 3)) (i32.const 2))
(assert_return (invoke "sum_squares_again" (i32.const 4)) (i32.const 30))
(assert_return (invoke "calls_other_import" (i32.const 5)) (i32.const 80))
