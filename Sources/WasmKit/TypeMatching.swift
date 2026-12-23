import WasmTypes

// Subtyping between canonical types (see TypeCanonicalization.swift and
// TypeRegistry.swift):
//
// - A numeric or vector type matches only itself.
// - `(ref null? ht1) <: (ref null ht2)` and `(ref ht1) <: (ref ht2)` iff
//   `ht1 <: ht2`; a nullable reference never matches a non-nullable one.
// - Heap types form four hierarchies: `any` (with `eq`, `i31`, `struct`,
//   `array`, the struct and array types, and `none`), `func` (with the
//   function types and `nofunc`), `extern` (with `noextern`) and `exn` (with
//   `noexn`). A concrete type is a subtype of the types it declares as
//   supertypes, directly or not.

extension HeapType {
    /// Subtyping of canonical heap types. Only two different concrete types
    /// need `registry`, to look up their declared supertypes.
    func isSubtype(of other: HeapType, in registry: TypeRegistry) -> Bool {
        if self == other { return true }
        return registry.isSubtype(self, of: other)
    }
}

extension ReferenceType {
    func isSubtype(of other: ReferenceType, in registry: TypeRegistry) -> Bool {
        if self == other { return true }
        guard other.isNullable || !isNullable else { return false }
        return heapType.isSubtype(of: other.heapType, in: registry)
    }
}

extension ValueType {
    /// Whether the type has a default value: zero for numbers and vectors, null
    /// for nullable references.
    var isDefaultable: Bool {
        guard case .ref(let referenceType) = self else { return true }
        return referenceType.isNullable
    }

    func isSubtype(of other: ValueType, in registry: TypeRegistry) -> Bool {
        if self == other { return true }
        guard case .ref(let reference) = self, case .ref(let otherReference) = other else { return false }
        return reference.isSubtype(of: otherReference, in: registry)
    }
}

extension Array where Element == ValueType {
    /// Whether each type is a subtype of the type at the same position in `other`.
    func isSubtype(of other: [ValueType], in registry: TypeRegistry) -> Bool {
        guard count == other.count else { return false }
        return zip(self, other).allSatisfy { $0.isSubtype(of: $1, in: registry) }
    }
}

extension Limits {
    /// Whether a table or memory that is currently `currentSize` units large and was declared with
    /// maximum `max` can be imported where the module declares `demandedMin` and `demandedMax`.
    ///
    /// This is the limits matching rule of the spec: the size is checked against the demanded minimum
    /// since the supplied entity may have grown after it was declared, while the maximum is the declared
    /// one, which never changes.
    static func match(
        demandedMin: UInt64, demandedMax: UInt64?,
        currentSize: UInt64, max: UInt64?
    ) -> Bool {
        guard currentSize >= demandedMin else { return false }
        guard let demandedMax else { return true }
        guard let max else { return false }
        return max <= demandedMax
    }
}
