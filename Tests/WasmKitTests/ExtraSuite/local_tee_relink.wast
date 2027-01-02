;; local.tee / local.set result relinking: the producer writes the local's slot
;; directly instead of going through a copy.

;; The producer of a tee'd value writes the local directly.
(module
  (func (export "tee_relink") (param $a i32) (param $b i32) (result i32)
    (local $t i32)
    (local.tee $t (i32.add (local.get $a) (local.get $b)))
    (local.get $t)
    (i32.add)
  )
)
(assert_return (invoke "tee_relink" (i32.const 3) (i32.const 4)) (i32.const 14))
(assert_return (invoke "tee_relink" (i32.const 0) (i32.const 0)) (i32.const 0))
(assert_return (invoke "tee_relink" (i32.const -1) (i32.const 1)) (i32.const 0))

;; The tee'd value stays on the stack as an alias of the local. Overwriting the
;; local before that value is consumed must preserve the old value, so this
;; returns x - y.
(module
  (func (export "tee_then_overwrite") (param $x i32) (param $y i32) (result i32)
    (local $t i32)
    (local.tee $t (i32.mul (local.get $x) (i32.const 1)))
    (local.set $t (i32.mul (local.get $y) (i32.const 1)))
    (local.get $t)
    (i32.sub)
  )
)
(assert_return (invoke "tee_then_overwrite" (i32.const 10) (i32.const 3)) (i32.const 7))
(assert_return (invoke "tee_then_overwrite" (i32.const 0) (i32.const 5)) (i32.const -5))
(assert_return (invoke "tee_then_overwrite" (i32.const -7) (i32.const -2)) (i32.const -5))

;; A relinked tee inside a loop body. Relinking across the loop header would
;; hoist the write out of the body. Returns sum(1...n).
(module
  (func (export "tee_in_loop") (param $n i32) (result i32)
    (local $acc i32)
    (loop $continue
      (local.set $acc (i32.add (local.get $acc) (local.get $n)))
      (local.tee $n (i32.sub (local.get $n) (i32.const 1)))
      (br_if $continue)
    )
    (local.get $acc)
  )
)
(assert_return (invoke "tee_in_loop" (i32.const 1)) (i32.const 1))
(assert_return (invoke "tee_in_loop" (i32.const 4)) (i32.const 10))
(assert_return (invoke "tee_in_loop" (i32.const 10)) (i32.const 55))

;; A v128 result occupies two slots; both must land in the local.
(module
  (func (export "tee_v128") (param $x i64) (result i64)
    (local $v v128)
    (local.tee $v (i64x2.splat (local.get $x)))
    (i64x2.extract_lane 1)
    (i64.add (i64x2.extract_lane 0 (local.get $v)))
  )
  (func (export "set_v128") (param $lo i64) (param $hi i64) (result i64)
    (local $v v128)
    (local.set $v (i64x2.replace_lane 1 (i64x2.splat (local.get $lo)) (local.get $hi)))
    (i64.sub
      (i64x2.extract_lane 1 (local.get $v))
      (i64x2.extract_lane 0 (local.get $v)))
  )
  ;; The producer's inputs are the local it is relinked into (v = v + v).
  (func (export "v128_alias") (param $x i64) (result i64)
    (local $v v128)
    (local.set $v (i64x2.splat (local.get $x)))
    (local.set $v (i64x2.add (local.get $v) (local.get $v)))
    (i64x2.extract_lane 0 (local.get $v))
  )
)
(assert_return (invoke "tee_v128" (i64.const 21)) (i64.const 42))
(assert_return (invoke "tee_v128" (i64.const 0)) (i64.const 0))
(assert_return (invoke "tee_v128" (i64.const -3)) (i64.const -6))
(assert_return (invoke "set_v128" (i64.const 10) (i64.const 31)) (i64.const 21))
(assert_return (invoke "set_v128" (i64.const -5) (i64.const -5)) (i64.const 0))
(assert_return (invoke "v128_alias" (i64.const 3)) (i64.const 6))
(assert_return (invoke "v128_alias" (i64.const -4)) (i64.const -8))

;; The value was not produced by the last instruction, so a real copy is needed.
(module
  (func (export "set_from_local") (param $a i32) (result i32)
    (local $t i32)
    (local.set $t (local.get $a))
    (local.get $t)
  )
)
(assert_return (invoke "set_from_local" (i32.const 9)) (i32.const 9))


;; Instructions of every shape as the producer. Each function returns the result
;; once through local.set and once through local.tee.
(module
  (memory 1)
  (table 3 funcref)
  (global $a (mut i32) (i32.const 11))
  (global $b (mut i64) (i64.const 22))
  (data (i32.const 8) "\01\02\03\04\05")
  (elem declare func $f)
  (func $f)
  (func (export "global.get-i32") (param $p i32) (param $q i64) (result i32 i32) (local $r i32) (local $s i32)
    global.get $a local.set $r
    global.get $a local.tee $s drop
    local.get $r local.get $s)
  (func (export "global.get-i64") (param $p i32) (param $q i64) (result i64 i64) (local $r i64) (local $s i64)
    global.get $b local.set $r
    global.get $b local.tee $s drop
    local.get $r local.get $s)
  (func (export "memory.size") (param $p i32) (param $q i64) (result i32 i32) (local $r i32) (local $s i32)
    memory.size local.set $r
    memory.size local.tee $s drop
    local.get $r local.get $s)
  (func (export "memory.grow") (param $p i32) (param $q i64) (result i32 i32) (local $r i32) (local $s i32)
    i32.const 0 memory.grow local.set $r
    i32.const 0 memory.grow local.tee $s drop
    local.get $r local.get $s)
  (func (export "load") (param $p i32) (param $q i64) (result i32 i32) (local $r i32) (local $s i32)
    i32.const 8 i32.load local.set $r
    i32.const 8 i32.load local.tee $s drop
    local.get $r local.get $s)
  (func (export "load8_u") (param $p i32) (param $q i64) (result i32 i32) (local $r i32) (local $s i32)
    i32.const 8 i32.load8_u offset=1 local.set $r
    i32.const 8 i32.load8_u offset=1 local.tee $s drop
    local.get $r local.get $s)
  (func (export "load-local") (param $p i32) (param $q i64) (result i32 i32) (local $r i32) (local $s i32)
    local.get $p i32.load local.set $r
    local.get $p i32.load local.tee $s drop
    local.get $r local.get $s)
  (func (export "load-add") (param $p i32) (param $q i64) (result i32 i32) (local $r i32) (local $s i32)
    local.get $p i32.load i32.const 5 i32.add local.set $r
    local.get $p i32.load i32.const 5 i32.add local.tee $s drop
    local.get $r local.get $s)
  (func (export "load-and") (param $p i32) (param $q i64) (result i32 i32) (local $r i32) (local $s i32)
    local.get $p i32.load i32.const 255 i32.and local.set $r
    local.get $p i32.load i32.const 255 i32.and local.tee $s drop
    local.get $r local.get $s)
  (func (export "add-load") (param $p i32) (param $q i64) (result i32 i32) (local $r i32) (local $s i32)
    local.get $p i32.const 1 i32.add i32.load local.set $r
    local.get $p i32.const 1 i32.add i32.load local.tee $s drop
    local.get $r local.get $s)
  (func (export "mul") (param $p i32) (param $q i64) (result i32 i32) (local $r i32) (local $s i32)
    local.get $p i32.const 3 i32.mul local.set $r
    local.get $p i32.const 3 i32.mul local.tee $s drop
    local.get $r local.get $s)
  (func (export "eqz") (param $p i32) (param $q i64) (result i32 i32) (local $r i32) (local $s i32)
    local.get $p i32.eqz local.set $r
    local.get $p i32.eqz local.tee $s drop
    local.get $r local.get $s)
  (func (export "extend") (param $p i32) (param $q i64) (result i64 i64) (local $r i64) (local $s i64)
    local.get $p i64.extend_i32_u local.set $r
    local.get $p i64.extend_i32_u local.tee $s drop
    local.get $r local.get $s)
  (func (export "shift-xor") (param $p i32) (param $q i64) (result i64 i64) (local $r i64) (local $s i64)
    local.get $q local.get $q i64.const 3 i64.shr_u i64.xor local.set $r
    local.get $q local.get $q i64.const 3 i64.shr_u i64.xor local.tee $s drop
    local.get $r local.get $s)
  (func (export "select") (param $p i32) (param $q i64) (result i32 i32) (local $r i32) (local $s i32)
    i32.const 1 i32.const 2 local.get $p select local.set $r
    i32.const 1 i32.const 2 local.get $p select local.tee $s drop
    local.get $r local.get $s)
  (func (export "select-eq") (param $p i32) (param $q i64) (result i32 i32) (local $r i32) (local $s i32)
    i32.const 1 i32.const 2 local.get $p i32.const 8 i32.eq select local.set $r
    i32.const 1 i32.const 2 local.get $p i32.const 8 i32.eq select local.tee $s drop
    local.get $r local.get $s)
  (func (export "select-ne") (param $p i32) (param $q i64) (result i32 i32) (local $r i32) (local $s i32)
    i32.const 1 i32.const 2 local.get $p i32.const 8 i32.eq i32.eqz select local.set $r
    i32.const 1 i32.const 2 local.get $p i32.const 8 i32.eq i32.eqz select local.tee $s drop
    local.get $r local.get $s)
  (func (export "sqrt") (param $p i32) (param $q i64) (result f64 f64) (local $r f64) (local $s f64)
    f64.const 4 f64.sqrt local.set $r
    f64.const 4 f64.sqrt local.tee $s drop
    local.get $r local.get $s)
  (func (export "table.size") (param $p i32) (param $q i64) (result i32 i32) (local $r i32) (local $s i32)
    table.size local.set $r
    table.size local.tee $s drop
    local.get $r local.get $s)
  (func (export "ref.is_null-null") (param $p i32) (param $q i64) (result i32 i32) (local $r i32) (local $s i32)
    ref.null func ref.is_null local.set $r
    ref.null func ref.is_null local.tee $s drop
    local.get $r local.get $s)
  (func (export "ref.is_null-func") (param $p i32) (param $q i64) (result i32 i32) (local $r i32) (local $s i32)
    ref.func $f ref.is_null local.set $r
    ref.func $f ref.is_null local.tee $s drop
    local.get $r local.get $s)
)
(assert_return (invoke "global.get-i32" (i32.const 8) (i64.const 100)) (i32.const 11) (i32.const 11))
(assert_return (invoke "global.get-i64" (i32.const 8) (i64.const 100)) (i64.const 22) (i64.const 22))
(assert_return (invoke "memory.size" (i32.const 8) (i64.const 100)) (i32.const 1) (i32.const 1))
(assert_return (invoke "memory.grow" (i32.const 8) (i64.const 100)) (i32.const 1) (i32.const 1))
(assert_return (invoke "load" (i32.const 8) (i64.const 100)) (i32.const 0x04030201) (i32.const 0x04030201))
(assert_return (invoke "load8_u" (i32.const 8) (i64.const 100)) (i32.const 2) (i32.const 2))
(assert_return (invoke "load-local" (i32.const 8) (i64.const 100)) (i32.const 0x04030201) (i32.const 0x04030201))
(assert_return (invoke "load-add" (i32.const 8) (i64.const 100)) (i32.const 0x04030206) (i32.const 0x04030206))
(assert_return (invoke "load-and" (i32.const 8) (i64.const 100)) (i32.const 1) (i32.const 1))
(assert_return (invoke "add-load" (i32.const 8) (i64.const 100)) (i32.const 0x05040302) (i32.const 0x05040302))
(assert_return (invoke "mul" (i32.const 8) (i64.const 100)) (i32.const 24) (i32.const 24))
(assert_return (invoke "eqz" (i32.const 8) (i64.const 100)) (i32.const 0) (i32.const 0))
(assert_return (invoke "extend" (i32.const 8) (i64.const 100)) (i64.const 8) (i64.const 8))
(assert_return (invoke "shift-xor" (i32.const 8) (i64.const 100)) (i64.const 104) (i64.const 104))
(assert_return (invoke "select" (i32.const 8) (i64.const 100)) (i32.const 1) (i32.const 1))
(assert_return (invoke "select-eq" (i32.const 8) (i64.const 100)) (i32.const 1) (i32.const 1))
(assert_return (invoke "select-ne" (i32.const 8) (i64.const 100)) (i32.const 2) (i32.const 2))
(assert_return (invoke "sqrt" (i32.const 8) (i64.const 100)) (f64.const 2) (f64.const 2))
(assert_return (invoke "table.size" (i32.const 8) (i64.const 100)) (i32.const 3) (i32.const 3))
(assert_return (invoke "ref.is_null-null" (i32.const 8) (i64.const 100)) (i32.const 1) (i32.const 1))
(assert_return (invoke "ref.is_null-func" (i32.const 8) (i64.const 100)) (i32.const 0) (i32.const 0))
