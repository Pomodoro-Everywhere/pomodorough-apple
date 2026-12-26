import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import Pomodorough

/// R54-AU05: the primary Timer control is docked outside the scrolling card
/// at accessibility text sizes, except where a Book fold places it aside.
@Suite("Timer primary control dock")
struct TimerPrimaryControlDockTests {
    private static let phone = TimerHingeLayout(containerSize: CGSize(width: 375, height: 554), divisions: [])
    /// Inner display with an active vertical fold, as measured on iPhone Duo.
    private static let book = TimerHingeLayout(
        containerSize: CGSize(width: 951, height: 669),
        divisions: [CGRect(x: 455.5, y: 0, width: 40, height: 669)]
    )

    private static func placement(
        accessible: Bool, hinge: TimerHingeLayout, compact: Bool = false
    ) -> TimerPrimaryControlDock.Placement? {
        TimerPrimaryControlDock.placement(
            usesAccessibleLayout: accessible, hinge: hinge, isVerticallyCompact: compact
        )
    }

    @Test func standardTextSizesKeepThePrimaryControlInTheCard() {
        #expect(Self.placement(accessible: false, hinge: Self.phone) == nil)
        #expect(Self.placement(accessible: false, hinge: Self.phone, compact: true) == nil)
        #expect(Self.placement(accessible: false, hinge: Self.book) == nil)
    }

    @Test func accessibilityTextSizesDockThePrimaryControlAboveTheTabBar() {
        #expect(Self.placement(accessible: true, hinge: Self.phone) == .bottom)
        let unmeasured = TimerHingeLayout(containerSize: .zero, divisions: [])
        #expect(Self.placement(accessible: true, hinge: unmeasured) == .bottom)
    }

    @Test func shortScreensDockThePrimaryControlBesideTheCard() {
        let landscapePhone = TimerHingeLayout(containerSize: CGSize(width: 667, height: 291), divisions: [])
        #expect(Self.placement(accessible: true, hinge: landscapePhone, compact: true) == .trailing)
    }

    @Test func bookFoldKeepsThePrimaryControlInTheAsidePanel() {
        #expect(Self.placement(accessible: true, hinge: Self.book) == nil)
        #expect(Self.placement(accessible: true, hinge: Self.book, compact: true) == nil)
    }

    /// R55-AU11: heights near the AX5 runs. On iPhone 17 the banner ends
    /// above the dock. On the SE the band is 554 tall, the dock 188.5 and the
    /// banner 461, so the banner cannot fit. The 345.5 and 346 rows sit on
    /// either side of the exact fit, gap included.
    private static func placement(
        _ placement: TimerPrimaryControlDock.Placement?, banner: CGFloat?, dock: CGFloat, visible: CGFloat, gap: CGFloat
    ) -> TimerPrimaryControlDock.Placement? {
        TimerPrimaryControlDock.placement(
            placement, clearingBannerOfHeight: banner, dockHeight: dock, visibleHeight: visible, topGap: gap
        )
    }

    @Test func withoutTheConflictBannerTheDockStays() {
        #expect(Self.placement(.bottom, banner: nil, dock: 188.5, visible: 554, gap: 20) == .bottom)
    }

    @Test func aConflictBannerThatFitsAboveTheDockKeepsIt() {
        #expect(Self.placement(.bottom, banner: 405, dock: 120, visible: 700, gap: 20) == .bottom)
        #expect(Self.placement(.bottom, banner: 345.5, dock: 188.5, visible: 554, gap: 20) == .bottom)
    }

    @Test func aConflictBannerTallerThanTheRoomAboveTheDockUndocksIt() {
        #expect(Self.placement(.bottom, banner: 461, dock: 188.5, visible: 554, gap: 20) == nil)
        #expect(Self.placement(.bottom, banner: 346, dock: 188.5, visible: 554, gap: 20) == nil)
    }

    @Test func theBannerRuleLeavesOtherPlacementsAlone() {
        #expect(Self.placement(.trailing, banner: 461, dock: 188.5, visible: 291, gap: 20) == .trailing)
        #expect(Self.placement(nil, banner: 0, dock: 0, visible: 554, gap: 20) == nil)
    }
}

/// R56-AP16: the bottom-docked primary control carries an opaque full-bleed
/// backing across its outer horizontal/vertical padding and bottom safe area
/// so scrolled Timer card glyphs never bleed through around the pill or behind
/// the translucent tab bar in Light or Dark Mode.
@Suite("Timer primary control dock backing")
struct TimerPrimaryControlDockBackingTests {
    @Test @MainActor func bottomBackingMatchesTimerBackdropBottomEdgeInBothAppearances() throws {
        let light = try #require(TimerPrimaryControlDock.backingColor(for: .light, placement: .bottom))
        let dark = try #require(TimerPrimaryControlDock.backingColor(for: .dark, placement: .bottom))
        #expect(light == TimerBackdrop.bottomEdgeColor(for: .light))
        #expect(dark == TimerBackdrop.bottomEdgeColor(for: .dark))
        #expect(light == PomodoroughTheme.sky)
        #expect(dark == PomodoroughTheme.nightSurface)

        let env = EnvironmentValues()
        #expect(light.resolve(in: env).opacity == 1)
        #expect(dark.resolve(in: env).opacity == 1)
        #expect(TimerPrimaryControlDock.backingColor(for: .light, placement: .trailing) == nil)
        #expect(TimerPrimaryControlDock.backingColor(for: .dark, placement: .trailing) == nil)
    }

    @Test(arguments: [ColorScheme.light, .dark])
    @MainActor func bottomDockMasksSentinelContentAcrossOuterPaddingAndCorners(scheme: ColorScheme) throws {
        let dockWidth: CGFloat = 375
        let sentinel = Color(red: 1, green: 0, blue: 1)
        let view = ZStack {
            sentinel
            TimerPrimaryControlDock(model: AppModel.preview(.populated), placement: .bottom)
        }
        .frame(width: dockWidth)
        .fixedSize(horizontal: false, vertical: true)
        .environment(\.colorScheme, scheme)
        .environment(\.dynamicTypeSize, .accessibility2)

        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        let pixels = try rgbaBytes(of: image)

        // Zero sentinel pixels may bleed through margins, gaps, or pill corners.
        #expect(sentinelPixelCount(in: pixels) == 0, "sentinel leaked through dock in \(scheme)")

        let expected = expectedBackingRGB(for: scheme)
        let midX = image.width / 2
        let midY = image.height / 2
        let outerSamples = [
            (2, midY),
            (image.width - 3, midY),
            (midX, 2),
            (midX, image.height - 3),
            (2, image.height - 3),
            (image.width - 3, 2),
        ]
        for (x, y) in outerSamples {
            let sample = rgbaPixel(atX: x, y: y, width: image.width, in: pixels)
            #expect(sample.a == 255, "outer sample (\(x), \(y)) must be opaque in \(scheme)")
            #expect(colorsMatch(sample, expected, tolerance: 6), "outer sample (\(x), \(y))=\(sample) != \(expected)")
        }

        // Inner pill border/fill remains intact inside the horizontal margin.
        let pillSample = rgbaPixel(
            atX: Int(TimerPortraitSpacing.screenMargin) + 8,
            y: midY,
            width: image.width,
            in: pixels
        )
        #expect(!colorsMatch(pillSample, expected, tolerance: 12), "pill aesthetics lost in \(scheme)")
    }

    @Test func bottomDockExtendsBackingAcrossHorizontalAndBottomSafeAreas() throws {
        let dockSource = try sourceFile("Sources/Views/TimerPrimaryControlDock.swift")
        #expect(dockSource.contains("ignoresSafeAreaEdges: [.horizontal, .bottom]"))
        #expect(dockSource.contains("Self.backingColor(for: colorScheme, placement: placement, night: breakNight)"))

        let screenSource = try sourceFile("Sources/Views/TimerScreen.swift")
        #expect(screenSource.contains(".safeAreaInset(edge: .bottom, spacing: 0)"))
        #expect(screenSource.contains("TimerPrimaryControlDock(model: model, placement: .bottom)"))
        #expect(screenSource.contains("onDialTap: tabsHidden ? { portraitTabs.revealTabs() } : nil"))
    }

    private func expectedBackingRGB(for scheme: ColorScheme) -> (r: Int, g: Int, b: Int) {
        let resolved = TimerBackdrop.bottomEdgeColor(for: scheme).resolve(in: EnvironmentValues())
        return (
            r: Int((Double(resolved.red) * 255).rounded()),
            g: Int((Double(resolved.green) * 255).rounded()),
            b: Int((Double(resolved.blue) * 255).rounded())
        )
    }

    private func rgbaBytes(of image: CGImage) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let drawn: Void? = bytes.withUnsafeMutableBytes { storage in
            guard let context = CGContext(
                data: storage.baseAddress,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: image.width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        try #require(drawn != nil)
        return bytes
    }

    private func sentinelPixelCount(in bytes: [UInt8]) -> Int {
        var count = 0
        for offset in stride(from: 0, to: bytes.count, by: 4) {
            if bytes[offset] >= 220 && bytes[offset + 1] <= 35 && bytes[offset + 2] >= 220 {
                count += 1
            }
        }
        return count
    }

    private func rgbaPixel(atX x: Int, y: Int, width: Int, in bytes: [UInt8]) -> (r: Int, g: Int, b: Int, a: Int) {
        let offset = (y * width + x) * 4
        return (Int(bytes[offset]), Int(bytes[offset + 1]), Int(bytes[offset + 2]), Int(bytes[offset + 3]))
    }

    private func colorsMatch(
        _ pixel: (r: Int, g: Int, b: Int, a: Int),
        _ expected: (r: Int, g: Int, b: Int),
        tolerance: Int
    ) -> Bool {
        abs(pixel.r - expected.r) <= tolerance
            && abs(pixel.g - expected.g) <= tolerance
            && abs(pixel.b - expected.b) <= tolerance
    }

    private func sourceFile(_ relativePath: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }
}
