import XCTest

// R55-AU06: a Network mode row's icon stays inside the row and clear of its
// title. R55-AU11: every part of the sync conflict banner can be scrolled
// into view between the navigation bar and the docked Start focus control,
// or the tab bar at the sizes that keep Start focus in the card, and the
// banner never rests under the dock. Fresh install, portrait, at the
// default, xxxLarge and AX5 text sizes.
@MainActor
final class PomodoroughLargeTextOverlapUITests: XCTestCase {
    private static let conflictMessage = "A synchronized change was rejected."
    /// The spacing between a mode row's icon column and its title column.
    private static let iconTitleSpacing: CGFloat = 12

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = .light
    }

    func testNetworkModeIconClearsItsTitleAtDefaultSize() throws {
        try assertModeIconClearsTitle(contentSize: "UICTContentSizeCategoryL")
    }

    func testNetworkModeIconClearsItsTitleAtXXXL() throws {
        try assertModeIconClearsTitle(contentSize: "UICTContentSizeCategoryXXXL")
    }

    func testNetworkModeIconClearsItsTitleAtAccessibilityXXXL() throws {
        try assertModeIconClearsTitle(contentSize: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    func testConflictBannerScrollsClearOfTheDockAtDefaultSize() {
        assertConflictBannerScrollsClearOfTheDock(contentSize: "UICTContentSizeCategoryL")
    }

    func testConflictBannerScrollsClearOfTheDockAtXXXL() {
        assertConflictBannerScrollsClearOfTheDock(contentSize: "UICTContentSizeCategoryXXXL")
    }

    func testConflictBannerScrollsClearOfTheDockAtAccessibilityXXXL() {
        assertConflictBannerScrollsClearOfTheDock(contentSize: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    // MARK: - R55-AU06

    /// The Cloud glyph is the widest mode icon. Once On device is selected,
    /// the Cloud row draws its icon in ticket gold and its title in
    /// porcelain. Its detail line is sky, which the title colour leaves out.
    private func assertModeIconClearsTitle(contentSize: String) throws {
        let app = launchNetworkScreen(contentSize: contentSize)
        defer { app.terminate() }
        app.buttons["On device"].tap()
        let row = app.buttons["Pomodorough Cloud"]
        let unselected = NSPredicate(format: "value == %@", "Not selected")
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: unselected, object: row)], timeout: 10), .completed)
        let navigationBar = app.navigationBars.firstMatch
        scroll(row, into: visibleBand(below: navigationBar, in: app), in: app)
        // The mode change animates the rows; measure the drawn pixels once
        // they stop moving.
        waitForStillScreen()
        // A drag that selected the row would recolour it and measure nothing.
        XCTAssertEqual(row.value as? String, "Not selected", "scrolling left the Cloud row unselected")
        attach(named: "R55-AU06-network-row-\(contentSize)")

        let visible = row.frame.intersection(visibleBand(below: navigationBar, in: app))
        // The full window width, so an icon that spills out of the row counts.
        let band = CGRect(x: app.frame.minX, y: visible.minY, width: app.frame.width, height: visible.height)
        let screenshot = XCUIScreen.main.screenshot()
        let icon = try XCTUnwrap(
            RenderedBounds.of(in: band, of: screenshot, app: app, matching: Self.isTicketGold),
            "the icon is drawn in \(band)"
        )
        let title = try XCTUnwrap(
            RenderedBounds.of(in: band, of: screenshot, app: app, matching: Self.isPorcelain),
            "the title is drawn in \(band)"
        )
        XCTAssertGreaterThanOrEqual(icon.minX, row.frame.minX, "icon \(icon) spills out of row \(row.frame)")
        XCTAssertLessThanOrEqual(icon.maxX, row.frame.maxX, "icon \(icon) spills out of row \(row.frame)")
        XCTAssertFalse(icon.intersects(title), "icon \(icon) overlaps title \(title)")
        // Side by side, the icon keeps to its own column, so the row's
        // spacing still separates the drawn icon from the drawn title.
        if icon.minY < title.maxY, title.minY < icon.maxY {
            XCTAssertGreaterThanOrEqual(
                title.minX - icon.maxX, Self.iconTitleSpacing,
                "icon \(icon) spills out of its column toward title \(title)"
            )
        } else {
            // Stacked, the icon shares the title's column and starts at its
            // leading edge, give or take the glyphs' side bearings.
            XCTAssertGreaterThanOrEqual(icon.minX, title.minX - 2, "icon \(icon) spills left of the title's column \(title)")
            // Leading, not centred over the title: the icon starts within
            // the first quarter of the title's width.
            XCTAssertLessThanOrEqual(icon.minX - title.minX, title.width / 4, "icon \(icon) is not at the leading edge of title \(title)")
        }
    }

    private static func isTicketGold(red: Int, green: Int, blue: Int) -> Bool {
        abs(red - 245) <= 16 && abs(green - 208) <= 16 && abs(blue - 91) <= 24
    }

    private static func isPorcelain(red: Int, green: Int, blue: Int) -> Bool {
        red >= 236 && green >= 236 && blue >= 228
    }

    private func launchNetworkScreen(contentSize: String) -> XCUIApplication {
        let app = launchResetTestApplication(contentSize: contentSize)
        let account = app.buttons["Account"]
        XCTAssertTrue(waitUntilHittable(account))
        account.tap()
        let network = app.buttons["Network"]
        XCTAssertTrue(network.waitForExistence(timeout: 10))
        for _ in 0..<6 where !network.isHittable { app.swipeUp() }
        network.tap()
        XCTAssertTrue(app.buttons["Pomodorough Cloud"].waitForExistence(timeout: 10))
        return app
    }

    // MARK: - R55-AU11

    /// The banner never reads under the docked Start focus control. At the
    /// accessibility sizes Start focus docks only while the whole banner
    /// fits above it; a taller banner keeps Start focus in the card. A
    /// banner that fits between the bars shows whole at rest. A taller one
    /// shows its top edge at rest and scrolls its bottom edge clear.
    private func assertConflictBannerScrollsClearOfTheDock(contentSize: String) {
        let app = launchResetTestApplication(
            contentSize: contentSize,
            environment: ["POMODOROUGH_UI_TEST_CONFLICT": Self.conflictMessage]
        )
        defer { app.terminate() }
        let banner = app.otherElements["conflict-banner"]
        XCTAssertTrue(banner.waitForExistence(timeout: 10), "the conflict banner shows")
        waitForStillScreen()
        attach(named: "R55-AU11-banner-at-rest-\(contentSize)")
        let dismiss = banner.buttons["conflict-banner.dismiss"]
        XCTAssertGreaterThan(dismiss.frame.midX, banner.frame.midX, "Dismiss \(dismiss.frame) leaves the trailing side of \(banner.frame)")

        let dock = app.otherElements["timer-primary-control-dock"]
        let band = visibleBand(below: app.navigationBars.firstMatch, in: app)
        if dock.exists {
            // Only the accessibility sizes dock Start focus under the content.
            XCTAssertTrue(contentSize.contains("Accessibility"), "the Start focus dock shows at \(contentSize)")
        } else {
            XCTAssertTrue(app.buttons["Start focus"].exists, "Start focus stays in the card")
        }
        let bottom = dock.exists ? dock.frame.minY : band.maxY
        XCTAssertGreaterThanOrEqual(banner.frame.minY, band.minY, "banner \(banner.frame) under the navigation bar at \(band.minY)")
        // A docked Start focus control always leaves room for the whole banner.
        if dock.exists || banner.frame.height <= band.height {
            XCTAssertLessThanOrEqual(banner.frame.maxY, bottom, "banner \(banner.frame) under the dock or tab bar at \(bottom) at rest")
        }
        scrollBottomEdge(of: banner, above: bottom, within: band.minY...bottom, in: app)
        attach(named: "R55-AU11-banner-scrolled-\(contentSize)")
        XCTAssertLessThanOrEqual(banner.frame.maxY, bottom, "banner \(banner.frame) under the dock or tab bar at \(bottom)")
        // Without the banner, the accessibility sizes dock Start focus again.
        dismiss.tap()
        XCTAssertEqual(dock.waitForExistence(timeout: 5), contentSize.contains("Accessibility"), "the Start focus dock shows after Dismiss")
    }

    // MARK: - Scrolling

    /// Drags the content up until the element's top edge sits just below
    /// the top of the band, or as close as the content allows.
    private func scroll(_ element: XCUIElement, into band: CGRect, in app: XCUIApplication) {
        for _ in 0..<4 where element.frame.minY > band.minY + 24 {
            drag(in: app, by: element.frame.minY - band.minY - 12, within: band.minY...band.maxY)
        }
    }

    /// Drags the content up until the element's bottom edge sits at or
    /// above the given row. The scroll view keeps back the system's drag
    /// slop from each drag's travel, and a drag shorter than the slop does
    /// not scroll at all. So each drag adds the travel the drags before it
    /// lost, and a drag that did not scroll adds its whole travel.
    private func scrollBottomEdge(
        of element: XCUIElement,
        above bottom: CGFloat,
        within rows: ClosedRange<CGFloat>,
        in app: XCUIApplication
    ) {
        var lostTravel: CGFloat = 0
        for _ in 0..<5 where element.frame.maxY > bottom {
            let before = element.frame.maxY
            let travel = drag(in: app, by: before - bottom + lostTravel, within: rows)
            let moved = before - element.frame.maxY
            lostTravel = max(lostTravel, moved > 0 ? travel - moved : travel)
        }
    }

    /// Drags the scrolling content up by the given distance with a finger
    /// that stays inside the given rows of the window, slowly and with a hold
    /// at the end so the scroll stops where the finger does. The finger runs
    /// down the screen margin, beside the cards: on iOS 18 a slow drag that
    /// starts on a button can end as a tap on it.
    /// Returns the finger's travel, which stops short of the distance when
    /// the distance runs past the rows.
    @discardableResult
    private func drag(in app: XCUIApplication, by distance: CGFloat, within rows: ClosedRange<CGFloat>) -> CGFloat {
        let height = rows.upperBound - rows.lowerBound
        let from = rows.lowerBound + height * 0.9
        let span = min(distance, height * 0.8)
        let origin = app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0))
        let start = origin.withOffset(CGVector(dx: 0, dy: from))
        let end = origin.withOffset(CGVector(dx: 0, dy: from - span))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.5)
        return span
    }

    /// The part of the window between the navigation bar and the tab bar.
    private func visibleBand(below navigationBar: XCUIElement, in app: XCUIApplication) -> CGRect {
        let bottom = app.tabBars.firstMatch.exists ? app.tabBars.firstMatch.frame.minY : app.frame.maxY
        return CGRect(x: app.frame.minX, y: navigationBar.frame.maxY, width: app.frame.width, height: bottom - navigationBar.frame.maxY)
    }

    /// Waits until two screenshots half a second apart are identical, so
    /// animations and scrolling have finished.
    private func waitForStillScreen() {
        var previous = XCUIScreen.main.screenshot().pngRepresentation
        for _ in 0..<20 {
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "screen settles")], timeout: 0.5)
            let current = XCUIScreen.main.screenshot().pngRepresentation
            if current == previous { return }
            previous = current
        }
        XCTFail("the screen kept changing")
    }

    private func attach(named name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}

/// The smallest rectangle, in app points, around the pixels of a screenshot
/// region that match a colour.
private enum RenderedBounds {
    static func of(
        in frame: CGRect,
        of screenshot: XCUIScreenshot,
        app: XCUIApplication,
        matching predicate: (Int, Int, Int) -> Bool
    ) throws -> CGRect? {
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let scale = CGFloat(image.width) / app.frame.width
        let crop = CGRect(x: frame.minX * scale, y: frame.minY * scale,
            width: frame.width * scale, height: frame.height * scale).integral
        let region = try XCTUnwrap(image.cropping(to: crop))
        let bytes = try sRGBBytes(of: region)
        var columns: ClosedRange<Int>?
        var rows: ClosedRange<Int>?
        for row in 0..<region.height {
            for column in 0..<region.width {
                let offset = (row * region.width + column) * 4
                guard predicate(Int(bytes[offset]), Int(bytes[offset + 1]), Int(bytes[offset + 2])) else { continue }
                columns = min(columns?.lowerBound ?? column, column)...max(columns?.upperBound ?? column, column)
                rows = min(rows?.lowerBound ?? row, row)...max(rows?.upperBound ?? row, row)
            }
        }
        guard let columns, let rows else { return nil }
        return CGRect(
            x: (crop.minX + CGFloat(columns.lowerBound)) / scale,
            y: (crop.minY + CGFloat(rows.lowerBound)) / scale,
            width: CGFloat(columns.count) / scale,
            height: CGFloat(rows.count) / scale
        )
    }

    private static func sRGBBytes(of image: CGImage) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        try bytes.withUnsafeMutableBytes { storage in
            let context = try XCTUnwrap(CGContext(data: storage.baseAddress,
                width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes
    }
}
