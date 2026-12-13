#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import Pomodorough

// R55-AU07: the Arrivals row kept its status word and its date side by
// side even when the pair did not fit one line, so at the largest text
// size the two texts split the width and "Completed" broke as
// "Complet-/ed". The row is laid out in a real list as wide as this
// simulator's screen, in portrait and landscape, and every text it draws
// must break only between words and draw whole.
@MainActor
@Suite("History row status line")
struct HistoryRowStatusLineTests {
    private static let taskContext = "Quarterly planning review"

    /// Every status word the row can show: each Core status, and the
    /// client's "Finished early" for a completed run shorter than its plan.
    private static let statuses: [(status: CanonicalTimerStatus, elapsedMs: Int64?)] = [
        (.completed, nil), (.completed, 10 * 60_000), (.cancelled, nil),
        (.superseded, nil), (.running, nil), (.paused, nil),
    ]

    @Test(arguments: [DynamicTypeSize.large, .xxxLarge, .accessibility1, .accessibility5])
    func statusAndDateBreakOnlyBetweenWords(size: DynamicTypeSize) throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.isHidden = false
        defer { window.isHidden = true }
        for (status, elapsedMs) in Self.statuses {
            let item = Self.historyItem(status: status, elapsedMs: elapsedMs)
            for width in Self.screenWidths {
                let layouts = try drawnTextLayouts(of: item, size: size, width: width, in: window)
                for text in try rowTexts(of: item) {
                    let drawn = layouts.filter { $0.characterCount == text.count }
                    #expect(!drawn.isEmpty, "\(size) \(width) pt: \"\(text)\" was not drawn; drawn \(layouts)")
                    for layout in drawn {
                        #expect(!layout.isTruncated, "\(size) \(width) pt: \"\(text)\" is truncated")
                        #expect(
                            layout.breaksOnlyBetweenWords(of: text),
                            "\(size) \(width) pt: \"\(text)\" breaks inside a word at \(layout.lineStarts)"
                        )
                    }
                }
            }
        }
    }

    /// The screen's width in portrait and in landscape.
    private static var screenWidths: [CGFloat] {
        let bounds = UIScreen.main.bounds
        return [min(bounds.width, bounds.height), max(bounds.width, bounds.height)]
    }

    /// The texts whose length tells their layouts apart in this fixture.
    /// The phase mark and the duration pill never wrap.
    private func rowTexts(of item: HistoryItem) throws -> [String] {
        let date = try #require(item.date)
        let dateText = date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        return [item.phase.title, Self.taskContext, item.statusText, dateText]
    }

    private static func historyItem(status: CanonicalTimerStatus, elapsedMs: Int64?) -> HistoryItem {
        HistoryItem(
            id: "r55-au07-\(status.rawValue)", timerId: "r55-au07-timer", commandId: nil, taskId: nil,
            phase: .focus, status: status.rawValue, plannedDurationMs: 25 * 60_000,
            completedAt: Date(timeIntervalSince1970: 1_795_000_000), endedAt: nil, elapsedMs: elapsedMs
        )
    }

    /// Hosts the row in a plain list, as Arrivals does, in a window of the
    /// given width, and records the line layout of every text it draws.
    private func drawnTextLayouts(
        of item: HistoryItem,
        size: DynamicTypeSize,
        width: CGFloat,
        in window: UIWindow
    ) throws -> [DrawnTextLayout] {
        let log = DrawnTextLog()
        let list = List {
            HistoryRow(item: item, taskContext: Self.taskContext)
        }
        .listStyle(.plain)
        .textRenderer(DrawnTextProbe(log: log))
        .environment(\.dynamicTypeSize, size)
        window.frame = CGRect(x: 0, y: 0, width: width, height: UIScreen.main.bounds.height)
        window.rootViewController = UIHostingController(rootView: list)
        window.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        _ = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        return log.layouts
    }
}

/// One drawn text: the offset of the first character on each line, its
/// character count and whether it was cut short.
private struct DrawnTextLayout: CustomStringConvertible {
    let lineStarts: [Int]
    let characterCount: Int
    let isTruncated: Bool

    init(_ layout: Text.Layout) {
        let lines: [[Text.Layout.CharacterIndex]] = layout.map { line in line.flatMap(\.characterIndices) }
        let first = lines.joined().min()
        let offsets: [[Int]] = lines.map { line in
            line.map { index in first.map { $0.distance(to: index) } ?? 0 }
        }
        lineStarts = offsets.compactMap { $0.min() }
        characterCount = (offsets.compactMap { $0.max() }.max() ?? -1) + 1
        isTruncated = layout.isTruncated
    }

    /// Each line after the first starts right after whitespace.
    func breaksOnlyBetweenWords(of text: String) -> Bool {
        let characters = Array(text)
        return lineStarts.dropFirst().allSatisfy { start in
            (1...characters.count).contains(start) && characters[start - 1].isWhitespace
        }
    }

    var description: String { "\(characterCount) characters, lines at \(lineStarts)" }
}

private final class DrawnTextLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [DrawnTextLayout] = []

    var layouts: [DrawnTextLayout] { lock.withLock { recorded } }

    func record(_ layout: Text.Layout) {
        let drawn = DrawnTextLayout(layout)
        lock.withLock { recorded.append(drawn) }
    }
}

/// Draws each text as usual and records its line layout.
private struct DrawnTextProbe: TextRenderer {
    let log: DrawnTextLog

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        log.record(layout)
        for line in layout { context.draw(line) }
    }
}
#endif
