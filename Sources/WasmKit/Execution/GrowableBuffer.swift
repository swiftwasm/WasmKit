/// A growable array with one owner. It reads and writes its elements in place, without
/// the reference counting and uniqueness checks of `Array`, which the translator would
/// otherwise pay for every operator.
///
/// It uses unsafe pointers because the standard library has no such type. Indices and
/// counts are checked, as in `Array`.
struct GrowableBuffer<Element>: ~Copyable {
    /// The first ``count`` elements are initialized.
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
            precondition(index >= 0 && index < count, "Index out of range")
            yield base[index]
        }
        _modify {
            precondition(index >= 0 && index < count, "Index out of range")
            yield &base[index]
        }
    }

    @inline(__always)
    mutating func append(_ element: Element) {
        if _slowPath(count == capacity) { grow(toFit: count + 1) }
        (base + count).initialize(to: element)
        count += 1
    }

    /// Appends as many elements as `body` says it initialized, in order, of the
    /// `maxCount` uninitialized ones it is given.
    ///
    /// `body` must not write outside of the buffer it is given: only debug builds check
    /// its writes. The count it returns is always checked, but only afterwards.
    @inline(__always)
    mutating func append(maxCount: Int, _ body: (UnsafeMutableBufferPointer<Element>) -> Int) {
        if _slowPath(capacity - count < maxCount) { grow(toFit: count + maxCount) }
        let appended = body(UnsafeMutableBufferPointer(start: base + count, count: maxCount))
        precondition(appended >= 0 && appended <= maxCount, "More elements appended than reserved")
        count += appended
    }

    @inline(__always)
    mutating func popLast() -> Element? {
        guard count > 0 else { return nil }
        count -= 1
        return (base + count).move()
    }

    /// Removes the elements from `newCount` on.
    mutating func truncate(to newCount: Int) {
        precondition(newCount >= 0 && newCount <= count, "Index out of range")
        (base + newCount).deinitialize(count: count - newCount)
        count = newCount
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
