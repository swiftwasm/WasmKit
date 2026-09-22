;; A Wasm exception thrown by an interpreted function unwinds through a compiled one to an
;; interpreted handler. The compiled function is left as a Swift error, so the handler that
;; catches it must be the one registered outside of it.

(module
  (tag $e (param i32))
  (func $interp_throw (param i32) (throw $e (local.get 0)))
  (func $aot_middle (param i32) (call $interp_throw (local.get 0)))
  (func (export "catch_through_aot") (param i32) (result i32)
    (block $handler (result i32)
      (try_table (catch $e $handler) (call $aot_middle (local.get 0)))
      (i32.const -1)))
  (func (export "uncaught") (param i32) (call $aot_middle (local.get 0))))

(assert_return (invoke "catch_through_aot" (i32.const 7)) (i32.const 7))
(assert_exception (invoke "uncaught" (i32.const 7)))
