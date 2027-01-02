;; Forward branches of every kind to one label. All of them have to be filled in when the label is
;; placed.

(module
  (tag $e (param i32))

  (func (export "br_if") (param $x i32) (result i32)
    (block $out (result i32)
      (drop (br_if $out (i32.const 100) (i32.eq (local.get $x) (i32.const 0))))
      (drop (br_if $out (i32.const 101) (i32.eq (local.get $x) (i32.const 1))))
      (drop (br_if $out (i32.const 102) (i32.eq (local.get $x) (i32.const 2))))
      (drop (br_if $out (i32.const 103) (i32.eq (local.get $x) (i32.const 3))))
      (drop (br_if $out (i32.const 104) (i32.eq (local.get $x) (i32.const 4))))
      (drop (br_if $out (i32.const 105) (i32.eq (local.get $x) (i32.const 5))))
      (i32.const 106)))

  ;; Two labels whose branches alternate.
  (func (export "br_table") (param $x i32) (result i32)
    (block $b
      (block $a
        (br_table $a $b $b $a $b $b $a $b $b $a (local.get $x)))
      (return (i32.const 1)))
    (i32.const 2))

  ;; The label of $out is the target of a catch clause, `br_if`, `br` and `br_table`.
  (func (export "mixed") (param $x i32) (result i32)
    (block $out (result i32)
      (block $other
        (try_table (catch $e $out)
          (if (i32.eqz (local.get $x)) (then (throw $e (i32.const 10)))))
        (drop (br_if $out (i32.const 11) (i32.eq (local.get $x) (i32.const 1))))
        (if (i32.eq (local.get $x) (i32.const 2)) (then (br $out (i32.const 12))))
        (if (i32.eq (local.get $x) (i32.const 3))
          (then (br_table $out $out (i32.const 13) (local.get $x))))
        (br $other))
      (i32.const 14))))

(assert_return (invoke "br_if" (i32.const 0)) (i32.const 100))
(assert_return (invoke "br_if" (i32.const 1)) (i32.const 101))
(assert_return (invoke "br_if" (i32.const 2)) (i32.const 102))
(assert_return (invoke "br_if" (i32.const 3)) (i32.const 103))
(assert_return (invoke "br_if" (i32.const 4)) (i32.const 104))
(assert_return (invoke "br_if" (i32.const 5)) (i32.const 105))
(assert_return (invoke "br_if" (i32.const 6)) (i32.const 106))

(assert_return (invoke "br_table" (i32.const 0)) (i32.const 1))
(assert_return (invoke "br_table" (i32.const 1)) (i32.const 2))
(assert_return (invoke "br_table" (i32.const 2)) (i32.const 2))
(assert_return (invoke "br_table" (i32.const 3)) (i32.const 1))
(assert_return (invoke "br_table" (i32.const 4)) (i32.const 2))
(assert_return (invoke "br_table" (i32.const 8)) (i32.const 2))
(assert_return (invoke "br_table" (i32.const 9)) (i32.const 1))
(assert_return (invoke "br_table" (i32.const -1)) (i32.const 1))

(assert_return (invoke "mixed" (i32.const 0)) (i32.const 10))
(assert_return (invoke "mixed" (i32.const 1)) (i32.const 11))
(assert_return (invoke "mixed" (i32.const 2)) (i32.const 12))
(assert_return (invoke "mixed" (i32.const 3)) (i32.const 13))
(assert_return (invoke "mixed" (i32.const 4)) (i32.const 14))
