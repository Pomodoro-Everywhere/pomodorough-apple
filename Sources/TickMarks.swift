import SwiftUI

/// The dial spec's minute ticks, scaled from the 100-unit square to the rect.
struct TickMarks: Shape {
    /// One tick per started minute of the displayed timer.
    var count: Int = 60
    /// Nil draws every tick; true only the ticks over land; false only those over the sky.
    var overLand: Bool?

    struct Tick: Equatable {
        let inner: CGPoint
        let outer: CGPoint
        let overLand: Bool
    }

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / 100
        var path = Path()
        for tick in Self.ticks(count: count) where overLand == nil || tick.overLand == overLand {
            path.move(to: tick.inner)
            path.addLine(to: tick.outer)
        }
        let origin = CGAffineTransform(translationX: rect.midX - 50 * scale, y: rect.midY - 50 * scale)
        return path.applying(origin.scaledBy(x: scale, y: scale))
    }

    /// Ticks start at the top and run clockwise, in the 100-unit square.
    static func ticks(count: Int) -> [Tick] {
        let total = max(1, count)
        let outer = DialSpec.ticksOuterRadius
        let center = CGPoint(x: DialSpec.orbitCenterX, y: DialSpec.orbitCenterY)
        return (0..<total).map { index in
            let angle = Double(index) * .pi * 2 / Double(total) - .pi / 2
            let major = index.isMultiple(of: Int(DialSpec.ticksMajorEvery))
            let inner = outer - (major ? DialSpec.ticksMajorLength : DialSpec.ticksMinorLength)
            func at(_ radius: Double) -> CGPoint {
                CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius)
            }
            let middle = at((inner + outer) / 2)
            let land = middle.y >= DialSpec.ticksLandFromY
                || (middle.x > center.x && middle.y >= DialSpec.ticksEastLandFromY)
            return Tick(inner: at(inner), outer: at(outer), overLand: land)
        }
    }
}
