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
        self.base = Self.allocate(capacity: self.capacity)
    }

    /// Takes the memory of `spare` when that holds `capacity` elements, and
    /// allocates otherwise. ``recycle(into:)`` gives it back.
    init(reusing spare: inout SpareBuffer, capacity: Int = 16) {
        assert(MemoryLayout<Element>.alignment <= SpareBuffer.alignment)
        let stride = MemoryLayout<Element>.stride
        if let memory = spare.memory, spare.byteCount >= max(capacity, 1) * stride {
            self.capacity = spare.byteCount / stride
            self.base = memory.bindMemory(to: Element.self, capacity: self.capacity)
            spare.memory = nil
            spare.byteCount = 0
        } else {
            self.capacity = max(capacity, 1)
            self.base = Self.allocate(capacity: self.capacity)
        }
    }

    deinit {
        base.deinitialize(count: count)
        UnsafeMutableRawPointer(base).deallocate()
    }

    private static func allocate(capacity: Int) -> UnsafeMutablePointer<Element> {
        UnsafeMutableRawPointer.allocate(
            byteCount: capacity * MemoryLayout<Element>.stride, alignment: max(MemoryLayout<Element>.alignment, SpareBuffer.alignment)
        ).bindMemory(to: Element.self, capacity: capacity)
    }

    /// Ends the buffer and leaves its memory in `spare` for the next one, unless
    /// that already holds more or the memory is too much to keep around.
    consuming func recycle(into spare: inout SpareBuffer) {
        base.deinitialize(count: count)
        let byteCount = capacity * MemoryLayout<Element>.stride
        if byteCount > spare.byteCount && byteCount <= SpareBuffer.maxByteCount {
            spare.memory?.deallocate()
            spare.memory = UnsafeMutableRawPointer(base)
            spare.byteCount = byteCount
        } else {
            UnsafeMutableRawPointer(base).deallocate()
        }
        discard self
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
        let newBase = Self.allocate(capacity: newCapacity)
        newBase.moveInitialize(from: base, count: count)
        UnsafeMutableRawPointer(base).deallocate()
        base = newBase
        capacity = newCapacity
    }
}

/// The memory of a ``GrowableBuffer`` that is not in use, kept by whoever makes
/// one buffer after another for the same purpose, so that each does not
/// allocate, grow and free its own.
struct SpareBuffer: ~Copyable {
    fileprivate var memory: UnsafeMutableRawPointer? = nil
    fileprivate var byteCount = 0

    fileprivate static var alignment: Int { 16 }
    /// Larger buffers are freed instead of kept.
    fileprivate static var maxByteCount: Int { 1 << 20 }

    init() {}

    deinit {
        memory?.deallocate()
    }
}
