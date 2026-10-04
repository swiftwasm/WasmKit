# Swift to WIT mapping

Which Swift declarations the extractor exports, and how their types are represented in WIT.

## Overview

The extractor exports only declarations marked with `@WIT`. It exports these kinds of declaration:

| Swift declaration | WIT definition |
| --- | --- |
| `struct` | `record` with a field for each `public` stored property |
| `enum` without associated values | `enum` |
| `enum` with associated values | `variant` |
| Top-level `func` | `func` |

Marking any other declaration, such as a class, an actor, a protocol, a type alias or a method, produces a warning, and the declaration is skipped. An enum without cases is skipped silently, since it is usually a namespace.

```swift
@WIT
public struct Rectangle {
    public var origin: Point
    public var width: UInt32
    public var height: UInt32
    var cachedArea: UInt64?       // not public: skipped
    public static let unit = 1    // static: skipped
}

@WIT
public enum Shape {
    case rectangle(Rectangle)
    case polygon([Point])
}

@WIT
public func doubledArea(shape: Shape) -> UInt64 { ... }
```

```wit
record rectangle {
    origin: point,
    width: u32,
    height: u32,
}

variant shape {
    rectangle(rectangle),
    polygon(list<point>),
}

doubled-area: func(shape: shape) -> u64;
```

A record contains every `public` stored property of the struct, including ones not marked with `@WIT`. Computed properties, and properties that are not `public`, are left out.

### Names

Names are converted to WIT's kebab case. For example, `doubledArea` becomes `doubled-area`, `memberB` becomes `member-B`, `CrossModuleAPI` becomes `cross-module-API`, and `HTTPServer` becomes `H-T-T-P-server`. Different Swift names can convert to the same WIT name. A name that is a WIT keyword, such as `type` or `record`, is escaped with `%`, as in `%type`.

A nested type is named after the types that contain it, whether or not they are marked: `Outer.Inner` becomes `outer-inner`.

All types and functions in the interface share one namespace. If two declarations convert to the same WIT name, the extractor keeps the one that comes first, types before functions, and skips the rest with a warning.

A parameter without a name, such as `_ value: Int`, is named `a`, `b`, `c` and so on in WIT, in order.

### Types

| Swift type | WIT type |
| --- | --- |
| `Bool` | `bool` |
| `UInt8`, `UInt16`, `UInt32`, `UInt64` | `u8`, `u16`, `u32`, `u64` |
| `Int8`, `Int16`, `Int32`, `Int64` | `s8`, `s16`, `s32`, `s64` |
| `UInt`, `Int` | `u64`, `s64` |
| `Float`, `Double` | `f32`, `f64` |
| `String` | `string` |
| `T?`, `Optional<T>` | `option<T>` |
| `[T]`, `Array<T>` | `list<T>` |
| `[K: V]`, `Dictionary<K, V>` | `list<tuple<K, V>>` |
| `(A, B)` | `tuple<A, B>` |
| A type marked with `@WIT` | The WIT definition of that type |
| A type alias | The WIT type of its underlying type |

`Int` and `UInt` map to 64-bit types because WIT has no integer type whose width depends on the platform.

An enum case with several associated values has a `tuple` payload, and labels on the values are dropped:

```swift
case rectangle(origin: Point, width: UInt32, height: UInt32)
```

```wit
rectangle(tuple<point, u32, u32>),
```

A function returning a tuple returns a single WIT `tuple`, because a WIT function has at most one result. A function returning `Void` has no result.

### Unsupported types

The extractor can't represent other types, including types from the standard library or Foundation that aren't listed above and types from the module that aren't marked with `@WIT`. When a declaration uses one, the extractor skips the smallest part that contains it and reports a warning:

- For a record field, it skips the field.
- For an enum case, it keeps the case and skips its payload, so the WIT cases still line up with the Swift cases.
- For a function parameter or result, it skips the whole function.

### Types from other modules

A `@WIT` declaration can also use types declared in a module that the target depends on, even though that module can't use `@WIT` on them. The extractor adds the definitions of those types, and of the types they use in turn, to the same interface.

A type from another module is added only if it is `public`. A struct also needs a `public` initializer whose argument labels match its stored properties in order, because the export shim can't use the implicit memberwise initializer from another module:

```swift
// In the module ExternalLib
public struct External {
    public var label: String

    public init(label: String) {
        self.label = label
    }
}
```

```swift
// In the module being extracted
import ExternalLib
import WITMarker

@WIT
public struct UsesExternal {
    public var size: Int
    public var ext: External
}
```

```wit
interface cross-module-API {
    record uses-external {
        size: s64,
        ext: external,
    }

    record external {
        label: string,
    }
}
```

If a type from a dependency has the same name as one in the module being extracted, the type from the module being extracted wins.
