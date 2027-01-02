;; A caller places the frame of a callee by how many locals the callee declares
;; and how many of them are `v128`, which take two slots, before the callee is
;; translated.

(module
  (func $mixed (param i64) (result i64)
    (local $a i64) (local $v v128) (local $b i32) (local $c i32) (local $w v128) (local $d i64)
    ;; Every local starts out as zero.
    (if (i64.ne
          (i64.or
            (i64.or (local.get $a) (local.get $d))
            (i64.or
              (i64.extend_i32_u (i32.or (local.get $b) (local.get $c)))
              (i64x2.extract_lane 1 (v128.or (local.get $v) (local.get $w)))))
          (i64.const 0))
      (then (unreachable)))
    (local.set $a (i64.const 1))
    (local.set $v (v128.const i64x2 20 300))
    (local.set $b (i32.const 4000))
    (local.set $c (i32.const 50000))
    (local.set $w (v128.const i64x2 600000 7000000))
    (local.set $d (i64.const 80000000))
    (i64.add (local.get 0)
      (i64.add
        (i64.add (local.get $a) (local.get $d))
        (i64.add
          (i64.extend_i32_u (i32.add (local.get $b) (local.get $c)))
          (i64.add
            (i64.add (i64x2.extract_lane 0 (local.get $v)) (i64x2.extract_lane 1 (local.get $v)))
            (i64.add (i64x2.extract_lane 0 (local.get $w)) (i64x2.extract_lane 1 (local.get $w))))))))

  (func $vectors (result i64)
    (local v128 v128 v128)
    (local.set 2 (v128.const i64x2 7 8))
    (i64.add (i64x2.extract_lane 0 (local.get 2)) (i64x2.extract_lane 1 (local.get 0))))

  ;; The values below the call stay in the caller's frame.
  (func (export "call") (param i64) (result i64 i64 i64 i64)
    (local v128)
    (local.set 1 (v128.const i64x2 5 6))
    (i64.const 11)
    (call $mixed (local.get 0))
    (call $vectors)
    (i64x2.extract_lane 1 (local.get 1))))

;; The first call translates the callees, the second one finds them translated.
(assert_return (invoke "call" (i64.const 900000000))
  (i64.const 11) (i64.const 987654321) (i64.const 7) (i64.const 6))
(assert_return (invoke "call" (i64.const 0))
  (i64.const 11) (i64.const 87654321) (i64.const 7) (i64.const 6))
