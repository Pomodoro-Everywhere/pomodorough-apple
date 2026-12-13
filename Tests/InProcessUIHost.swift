#if os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Pomodorough

/// Rendered snapshot of a SwiftUI view hosted inside a real `UIWindow` via
/// `UIHostingController`, together with pre-decoded sRGB pixels, drawn text strings,
/// and UIKit text-input frames.
struct RenderedViewSnapshot {
    let image: CGImage
    let srgbBytes: [UInt8]
    let pixelWidth: Int
    let pixelHeight: Int
    let bounds: CGRect
    let scale: CGFloat
    let drawnTexts: [String]
    let textFieldFrames: [CGRect]
}

/// In-process SwiftUI layout and sRGB pixel rendering harness backed by a real
/// `UIWindow` and `UIHostingController` (same engine as `HistoryRowStatusLineTests`
/// and `LargeTextWordBreakTests`).
@MainActor
enum InProcessUIHost {
    static let portraitPhone = CGSize(width: 393, height: 852)
    static let landscapePhone = CGSize(width: 852, height: 393)
    static let compactSEPortrait = CGSize(width: 375, height: 667)

    static func makeModel(
        tasks: [String] = [],
        selectedTaskIndex: Int? = nil,
        history: [HistoryItem] = [],
        replicationMode: ReplicationMode = .centralized,
        conflictMessage: String? = nil,
        runningFocus: Bool = false
    ) throws -> AppModel {
        let suiteName = "PomodoroughInProcessUI.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.set(true, forKey: "permission-introduction-completed-v1")
        defaults.set(replicationMode.rawValue, forKey: "replication-mode-v1")
        var state = PersistedTimerState.fresh()
        let focusTasks = tasks.compactMap { FocusTask(title: $0) }
        state.tasks = focusTasks
        state.knownTasks = focusTasks
        if let selectedTaskIndex, focusTasks.indices.contains(selectedTaskIndex) {
            state.selectedTaskID = focusTasks[selectedTaskIndex].id
            state.canonicalSelectedTask = CanonicalSelectedTask(taskID: focusTasks[selectedTaskIndex].id)
        }
        state.history = history
        defaults.set(try JSONEncoder.api.encode(state), forKey: "timer-state-v2")
        let roomURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inprocess-room-\(UUID().uuidString).json")
        let roomStore = IrohRoomStore(fileURL: roomURL, secretStore: PreviewRoomSecretStore())
        let model = AppModel(
            api: APIClient(keychain: PreviewTokenStore()),
            defaults: defaults,
            roomStore: roomStore,
            endpointKeyStore: PreviewEndpointKeyStore(),
            alarmScheduler: RecordingAlarmScheduler(),
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            retryDelay: .seconds(60)
        )
        if let conflictMessage {
            model.presentUITestConflictIfRequested(
                environment: [AppModel.uiTestConflictEnvironmentKey: conflictMessage]
            )
        }
        if runningFocus { model.start() }
        return model
    }

    static func makeHistoryItem(
        task: FocusTask? = nil,
        index: Int = 0,
        status: CanonicalTimerStatus = .completed,
        durationMinutes: Int = 25,
        elapsedMinutes: Int? = 25,
        completedAgoMinutes: Int = 5
    ) -> HistoryItem {
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        return HistoryItem(
            id: "inprocess-history-\(index)",
            timerId: "inprocess-timer-\(index)",
            commandId: nil,
            taskId: task?.id.uuidString,
            phase: .focus,
            status: status.rawValue,
            plannedDurationMs: Int64(durationMinutes * 60_000),
            completedAt: now.addingTimeInterval(-Double(completedAgoMinutes * 60)),
            endedAt: nil,
            elapsedMs: elapsedMinutes.map { Int64($0 * 60_000) }
        )
    }

    static func fittingSize<V: View>(
        _ view: V,
        width: CGFloat = .greatestFiniteMagnitude,
        dynamicType: DynamicTypeSize = .large,
        horizontalSizeClass: UserInterfaceSizeClass = .compact
    ) -> CGSize {
        let hosted = view
            .environment(\.dynamicTypeSize, dynamicType)
            .environment(\.horizontalSizeClass, horizontalSizeClass)
        let host = UIHostingController(rootView: hosted)
        return host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
    }

    static func render<V: View>(
        _ view: V,
        size: CGSize = portraitPhone,
        dynamicType: DynamicTypeSize = .large,
        style: UIUserInterfaceStyle = .dark,
        layoutDirection: LayoutDirection = .leftToRight,
        scale: CGFloat = 1
    ) throws -> RenderedViewSnapshot {
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let window = UIWindow(windowScene: scene)
        let textLog = RenderedTextCollector()
        window.overrideUserInterfaceStyle = style
        window.frame = CGRect(origin: .zero, size: size)
        let hosted = view
            .textRenderer(RenderedTextProbe(collector: textLog))
            .environment(\.dynamicTypeSize, dynamicType)
            .environment(\.layoutDirection, layoutDirection)
        let controller = UIHostingController(rootView: hosted)
        controller.overrideUserInterfaceStyle = style
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        format.preferredRange = .standard
        let uiImage = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let cgImage = try #require(uiImage.cgImage)
        let srgbBytes = try decodeSRGBBytes(of: cgImage)
        var textFields: [CGRect] = []
        collectTextFields(in: window, root: window, into: &textFields)
        let actualScale = CGFloat(cgImage.width) / window.bounds.width
        return RenderedViewSnapshot(
            image: cgImage,
            srgbBytes: srgbBytes,
            pixelWidth: cgImage.width,
            pixelHeight: cgImage.height,
            bounds: window.bounds,
            scale: actualScale,
            drawnTexts: textLog.texts,
            textFieldFrames: textFields
        )
    }

    private static func decodeSRGBBytes(of image: CGImage) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        try bytes.withUnsafeMutableBytes { storage in
            let context = try #require(CGContext(
                data: storage.baseAddress,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: image.width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes
    }

    private static func collectTextFields(in view: UIView, root: UIWindow, into frames: inout [CGRect]) {
        if view is UITextField || view is UITextView {
            frames.append(view.convert(view.bounds, to: root))
        }
        for subview in view.subviews {
            collectTextFields(in: subview, root: root, into: &frames)
        }
    }
}

private final class RenderedTextCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    var texts: [String] { lock.withLock { items } }
    func append(_ value: String) { lock.withLock { items.append(value) } }
}

private struct RenderedTextProbe: TextRenderer {
    let collector: RenderedTextCollector
    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        let count = layout.reduce(0) { sum, line in sum + line.flatMap(\.characterIndices).count }
        collector.append("len:\(count)")
        for line in layout { context.draw(line) }
    }
}

/// Pure sRGB pixel analysis over an in-process `RenderedViewSnapshot`.
enum RenderedImagePixels {
    struct ContrastResult {
        let fill: UInt32
        let foreground: UInt32
        let ratio: Double
        let receipt: String
    }

    struct ColumnRun {
        let width: Int
        let height: Int
        let span: ClosedRange<CGFloat>
    }

    private struct PixelRegion {
        let x0: Int
        let y0: Int
        let x1: Int
        let y1: Int
        let strideWidth: Int
    }

    static func measureContrast(
        in frame: CGRect,
        of snapshot: RenderedViewSnapshot,
        inset: CGFloat = 0.2,
        minimumPixels: Int = 30
    ) throws -> ContrastResult {
        let sample = frame.insetBy(dx: frame.width * inset, dy: frame.height * inset)
        let region = pixelRegion(in: sample, of: snapshot)
        var histogram: [UInt32: Int] = [:]
        snapshot.srgbBytes.withUnsafeBufferPointer { buffer in
            for row in region.y0..<region.y1 {
                let rowBase = row * region.strideWidth
                for col in region.x0..<region.x1 {
                    let offset = (rowBase + col) * 4
                    let rgb = UInt32(buffer[offset]) << 16
                        | UInt32(buffer[offset + 1]) << 8
                        | UInt32(buffer[offset + 2])
                    histogram[rgb, default: 0] += 1
                }
            }
        }
        let colors = histogram.sorted { $0.value > $1.value }
        let fill = try #require(colors.first)
        var best = (rgb: fill.key, ratio: 1.0)
        for candidate in colors.dropFirst() where candidate.value > minimumPixels {
            let ratio = contrastRatio(fill.key, candidate.key)
            if ratio > best.ratio { best = (candidate.key, ratio) }
        }
        let receipt = "frame=\(frame) fill=\(String(fill.key, radix: 16)) fg=\(String(best.rgb, radix: 16)) ratio=\(best.ratio)"
        return ContrastResult(fill: fill.key, foreground: best.rgb, ratio: best.ratio, receipt: receipt)
    }

    static func bounds(
        in frame: CGRect,
        of snapshot: RenderedViewSnapshot,
        matching predicate: (Int, Int, Int) -> Bool
    ) throws -> CGRect? {
        let region = pixelRegion(in: frame, of: snapshot)
        var minCol = Int.max
        var maxCol = Int.min
        var minRow = Int.max
        var maxRow = Int.min
        snapshot.srgbBytes.withUnsafeBufferPointer { buffer in
            for row in region.y0..<region.y1 {
                let rowBase = row * region.strideWidth
                for col in region.x0..<region.x1 {
                    let offset = (rowBase + col) * 4
                    guard predicate(Int(buffer[offset]), Int(buffer[offset + 1]), Int(buffer[offset + 2])) else { continue }
                    if col < minCol { minCol = col }
                    if col > maxCol { maxCol = col }
                    if row < minRow { minRow = row }
                    if row > maxRow { maxRow = row }
                }
            }
        }
        guard minCol <= maxCol, minRow <= maxRow else { return nil }
        return CGRect(
            x: CGFloat(minCol) / snapshot.scale,
            y: CGFloat(minRow) / snapshot.scale,
            width: CGFloat(maxCol - minCol + 1) / snapshot.scale,
            height: CGFloat(maxRow - minRow + 1) / snapshot.scale
        )
    }

    static func count(
        in frame: CGRect,
        of snapshot: RenderedViewSnapshot,
        matching predicate: (Int, Int, Int) -> Bool
    ) throws -> Int {
        let region = pixelRegion(in: frame, of: snapshot)
        var matched = 0
        snapshot.srgbBytes.withUnsafeBufferPointer { buffer in
            for row in region.y0..<region.y1 {
                let rowBase = row * region.strideWidth
                for col in region.x0..<region.x1 {
                    let offset = (rowBase + col) * 4
                    if predicate(Int(buffer[offset]), Int(buffer[offset + 1]), Int(buffer[offset + 2])) {
                        matched += 1
                    }
                }
            }
        }
        return matched
    }

    static func columnRuns(
        in frame: CGRect,
        of snapshot: RenderedViewSnapshot,
        matching predicate: (Int, Int, Int) -> Bool
    ) throws -> [ColumnRun] {
        let region = pixelRegion(in: frame, of: snapshot)
        var runs: [ColumnRun] = []
        var current: (width: Int, top: Int, bottom: Int)?
        func close(_ run: (width: Int, top: Int, bottom: Int), before col: Int) {
            let lower = CGFloat(col - run.width) / snapshot.scale
            let upper = CGFloat(col) / snapshot.scale
            runs.append(ColumnRun(width: run.width, height: run.bottom - run.top + 1, span: lower...upper))
        }
        snapshot.srgbBytes.withUnsafeBufferPointer { buffer in
            for col in region.x0..<region.x1 {
                var top: Int?
                var bottom: Int?
                for row in region.y0..<region.y1 {
                    let offset = (row * region.strideWidth + col) * 4
                    if predicate(Int(buffer[offset]), Int(buffer[offset + 1]), Int(buffer[offset + 2])) {
                        top = top ?? row
                        bottom = row
                    }
                }
                if let top, let bottom {
                    current = ((current?.width ?? 0) + 1, min(current?.top ?? top, top), max(current?.bottom ?? bottom, bottom))
                } else if let run = current {
                    close(run, before: col)
                    current = nil
                }
            }
        }
        if let run = current { close(run, before: region.x1) }
        return runs
    }

    static func rowBands(
        in frame: CGRect,
        of snapshot: RenderedViewSnapshot,
        matching predicate: (Int, Int, Int) -> Bool
    ) throws -> [ClosedRange<CGFloat>] {
        let region = pixelRegion(in: frame, of: snapshot)
        var bands: [ClosedRange<CGFloat>] = []
        var start: Int?
        snapshot.srgbBytes.withUnsafeBufferPointer { buffer in
            for row in region.y0...region.y1 {
                var hit = false
                if row < region.y1 {
                    let rowBase = row * region.strideWidth
                    for col in region.x0..<region.x1 {
                        let offset = (rowBase + col) * 4
                        if predicate(Int(buffer[offset]), Int(buffer[offset + 1]), Int(buffer[offset + 2])) {
                            hit = true
                            break
                        }
                    }
                }
                if hit, start == nil { start = row }
                if !hit, let first = start {
                    bands.append(CGFloat(first) / snapshot.scale...CGFloat(row) / snapshot.scale)
                    start = nil
                }
            }
        }
        return bands
    }

    static func contrastRatio(_ first: UInt32, _ second: UInt32) -> Double {
        let ordered = [luminance(first), luminance(second)].sorted()
        return (ordered[1] + 0.05) / (ordered[0] + 0.05)
    }

    static func luminance(_ rgb: UInt32) -> Double {
        let channels = [Double((rgb >> 16) & 255), Double((rgb >> 8) & 255), Double(rgb & 255)]
        let linear = channels.map { value in
            let norm = value / 255
            return norm <= 0.04045 ? norm / 12.92 : pow((norm + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
    }

    private static func pixelRegion(
        in frame: CGRect,
        of snapshot: RenderedViewSnapshot
    ) -> PixelRegion {
        let clamped = frame.intersection(snapshot.bounds)
        let crop = CGRect(
            x: clamped.minX * snapshot.scale,
            y: clamped.minY * snapshot.scale,
            width: max(1, clamped.width * snapshot.scale),
            height: max(1, clamped.height * snapshot.scale)
        ).integral
        let x0 = max(0, min(snapshot.pixelWidth - 1, Int(crop.minX)))
        let y0 = max(0, min(snapshot.pixelHeight - 1, Int(crop.minY)))
        let x1 = max(x0 + 1, min(snapshot.pixelWidth, Int(crop.maxX)))
        let y1 = max(y0 + 1, min(snapshot.pixelHeight, Int(crop.maxY)))
        return PixelRegion(x0: x0, y0: y0, x1: x1, y1: y1, strideWidth: snapshot.pixelWidth)
    }
}
#endif
