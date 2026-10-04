# Type mapping

How WIT types are represented in generated Swift code.

## Overview

Guest and host overlays represent WIT types with the same Swift types. A WIT type definition, such as a record or a variant, becomes a Swift declaration named after it in `UpperCamelCase`, and its fields and cases are named in `lowerCamelCase`. A name that is a Swift keyword is escaped with backticks.

| WIT type | Swift type |
| --- | --- |
| `bool` | `Bool` |
| `u8`, `u16`, `u32`, `u64` | `UInt8`, `UInt16`, `UInt32`, `UInt64` |
| `s8`, `s16`, `s32`, `s64` | `Int8`, `Int16`, `Int32`, `Int64` |
| `float32`, `float64` | `Float`, `Double` |
| `char` | `Unicode.Scalar` |
| `string` | `String` |
| `list<T>` | `[T]` |
| `option<T>` | `Optional<T>` |
| `result<T, E>` | `Result<T, ComponentError<E>>` |
| `result` | `Result<Void, ComponentError<Void>>` |
| `tuple<A, B>` | `(A, B)` |
| `record` | `struct` with a stored property per field and a memberwise initializer |
| `enum` | `enum` with a `UInt8`, `UInt16` or `UInt32` raw value, depending on the number of cases |
| `variant` | `enum` with an associated value for each case that has a payload |
| `flags` | `struct` conforming to `OptionSet`, with a static property per flag |
| `type T = U` | `typealias T = U` |

A result's error type is wrapped in `ComponentError`, because `Result` requires its failure type to conform to `Error`. A guest overlay defines `ComponentError` itself, and a host overlay uses the one from WasmKit. Read the error value from its `content` property.

For example, this WIT:

```wit
flags permissions { read, write, exec }

variant value {
    none,
    number(s64),
    text(string),
}

export check: func(p: permissions, v: value) -> result<string, u32>
```

is represented as:

```swift
struct Permissions: OptionSet {
    typealias RawValue = UInt8
    var rawValue: RawValue
    static let read = Permissions(rawValue: 1 << 0)
    static let write = Permissions(rawValue: 1 << 1)
    static let exec = Permissions(rawValue: 1 << 2)
}

enum Value {
    case `none`
    case number(Int64)
    case text(String)
}

func check(p: Permissions, v: Value) -> Result<String, ComponentError<UInt32>>
```

Resources, and the `own` and `borrow` handles to them, are not supported.
