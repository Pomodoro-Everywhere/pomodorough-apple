import XCTest
import UIKit

/// Rendered contrast of one on-screen element: the most common sRGB colour in
/// the centre of its frame is the fill, and the colour with the highest
/// contrast against the fill that covers more than `minimumPixels` is the
/// foreground. Antialiased edge pixels never reach the threshold.
struct RenderedContrast {
    let fill: UInt32
    let foreground: UInt32
    let ratio: Double
    let receipt: String

    @MainActor
    static func measure(
        _ element: XCUIElement,
        in app: XCUIApplication,
        inset: CGFloat = 0.2,
        minimumPixels: Int = 30
    ) throws -> RenderedContrast {
        let frame = element.frame
        let appFrame = app.frame
        XCTAssertTrue(appFrame.contains(frame), "\(element) is fully on screen")
        let image = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage)
        let scale = CGFloat(image.width) / appFrame.width
        let crop = CGRect(x: frame.minX * scale, y: frame.minY * scale,
            width: frame.width * scale, height: frame.height * scale).integral
        let sample = crop.insetBy(dx: crop.width * inset, dy: crop.height * inset).integral
        let colors = try histogram(try XCTUnwrap(image.cropping(to: sample)))
            .sorted { $0.value > $1.value }
        let fill = try XCTUnwrap(colors.first)
        var best = (rgb: fill.key, ratio: 1.0)
        for candidate in colors.dropFirst() where candidate.value > minimumPixels {
            let ratio = contrast(fill.key, candidate.key)
            if ratio > best.ratio { best = (candidate.key, ratio) }
        }
        let receipt = "frame=\(frame) sample=\(sample) fill=\(String(fill.key, radix: 16)) "
            + "foreground=\(String(best.rgb, radix: 16)) contrast=\(best.ratio)"
        return RenderedContrast(fill: fill.key, foreground: best.rgb, ratio: best.ratio, receipt: receipt)
    }

    static func contrast(_ first: UInt32, _ second: UInt32) -> Double {
        let ordered = [luminance(first), luminance(second)].sorted()
        return (ordered[1] + 0.05) / (ordered[0] + 0.05)
    }

    static func luminance(_ rgb: UInt32) -> Double {
        let channels = [Double((rgb >> 16) & 255), Double((rgb >> 8) & 255), Double(rgb & 255)]
        let linear = channels.map { channel in
            let value = channel / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
    }

    private static func histogram(_ image: CGImage) throws -> [UInt32: Int] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        try bytes.withUnsafeMutableBytes { storage in
            let context = try XCTUnwrap(CGContext(data: storage.baseAddress,
                width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        var histogram: [UInt32: Int] = [:]
        for offset in stride(from: 0, to: bytes.count, by: 4) {
            let rgb = UInt32(bytes[offset]) << 16 | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2])
            histogram[rgb, default: 0] += 1
        }
        return histogram
    }
}

/// Reads screenshot pixels inside a frame, given in app points, against a
/// colour predicate on 0...255 sRGB channels.
enum RenderedPixels {
    /// One horizontal run of pixel columns that each hold a matching pixel.
    /// Width and height count pixels; `span` gives its columns in app points.
    struct ColumnRun {
        let width: Int
        let height: Int
        let span: ClosedRange<CGFloat>
    }

    @MainActor
    static func count(
        in frame: CGRect,
        of screenshot: XCUIScreenshot,
        app: XCUIApplication,
        matching predicate: (Int, Int, Int) -> Bool
    ) throws -> Int {
        let region = try sRGBBytes(in: frame, of: screenshot, app: app)
        return stride(from: 0, to: region.bytes.count, by: 4).count { offset in
            predicate(Int(region.bytes[offset]), Int(region.bytes[offset + 1]), Int(region.bytes[offset + 2]))
        }
    }

    /// Runs of neighbouring pixel columns that hold matching pixels, left to
    /// right. A monospaced label draws one run per letter.
    @MainActor
    static func columnRuns(
        in frame: CGRect,
        of screenshot: XCUIScreenshot,
        app: XCUIApplication,
        matching predicate: (Int, Int, Int) -> Bool
    ) throws -> [ColumnRun] {
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let appFrame = app.frame
        let scale = CGFloat(image.width) / appFrame.width
        let region = try sRGBBytes(in: frame, of: image, scale: scale)
        let rowCount = region.bytes.count / (region.width * 4)
        let origin = (frame.minX * scale).rounded(.down)
        var runs: [ColumnRun] = []
        var current: (width: Int, top: Int, bottom: Int)?
        func close(_ run: (width: Int, top: Int, bottom: Int), before column: Int) {
            let span = (origin + CGFloat(column - run.width)) / scale...(origin + CGFloat(column)) / scale
            runs.append(ColumnRun(width: run.width, height: run.bottom - run.top + 1, span: span))
        }
        for column in 0..<region.width {
            let rows = (0..<rowCount).filter { row in
                let offset = (row * region.width + column) * 4
                return predicate(Int(region.bytes[offset]), Int(region.bytes[offset + 1]), Int(region.bytes[offset + 2]))
            }
            if let top = rows.first, let bottom = rows.last {
                current = ((current?.width ?? 0) + 1, min(current?.top ?? top, top), max(current?.bottom ?? bottom, bottom))
            } else if let run = current {
                close(run, before: column)
                current = nil
            }
        }
        if let run = current { close(run, before: region.width) }
        return runs
    }

    /// Runs of neighbouring pixel rows that hold matching pixels, top to
    /// bottom, as app-point spans. Each line of a label draws one run.
    @MainActor
    static func rowBands(
        in frame: CGRect,
        of screenshot: XCUIScreenshot,
        app: XCUIApplication,
        matching predicate: (Int, Int, Int) -> Bool
    ) throws -> [ClosedRange<CGFloat>] {
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let appFrame = app.frame
        let scale = CGFloat(image.width) / appFrame.width
        let region = try sRGBBytes(in: frame, of: image, scale: scale)
        let rowCount = region.bytes.count / (region.width * 4)
        let origin = (frame.minY * scale).rounded(.down)
        var bands: [ClosedRange<CGFloat>] = []
        var start: Int?
        for row in 0...rowCount {
            let hit = row < rowCount && (0..<region.width).contains { column in
                let offset = (row * region.width + column) * 4
                return predicate(Int(region.bytes[offset]), Int(region.bytes[offset + 1]), Int(region.bytes[offset + 2]))
            }
            if hit, start == nil { start = row }
            if !hit, let first = start {
                bands.append((origin + CGFloat(first)) / scale...(origin + CGFloat(row)) / scale)
                start = nil
            }
        }
        return bands
    }

    /// The drawn rectangle of a filled bar, in app points: the outermost
    /// matching pixels on the row through `y`, then the matching run up and
    /// down a column 6% inside the leading end, clear of the corner radius.
    /// A centred label breaks the row but not its outermost ends.
    @MainActor
    static func bar(
        throughY y: CGFloat,
        of screenshot: XCUIScreenshot,
        app: XCUIApplication,
        matching predicate: (Int, Int, Int) -> Bool
    ) throws -> CGRect? {
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let appFrame = app.frame
        let scale = CGFloat(image.width) / appFrame.width
        let runs = try rowRuns(
            atY: y, from: appFrame.minX, to: appFrame.maxX,
            of: image, scale: scale, matching: predicate
        )
        guard let minX = runs.first?.lowerBound, let maxX = runs.last?.upperBound else { return nil }
        let column = minX + (maxX - minX) * 0.06
        guard let rows = try columnRun(
            atX: column, throughY: y, in: appFrame,
            of: image, scale: scale, matching: predicate
        ) else {
            return nil
        }
        return CGRect(x: minX, y: rows.lowerBound, width: maxX - minX, height: rows.upperBound - rows.lowerBound)
    }

    /// Runs of neighbouring matching pixels along the row through `y`,
    /// between `minX` and `maxX`, left to right, as app-point spans.
    @MainActor
    static func rowRuns(
        atY y: CGFloat,
        from minX: CGFloat,
        to maxX: CGFloat,
        of screenshot: XCUIScreenshot,
        app: XCUIApplication,
        matching predicate: (Int, Int, Int) -> Bool
    ) throws -> [ClosedRange<CGFloat>] {
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let scale = CGFloat(image.width) / app.frame.width
        return try rowRuns(atY: y, from: minX, to: maxX, of: image, scale: scale, matching: predicate)
    }

    private static func rowRuns(
        atY y: CGFloat,
        from minX: CGFloat,
        to maxX: CGFloat,
        of image: CGImage,
        scale: CGFloat,
        matching predicate: (Int, Int, Int) -> Bool
    ) throws -> [ClosedRange<CGFloat>] {
        let strip = CGRect(x: minX, y: y, width: maxX - minX, height: 0.5 / scale)
        let region = try sRGBBytes(in: strip, of: image, scale: scale)
        let origin = (minX * scale).rounded(.down)
        var runs: [ClosedRange<CGFloat>] = []
        var start: Int?
        for column in 0...region.width {
            let offset = column * 4
            let hit = column < region.width
                && predicate(Int(region.bytes[offset]), Int(region.bytes[offset + 1]), Int(region.bytes[offset + 2]))
            if hit, start == nil { start = column }
            if !hit, let first = start {
                runs.append((origin + CGFloat(first)) / scale...(origin + CGFloat(column)) / scale)
                start = nil
            }
        }
        return runs
    }

    /// The run of matching pixels up and down the column through `x` that
    /// holds the pixel at `y`, as an app-point span; nil when that pixel
    /// does not match.
    @MainActor
    static func columnRun(
        atX x: CGFloat,
        throughY y: CGFloat,
        of screenshot: XCUIScreenshot,
        app: XCUIApplication,
        matching predicate: (Int, Int, Int) -> Bool
    ) throws -> ClosedRange<CGFloat>? {
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let appFrame = app.frame
        let scale = CGFloat(image.width) / appFrame.width
        return try columnRun(atX: x, throughY: y, in: appFrame, of: image, scale: scale, matching: predicate)
    }

    private static func columnRun(
        atX x: CGFloat,
        throughY y: CGFloat,
        in appFrame: CGRect,
        of image: CGImage,
        scale: CGFloat,
        matching predicate: (Int, Int, Int) -> Bool
    ) throws -> ClosedRange<CGFloat>? {
        let strip = CGRect(x: x, y: appFrame.minY, width: 0.5 / scale, height: appFrame.height)
        let region = try sRGBBytes(in: strip, of: image, scale: scale)
        let rowCount = region.bytes.count / (region.width * 4)
        let origin = (appFrame.minY * scale).rounded(.down)
        func hit(_ row: Int) -> Bool {
            guard row >= 0, row < rowCount else { return false }
            let offset = row * region.width * 4
            return predicate(Int(region.bytes[offset]), Int(region.bytes[offset + 1]), Int(region.bytes[offset + 2]))
        }
        let seed = Int((y * scale).rounded(.down) - origin)
        guard hit(seed) else { return nil }
        var top = seed, bottom = seed
        while hit(top - 1) { top -= 1 }
        while hit(bottom + 1) { bottom += 1 }
        return (origin + CGFloat(top)) / scale...(origin + CGFloat(bottom + 1)) / scale
    }

    @MainActor
    private static func sRGBBytes(
        in frame: CGRect,
        of screenshot: XCUIScreenshot,
        app: XCUIApplication
    ) throws -> (bytes: [UInt8], width: Int) {
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let scale = CGFloat(image.width) / app.frame.width
        return try sRGBBytes(in: frame, of: image, scale: scale)
    }

    private static func sRGBBytes(
        in frame: CGRect,
        of image: CGImage,
        scale: CGFloat
    ) throws -> (bytes: [UInt8], width: Int) {
        let crop = CGRect(x: frame.minX * scale, y: frame.minY * scale,
            width: frame.width * scale, height: frame.height * scale).integral
        let region = try XCTUnwrap(image.cropping(to: crop))
        var bytes = [UInt8](repeating: 0, count: region.width * region.height * 4)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        try bytes.withUnsafeMutableBytes { storage in
            let context = try XCTUnwrap(CGContext(data: storage.baseAddress,
                width: region.width, height: region.height, bitsPerComponent: 8,
                bytesPerRow: region.width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(region, in: CGRect(x: 0, y: 0, width: region.width, height: region.height))
        }
        return (bytes, region.width)
    }
}
