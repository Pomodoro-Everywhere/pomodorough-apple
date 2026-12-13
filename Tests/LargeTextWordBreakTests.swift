#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import Pomodorough

// R55-AU11: beside the icon and the Dismiss button, the sync conflict
// banner's text column was so narrow at the largest text size that its
// heading broke as "atten-/tion". R55-AU06: beside the icon and the
// checkmark, a Network mode row's title broke as "Po-/modo/rough". Each view
// is laid out as wide as this simulator's portrait screen, and the texts
// below must break only between words.
@MainActor
@Suite("Large text word breaks")
struct LargeTextWordBreakTests {
    private static let conflictMessage = "A synchronized change was rejected."

    @Test(arguments: [DynamicTypeSize.large, .xxxLarge, .accessibility1, .accessibility3, .accessibility5])
    func conflictBannerTextBreaksOnlyBetweenWords(size: DynamicTypeSize) throws {
        // The banner keeps the Timer card's screen margin.
        let banner = ConflictBanner(message: Self.conflictMessage, dismiss: {})
            .padding(.horizontal, TimerPortraitSpacing.screenMargin)
        let layouts = try drawnTextLayouts(of: banner, size: size)
        expectWholeWords(["Sync needs attention", Self.conflictMessage], in: layouts, size: size)
    }

    /// Up to AX3 every word of every mode title fits a row on a 375 pt wide
    /// iPhone. At AX4 and AX5 "Pomodorough" alone is wider than that row,
    /// so it has to break there whatever the layout.
    @Test(arguments: [DynamicTypeSize.large, .xxxLarge, .accessibility1, .accessibility3])
    func networkModeTitlesBreakOnlyBetweenWords(size: DynamicTypeSize) throws {
        let layouts = try drawnTextLayouts(of: NetworkScreen(model: AppModel.preview(.local)), size: size)
        // "OPEN A PEER ROUTE" has as many characters as "Pomodorough Cloud",
        // and at AX3 a title broken as "Pomodor|ough Cloud" breaks at the
        // same offset as "OPEN A |PEER ROUTE". So only texts drawn in the
        // titles' headline font count as titles.
        let headline = try #require(
            try drawnTextLayouts(of: Text(verbatim: "Iroh").font(.headline), size: size, height: 200).first
        )
        let titles = layouts.filter { abs($0.firstLineAscent - headline.firstLineAscent) < 0.5 }
        expectWholeWords(ReplicationMode.allCases.map(\.title), in: titles, size: size)
    }

    /// Each text is drawn, and every drawn text of the same length breaks
    /// only between the words of one of the texts of that length.
    private func expectWholeWords(_ texts: [String], in layouts: [DrawnTextLayout], size: DynamicTypeSize) {
        for text in texts {
            let drawn = layouts.filter { $0.characterCount == text.count }
            #expect(!drawn.isEmpty, "\(size): \"\(text)\" was not drawn; drawn \(layouts)")
            for layout in drawn {
                let sameLength = texts.filter { $0.count == layout.characterCount }
                #expect(
                    sameLength.contains { layout.breaksOnlyBetweenWords(of: $0) },
                    "\(size): \"\(text)\" breaks inside a word at \(layout.lineStarts)"
                )
            }
        }
    }

    /// Hosts the view in a window as wide as the portrait screen and records
    /// the line layout of every text it draws. The window is several screens
    /// tall, so a tall view is drawn whole rather than cut at the screen edge.
    private func drawnTextLayouts(
        of view: some View,
        size: DynamicTypeSize,
        height: CGFloat? = nil
    ) throws -> [DrawnTextLayout] {
        let log = DrawnTextLog()
        let probed = view
            .textRenderer(DrawnTextProbe(log: log))
            .environment(\.dynamicTypeSize, size)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let bounds = UIScreen.main.bounds
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(
            x: 0,
            y: 0,
            width: min(bounds.width, bounds.height),
            height: height ?? max(bounds.width, bounds.height) * 4
        )
        window.rootViewController = UIHostingController(rootView: probed)
        window.isHidden = false
        defer { window.isHidden = true }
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
/// character count and the ascent of its first line, which tells its font.
private struct DrawnTextLayout: CustomStringConvertible {
    let lineStarts: [Int]
    let characterCount: Int
    let firstLineAscent: CGFloat

    init(_ layout: Text.Layout) {
        firstLineAscent = layout.first?.typographicBounds.ascent ?? 0
        let lines: [[Text.Layout.CharacterIndex]] = layout.map { line in line.flatMap(\.characterIndices) }
        let first = lines.joined().min()
        let offsets: [[Int]] = lines.map { line in
            line.map { index in first.map { $0.distance(to: index) } ?? 0 }
        }
        lineStarts = offsets.compactMap { $0.min() }
        characterCount = (offsets.compactMap { $0.max() }.max() ?? -1) + 1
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
