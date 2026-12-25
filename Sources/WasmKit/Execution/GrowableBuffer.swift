/// A growable array for one owner, which reads and writes its elements without
/// reference counting, uniqueness checks or exclusivity checks.
///
/// Indices are checked, as in `Array`.
struct GrowableBuffer<Element>: ~Copyable {
    private var base: UnsafeMutablePointer<Element>
    private var capacity: Int
    private(set) var count = 0

    init(capacity: Int = 16) {
        self.capacity = max(capacity, 1)
        self.base = .allocate(capacity: self.capacity)
    }

    deinit {
        base.deinitialize(count: count)
        base.deallocate()
    }

    var isEmpty: Bool { count == 0 }

    @inline(__always)
    subscript(index: Int) -> Element {
        _read {
            precondition(UInt(bitPattern: index) < UInt(bitPattern: count), "Index out of range")
            yield base[index]
        }
        _modify {
            precondition(UInt(bitPattern: index) < UInt(bitPattern: count), "Index out of range")
            yield &base[index]
        }
    }

    var last: Element? {
        @inline(__always) get { count > 0 ? base[count - 1] : nil }
    }

    @inline(__always)
    mutating func append(_ element: Element) {
        if _slowPath(count == capacity) { grow(toFit: count + 1) }
        (base + count).initialize(to: element)
        count += 1
    }

    @inline(__always)
    mutating func popLast() -> Element? {
        guard count > 0 else { return nil }
        count -= 1
        return (base + count).move()
    }

    /// Drops the elements from `newCount` on.
    @inline(__always)
    mutating func truncate(to newCount: Int) {
        precondition(newCount >= 0 && newCount <= count, "Index out of range")
        (base + newCount).deinitialize(count: count - newCount)
        count = newCount
    }

    /// Appends up to `maxCount` elements by having `body` initialize them in order
    /// from the pointer it is given. It returns how many it initialized.
    @inline(__always)
    mutating func append(maxCount: Int, _ body: (UnsafeMutablePointer<Element>) -> Int) {
        if _slowPath(capacity - count < maxCount) { grow(toFit: count + maxCount) }
        let appended = body(base + count)
        assert(appended >= 0 && appended <= maxCount)
        count += appended
    }

    @inline(__always)
    mutating func withUnsafeMutableBufferPointer<Result>(_ body: (UnsafeMutableBufferPointer<Element>) -> Result) -> Result {
        body(UnsafeMutableBufferPointer(start: base, count: count))
    }

    @inline(never)
    private mutating func grow(toFit minimumCapacity: Int) {
        let newCapacity = max(capacity * 2, minimumCapacity)
        let newBase = UnsafeMutablePointer<Element>.allocate(capacity: newCapacity)
        newBase.moveInitialize(from: base, count: count)
        base.deallocate()
        base = newBase
        capacity = newCapacity
    }
}
