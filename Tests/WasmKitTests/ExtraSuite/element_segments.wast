;; Element segments whose items are function indices, and ones whose items are expressions. An engine
;; can store the two in different ways, but they have to behave the same.

(module
  (type $i (func (result i32)))
  (table $t 8 funcref)
  (func $f0 (result i32) (i32.const 10))
  (func $f1 (result i32) (i32.const 11))
  (func $f2 (result i32) (i32.const 12))
  (elem $active (table $t) (i32.const 0) func $f2 $f0)
  (elem $active_expr (table $t) (i32.const 2) funcref (ref.func $f1) (ref.null func))
  (elem $passive func $f2 $f0 $f1)
  (elem $passive_expr funcref (ref.func $f2) (ref.func $f0) (ref.func $f1))
  (elem $declared declare func $f0)
  (elem $declared_expr declare funcref (ref.func $f0))

  (func (export "call") (param i32) (result i32) (call_indirect $t (type $i) (local.get 0)))
  (func (export "init_active") (param i32 i32 i32)
    (table.init $t $active (local.get 0) (local.get 1) (local.get 2)))
  (func (export "init_active_expr") (param i32 i32 i32)
    (table.init $t $active_expr (local.get 0) (local.get 1) (local.get 2)))
  (func (export "init_passive") (param i32 i32 i32)
    (table.init $t $passive (local.get 0) (local.get 1) (local.get 2)))
  (func (export "init_passive_expr") (param i32 i32 i32)
    (table.init $t $passive_expr (local.get 0) (local.get 1) (local.get 2)))
  (func (export "init_declared") (param i32 i32 i32)
    (table.init $t $declared (local.get 0) (local.get 1) (local.get 2)))
  (func (export "init_declared_expr") (param i32 i32 i32)
    (table.init $t $declared_expr (local.get 0) (local.get 1) (local.get 2)))
  (func (export "drop_passive") (elem.drop $passive))
  (func (export "drop_passive_expr") (elem.drop $passive_expr)))

;; Active segments fill the table, and are dropped after that.
(assert_return (invoke "call" (i32.const 0)) (i32.const 12))
(assert_return (invoke "call" (i32.const 1)) (i32.const 10))
(assert_return (invoke "call" (i32.const 2)) (i32.const 11))
(assert_trap (invoke "call" (i32.const 3)) "uninitialized element")
(assert_return (invoke "init_active" (i32.const 0) (i32.const 0) (i32.const 0)))
(assert_trap (invoke "init_active" (i32.const 0) (i32.const 0) (i32.const 1)) "out of bounds table access")
(assert_trap (invoke "init_active_expr" (i32.const 0) (i32.const 0) (i32.const 1)) "out of bounds table access")

;; Declarative segments hold nothing at run time.
(assert_trap (invoke "init_declared" (i32.const 0) (i32.const 0) (i32.const 1)) "out of bounds table access")
(assert_trap (invoke "init_declared_expr" (i32.const 0) (i32.const 0) (i32.const 1)) "out of bounds table access")

;; Passive segments are copied in parts, and a copy that does not fit writes nothing.
(assert_trap (invoke "init_passive" (i32.const 4) (i32.const 2) (i32.const 2)) "out of bounds table access")
(assert_trap (invoke "init_passive" (i32.const 7) (i32.const 0) (i32.const 2)) "out of bounds table access")
(assert_trap (invoke "call" (i32.const 4)) "uninitialized element")
(assert_trap (invoke "call" (i32.const 7)) "uninitialized element")
(assert_return (invoke "init_passive" (i32.const 4) (i32.const 1) (i32.const 2)))
(assert_return (invoke "call" (i32.const 4)) (i32.const 10))
(assert_return (invoke "call" (i32.const 5)) (i32.const 11))
(assert_trap (invoke "init_passive_expr" (i32.const 6) (i32.const 2) (i32.const 2)) "out of bounds table access")
(assert_trap (invoke "call" (i32.const 6)) "uninitialized element")
(assert_return (invoke "init_passive_expr" (i32.const 6) (i32.const 1) (i32.const 2)))
(assert_return (invoke "call" (i32.const 6)) (i32.const 10))
(assert_return (invoke "call" (i32.const 7)) (i32.const 11))
(assert_return (invoke "drop_passive"))
(assert_trap (invoke "init_passive" (i32.const 0) (i32.const 0) (i32.const 1)) "out of bounds table access")
(assert_return (invoke "drop_passive_expr"))
(assert_trap (invoke "init_passive_expr" (i32.const 0) (i32.const 0) (i32.const 1)) "out of bounds table access")

;; What segments wrote to an imported table before a later one trapped stays there.
(module $host
  (type $i (func (result i32)))
  (table $t (export "table") 4 funcref)
  (func (export "f") (result i32) (i32.const 1))
  (func (export "call") (param i32) (result i32) (call_indirect $t (type $i) (local.get 0))))
(register "host" $host)
(assert_trap
  (module
    (import "host" "table" (table 4 funcref))
    (func $f0 (result i32) (i32.const 20))
    (func $f1 (result i32) (i32.const 21))
    (elem (i32.const 1) func $f0)
    (elem (i32.const 3) func $f1 $f1))
  "out of bounds table access")
(assert_return (invoke $host "call" (i32.const 1)) (i32.const 20))
(assert_trap (invoke $host "call" (i32.const 3)) "uninitialized element")

;; `ref.func` can name a function that is only declared by an export, an element segment or a global.
(module
  (func $f (export "f"))
  (func (export "is_null") (result i32) (ref.is_null (ref.func $f))))
(assert_return (invoke "is_null") (i32.const 0))
(module
  (func $f)
  (elem declare func $f)
  (func (export "is_null") (result i32) (ref.is_null (ref.func $f))))
(assert_return (invoke "is_null") (i32.const 0))
(module
  (func $f)
  (elem declare funcref (ref.func $f))
  (func (export "is_null") (result i32) (ref.is_null (ref.func $f))))
(assert_return (invoke "is_null") (i32.const 0))
(module
  (func $f)
  (global funcref (ref.func $f))
  (func (export "is_null") (result i32) (ref.is_null (ref.func $f))))
(assert_return (invoke "is_null") (i32.const 0))
(assert_invalid
  (module (func $f) (func (drop (ref.func $f))))
  "undeclared function reference")

;; A declaration is of an index: it does not cover another index of the same imported function.
(module
  (import "host" "f" (func $a (result i32)))
  (import "host" "f" (func $b (result i32)))
  (elem declare func $a)
  (func (export "is_null") (result i32) (ref.is_null (ref.func $a))))
(assert_return (invoke "is_null") (i32.const 0))
(assert_invalid
  (module
    (import "host" "f" (func $a (result i32)))
    (import "host" "f" (func $b (result i32)))
    (elem declare func $a)
    (func (drop (ref.func $b))))
  "undeclared function reference")

;; Segments of each mode check their function indices.
(assert_invalid (module (table 1 funcref) (func) (elem (i32.const 0) func 1)) "unknown function")
(assert_invalid (module (func) (elem func 1)) "unknown function")
(assert_invalid (module (func) (elem declare func 1)) "unknown function")
(assert_invalid (module (func) (elem declare funcref (ref.func 1))) "unknown function")

;; An item without a value
(assert_invalid
  (module (elem funcref (item)))
  "type mismatch"
)
