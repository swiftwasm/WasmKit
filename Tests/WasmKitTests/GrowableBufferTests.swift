import Testing

@testable import WasmKit

@Suite
struct GrowableBufferTests {
    /// Counts its instances, so that a test notices an element that is leaked or released twice.
    private final class Element {
        static nonisolated(unsafe) var liveCount = 0
        let value: Int
        init(_ value: Int) {
            self.value = value
            Self.liveCount += 1
        }
        deinit { Self.liveCount -= 1 }
    }

    private static func values(_ buffer: borrowing GrowableBuffer<Element>) -> [Int] {
        (0..<buffer.count).map { buffer[$0].value }
    }

    // One test, since the count of live elements is shared.
    @Test func ownsItsElements() {
        do {
            var buffer = GrowableBuffer<Element>(capacity: 0)
            let popped = buffer.popLast()?.value
            #expect(popped == nil)
            // Growing moves the elements.
            for value in 0..<100 { buffer.append(Element(value)) }
            #expect(Self.values(buffer) == Array(0..<100))
            #expect(Element.liveCount == 100)

            let last = buffer.popLast()?.value
            #expect(last == 99)
            #expect(Element.liveCount == 99)

            buffer[3] = Element(-3)
            #expect(Element.liveCount == 99)

            buffer.truncate(to: 5)
            #expect(Self.values(buffer) == [0, 1, 2, -3, 4])
            #expect(Element.liveCount == 5)
            buffer.truncate(to: 5)
            #expect(Self.values(buffer).count == 5)

            // The reserved part does not fit, and is not all used.
            buffer.append(maxCount: 1000) { slots in
                #expect(slots.count == 1000)
                for index in 0..<3 { slots.initializeElement(at: index, to: Element(10 + index)) }
                return 3
            }
            #expect(Self.values(buffer) == [0, 1, 2, -3, 4, 10, 11, 12])
            buffer.append(maxCount: 0) { _ in 0 }
            #expect(Self.values(buffer).count == 8)
            #expect(Element.liveCount == 8)

            let values = buffer.withUnsafeMutableBufferPointer { $0.map(\.value) }
            #expect(values == [0, 1, 2, -3, 4, 10, 11, 12])
            #expect(Element.liveCount == 8)
        }
        #expect(Element.liveCount == 0)
    }

    #if os(macOS) || os(Linux)
        @Test func rejectsIndicesOutOfRange() async {
            await #expect(processExitsWith: .failure) {
                let buffer = GrowableBuffer<Int>(capacity: 8)
                _ = buffer[0]
            }
            await #expect(processExitsWith: .failure) {
                var buffer = GrowableBuffer<Int>(capacity: 8)
                buffer.append(1)
                buffer[-1] = 2
            }
            await #expect(processExitsWith: .failure) {
                var buffer = GrowableBuffer<Int>(capacity: 8)
                buffer.truncate(to: 1)
            }
            await #expect(processExitsWith: .failure) {
                var buffer = GrowableBuffer<Int>(capacity: 8)
                buffer.append(maxCount: 2) { _ in 3 }
            }
        }
    #endif
}
