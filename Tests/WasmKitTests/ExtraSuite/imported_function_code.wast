;; The functions a module imports come before the ones it defines, in the index
;; space of functions but not in the code section.

(module $exporter
  (func (export "unused") (result i32) (i32.const 1))
  (func (export "two") (result i32) (i32.const 2)))
(register "exporter" $exporter)

(module $importer
  (import "exporter" "two" (func $a (result i32)))
  (import "exporter" "two" (func $b (result i32)))
  (func (export "three") (result i32) (i32.const 3))
  (func (export "sum") (result i32) (i32.add (call $a) (call $b)))
  (export "imported" (func $a)))

(assert_return (invoke "sum") (i32.const 4))
(assert_return (invoke "three") (i32.const 3))
(assert_return (invoke "imported") (i32.const 2))

;; Functions imported from a module
;; that imports or defines them.
(register "importer" $importer)
(module
  (import "importer" "imported" (func $two (result i32)))
  (import "importer" "three" (func $three (result i32)))
  (func (export "product") (result i32) (i32.mul (call $two) (call $three))))
(assert_return (invoke "product") (i32.const 6))
