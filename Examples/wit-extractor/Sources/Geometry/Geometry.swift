import WITMarker

/// Exported as a WIT `record`. Every public stored property becomes a field.
@WIT
public struct Point {
    public var x: Int32
    public var y: Int32

    public init(x: Int32, y: Int32) {
        self.x = x
        self.y = y
    }
}

@WIT
public struct Rectangle {
    public var origin: Point
    public var width: UInt32
    public var height: UInt32

    public init(origin: Point, width: UInt32, height: UInt32) {
        self.origin = origin
        self.width = width
        self.height = height
    }
}

/// An enum with payloads is exported as a WIT `variant`.
@WIT
public enum Shape {
    case rectangle(Rectangle)
    case polygon([Point])
}

/// An enum without payloads is exported as a WIT `enum`.
@WIT
public enum Unit {
    case millimeters
    case inches
}

/// A top-level function is exported as a WIT `func`.
@WIT
public func doubledArea(shape: Shape) -> UInt64 {
    switch shape {
    case .rectangle(let rectangle):
        return 2 * UInt64(rectangle.width) * UInt64(rectangle.height)
    case .polygon(let points):
        // Shoelace formula, kept in integers by not halving the sum.
        var sum: Int64 = 0
        for (a, b) in zip(points, points.dropFirst() + points.prefix(1)) {
            sum += Int64(a.x) * Int64(b.y) - Int64(b.x) * Int64(a.y)
        }
        return sum.magnitude
    }
}

@WIT
public func describe(shape: Shape, unit: Unit?) -> String {
    let suffix: String
    switch unit {
    case .millimeters: suffix = " mm²"
    case .inches: suffix = " in²"
    case nil: suffix = ""
    }
    return "doubled area: \(doubledArea(shape: shape))\(suffix)"
}

/// Classes cannot be exported: the extractor skips this one with a warning.
@WIT
public final class Canvas {
    public var shapes: [Shape] = []
}
