import SwiftUI

extension Path {
    /// A closed polygon from dial spec points in the 100-unit square.
    init(dialPolygon points: [[Double]]) {
        self.init()
        addLines(points.map { CGPoint(x: $0[0], y: $0[1]) })
        closeSubpath()
    }

    /// A path from dial spec segments: M, Q, C and Z, as in SVG.
    init(dialSegments segments: [DialSegment]) {
        self.init()
        for segment in segments {
            append(segment)
        }
    }

    private mutating func append(_ segment: DialSegment) {
        let values = segment.points
        func point(_ index: Int) -> CGPoint { CGPoint(x: values[index], y: values[index + 1]) }
        switch segment.verb {
        case "M": move(to: point(0))
        case "Q": addQuadCurve(to: point(2), control: point(0))
        case "C": addCurve(to: point(4), control1: point(0), control2: point(2))
        case "Z": closeSubpath()
        default: assertionFailure("The dial spec uses an unknown path verb: \(segment.verb)")
        }
    }
}

/// Shapes of the dial spec, built once.
enum DialShapes {
    static let peaks = Path(dialPolygon: DialSpec.landPeaks)
    static let iceField = Path(dialPolygon: DialSpec.landIceField)
    static let summit = Path(dialPolygon: DialSpec.landSummit)
    static let valley = Path(dialPolygon: DialSpec.landValley)
    static let foothills = Path(dialPolygon: DialSpec.landFoothills)
    static let cloudsWest = Path(dialSegments: DialSpec.cloudsWest)
    static let cloudsEast = Path(dialSegments: DialSpec.cloudsEast)
    static let moon = Path(dialSegments: DialSpec.lightMoon)

    static func disk(radius: Double) -> Path {
        Path(ellipseIn: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2))
    }
}
