;; A core module whose first field is an export field, after an inline export or none.
(component
  (core module $m (export "f" (func $f)) (func $f))
  (core module $n (export "n") (export "f" (func $f)) (func $f)))
;; Inline imports whose body starts with a type declaration.
(component
  (component $c (import "a") (type $x (func)) (import "f" (func (type $x))))
  (component $d (import "b") (type (func)))
  (instance $i (import "c") (type $x (func)) (export "f" (func (type $x))))
  (instance $j (import "d") (type (func))))
;; Imports whose body starts with a type declaration.
(component
  (import "a" (component (type (func))))
  (import "b" (instance (type (func))))
  (import "c" (core module (type (func))))
  (import "d" (core module (type $t (func)))))
;; Core module inline imports with a module type body, a type use, or an interface name.
(component
  (core type $t (module (export "f" (func))))
  (core module $a (import "a") (import "x" "y" (func)))
  (core module $b (import "b") (type $t))
  (core module $c (import "c") (export "f" (func)))
  (core module $d (import "d") (type (func)))
  (core module $e (import (interface "a:b/c"))))
;; Inline imports with an interface name.
(component
  (instance $i (import (interface "a:b/i")))
  (component $c (import (interface "a:b/c"))))
;; A core func alias written as a core func definition.
(component
  (core module $m (func (export "f")))
  (core instance $i (instantiate $m))
  (core func $f (alias core export $i "f")))
;; A numeric reference to a type export without an id.
(component
  (type $x (func))
  (export "t" (type $x))
  (import "f" (func (type 1)))
  (export "u" (type 1)))
;; A value export takes the next value index.
(component
  (import "v" (value u32))
  (export "e" (value 0))
  (import "w" (value u32))
  (export "f" (value 2)))
