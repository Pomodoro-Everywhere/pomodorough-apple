import XCTest

// IOS27-14 and IOS18-05: the completed-focus breakdown control was a second
// primary toolbar item on Arrivals. At the largest text sizes and on a 375 pt
// bar the system folded it, or Account, into "More" and pushed the title off
// centre. It now sits with the arrivals count above the list.
//
// IOS27-17 and IOS27-20: the chart's sectors were separate VoiceOver
// elements with frames wider than the screen, and a landscape phone's chart
// was taller than the visible area.
@MainActor
final class PomodoroughArrivalsBreakdownUITests: XCTestCase {
    private static let largestText = "UICTContentSizeCategoryAccessibilityXXXL"
    private static let defaultText = "UICTContentSizeCategoryL"
    private static let chartLabel = "Completed focus time by task"
    private static let firstAccessibilityText = "UICTContentSizeCategoryAccessibilityM"
    private static let longTitle = "R55 AU04 long focus task title that wraps"
    private static let shortTitle = "Mail"

    func testBreakdownAndAccountStayOutOfMoreAtAccessibilityXXXL() {
        assertArrivalsToolbarKeepsAccount(contentSize: Self.largestText)
    }

    func testBreakdownAndAccountStayOutOfMoreAtDefaultSize() {
        assertArrivalsToolbarKeepsAccount(contentSize: Self.defaultText)
    }

    /// At the largest text sizes the count and the control do not fit one
    /// row, so the control stacks below the count. Kept on one row, its
    /// label broke inside a word ("Complet- / ed focus").
    func testBreakdownControlStacksBelowTheCountAtAccessibilityXXXL() {
        continueAfterFailure = false
        let app = arrivalsWithOneCompletedFocus(contentSize: Self.largestText)
        defer { app.terminate() }
        let count = app.staticTexts["1 arrival"]
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        let breakdown = app.buttons["View focus breakdown"]
        XCTAssertTrue(breakdown.waitForExistence(timeout: 5))
        attachScreenshot("ios27-14-arrivals-header-stacked")
        XCTAssertGreaterThanOrEqual(
            breakdown.frame.minY, count.frame.maxY - 1,
            "the control \(breakdown.frame) sits below the count \(count.frame)"
        )
    }

    func testBreakdownChartIsOneElementInsideTheScreen() {
        continueAfterFailure = false
        let app = arrivalsWithOneCompletedFocus(contentSize: Self.defaultText)
        defer { app.terminate() }
        let chart = openBreakdownChart(app)
        attachScreenshot("ios27-17-breakdown-portrait")
        assertChartIsOneElementInsideTheScreen(chart, app: app)
    }

    func testBreakdownChartFitsTheVisibleHeightInLandscape() {
        continueAfterFailure = false
        let app = arrivalsWithOneCompletedFocus(contentSize: Self.defaultText)
        defer {
            app.terminate()
            XCUIDevice.shared.orientation = .portrait
        }
        _ = openBreakdownChart(app)
        XCUIDevice.shared.orientation = .landscapeLeft
        let rotated = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in app.frame.width > app.frame.height }, object: app
        )
        XCTAssertEqual(XCTWaiter().wait(for: [rotated], timeout: 10), .completed)
        let chart = chartElement(in: app)
        XCTAssertTrue(chart.waitForExistence(timeout: 10))
        attachScreenshot("ios27-20-breakdown-landscape")
        let barBottom = app.navigationBars.firstMatch.frame.maxY
        let visibleHeight = app.frame.height - barBottom
        XCTAssertLessThanOrEqual(
            chart.frame.height, visibleHeight,
            "the chart \(chart.frame) fits the \(visibleHeight) pt below the bar"
        )
        assertChartIsOneElementInsideTheScreen(chart, app: app)
    }

    // R55-AU04: at accessibility sizes the task row kept its badge, title,
    // spacer and time on one line, so the title got about a third of the
    // row and broke inside words, and a long title made one row several
    // screens tall. The badge and the time now share a line above the title.
    func testBreakdownRowGivesTheTitleTheRowWidthAtAccessibilityXXXL() {
        continueAfterFailure = false
        let app = breakdownWithLongTitleFocus(contentSize: Self.largestText)
        defer { app.terminate() }
        let (row, title) = breakdownRow(Self.longTitle, in: app)
        attachScreenshot("r55-au04-breakdown-row-ax-xxxl")
        XCTAssertGreaterThanOrEqual(
            title.frame.width, row.frame.width * 2 / 3,
            "the title \(title.frame) spans most of the row \(row.frame)"
        )
        XCTAssertLessThanOrEqual(
            row.frame.height, app.frame.height * 3 / 4,
            "the row \(row.frame) stays within most of the window \(app.frame)"
        )
    }

    func testBreakdownRowKeepsOneLineAtDefaultSize() {
        continueAfterFailure = false
        let app = breakdownWithLongTitleFocus(contentSize: Self.defaultText)
        defer { app.terminate() }
        let (row, title) = breakdownRow(Self.longTitle, in: app)
        let badge = rowPart(matching: "^1$", in: row)
        let time = rowPart(matching: "^[0-9]+[hm].*", in: row)
        attachScreenshot("r55-au04-breakdown-row-default")
        assertBreakdownRowIsOneLine(badge: badge, title: title, time: time)
    }

    /// R55-AU04: Completed focus and History rows put their mark and value on
    /// a line above the details from the first accessibility size (AX1) on,
    /// and keep one line up to XXXL. One profile is relaunched at each size.
    func testRowsStackFromTheFirstAccessibilitySize() throws {
        continueAfterFailure = false
        let app = arrivalsWithTwoFinishedFocusTasks()
        defer { app.terminate() }
        let cases = [
            (contentSize: "UICTContentSizeCategoryXXXL", stacked: false),
            (contentSize: Self.firstAccessibilityText, stacked: true),
            (contentSize: "UICTContentSizeCategoryAccessibilityXL", stacked: true),
        ]
        for (contentSize, stacked) in cases {
            relaunch(app, contentSize: contentSize)
            tapWhenReachable(app.tabBars.buttons["Arrivals"], in: app)
            try assertHistoryRowStacks(stacked, in: app, at: contentSize)
            tapWhenReachable(app.buttons["View focus breakdown"], in: app)
            assertBreakdownRowsStack(stacked, in: app, at: contentSize)
        }
    }

    /// R55-AU04 L1: at accessibility sizes the totals keep their natural
    /// width, and the card hugged them, centred: 283 of 343 pt at AX5.
    func testCompletedFocusTotalsCardFillsTheContentWidthAtAccessibilityXXXL() throws {
        continueAfterFailure = false
        let app = arrivalsWithOneCompletedFocus(contentSize: Self.largestText)
        defer { app.terminate() }
        let chart = openBreakdownChart(app)
        let summary = totalsSummary(in: app)
        let shot = XCUIScreen.main.screenshot()
        attachScreenshot("r55-au04-totals-card-ax-xxxl")
        let card = try drawnTotalsCard(summary, of: shot, app: app)
        XCTAssertEqual(card.minX, chart.frame.minX, accuracy: 1, "the card \(card) starts with the chart \(chart.frame)")
        XCTAssertEqual(card.maxX, chart.frame.maxX, accuracy: 1, "the card \(card) ends with the chart \(chart.frame)")
        // The rounded corners show the screen background; skip their rows.
        let body = card.insetBy(dx: 0, dy: card.height / 8)
        let ink = try RenderedPixels.columnRuns(in: body, of: shot, app: app, matching: Self.isSkyInk)
        let leading = (ink.first?.span.lowerBound ?? card.maxX) - card.minX
        let trailing = card.maxX - (ink.last?.span.upperBound ?? card.minX)
        XCTAssertLessThan(leading * 2, trailing, "the totals lead the card \(card): margins \(leading) and \(trailing) pt")
    }

    /// R55-AU04: at accessibility sizes each total keeps its natural width,
    /// so no label breaks inside a word ("COM-/PLET-/ED" before the fix).
    /// The totals share a line while both fit (AX1) and stack at AX5.
    func testCompletedFocusTotalsKeepWholeLabelsAtAccessibilitySizes() throws {
        continueAfterFailure = false
        let app = arrivalsWithOneCompletedFocus(contentSize: Self.firstAccessibilityText)
        defer { app.terminate() }
        tapWhenReachable(app.buttons["View focus breakdown"], in: app)
        let sideBySide = try totalsLabelLetters(in: app, shot: "r55-au04-totals-ax1")
        XCTAssertEqual(sideBySide.map(\.count), [18], "COMPLETED and FOCUS TIME draw whole on one line")
        assertTotalsSitSideBySide(sideBySide[0])
        relaunch(app, contentSize: Self.largestText)
        tapWhenReachable(app.tabBars.buttons["Arrivals"], in: app)
        tapWhenReachable(app.buttons["View focus breakdown"], in: app)
        let stacked = try totalsLabelLetters(in: app, shot: "r55-au04-totals-ax-xxxl")
        XCTAssertEqual(stacked.map(\.count), [9, 9], "COMPLETED sits whole above FOCUS TIME")
    }

    private func assertBreakdownRowIsOneLine(badge: XCUIElement, title: XCUIElement, time: XCUIElement) {
        for part in [badge, time] {
            XCTAssertLessThan(title.frame.minY, part.frame.maxY, "\(part.frame) shares a line with the title \(title.frame)")
            XCTAssertGreaterThan(title.frame.maxY, part.frame.minY, "\(part.frame) shares a line with the title \(title.frame)")
        }
        XCTAssertLessThanOrEqual(badge.frame.maxX, title.frame.minX, "the badge \(badge.frame) leads the title \(title.frame)")
        XCTAssertGreaterThanOrEqual(time.frame.minX, title.frame.maxX, "the time \(time.frame) follows the title \(title.frame)")
    }

    /// Stacked, the rank badge and the time share a line above the full-width
    /// title, and every row starts at the same leading edge.
    private func assertBreakdownRowsStack(_ stacked: Bool, in app: XCUIApplication, at contentSize: String) {
        let (row, title) = breakdownRow(Self.longTitle, in: app)
        let badge = rowPart(matching: "^[1-9]$", in: row)
        let time = rowPart(matching: "^[0-9]+[hm].*", in: row)
        attachScreenshot("r55-au04-breakdown-row-\(contentSize)")
        guard stacked else { return assertBreakdownRowIsOneLine(badge: badge, title: title, time: time) }
        for part in [badge, time] {
            XCTAssertLessThanOrEqual(part.frame.maxY, title.frame.minY + 1, "\(contentSize): \(part.frame) sits above the title \(title.frame)")
        }
        XCTAssertGreaterThanOrEqual(time.frame.minX, badge.frame.maxX, "\(contentSize): the time \(time.frame) follows the badge \(badge.frame)")
        XCTAssertEqual(badge.frame.minX, title.frame.minX, accuracy: 1, "\(contentSize): the badge \(badge.frame) leads the title \(title.frame)")
        XCTAssertGreaterThanOrEqual(title.frame.width, row.frame.width * 2 / 3, "\(contentSize): the title \(title.frame) spans the row \(row.frame)")
        let (shortRow, _) = breakdownRow(Self.shortTitle, in: app)
        let shortBadge = rowPart(matching: "^[1-9]$", in: shortRow)
        XCTAssertEqual(
            shortBadge.frame.minX, badge.frame.minX, accuracy: 1,
            "\(contentSize): a short row \(shortRow.frame) keeps the leading edge of a long one \(row.frame)"
        )
    }

    /// The duration pill is the only platform fill at a History row's
    /// trailing edge: it sits there on one line and beside the phase mark
    /// at the leading edge when the row stacks.
    private func assertHistoryRowStacks(_ stacked: Bool, in app: XCUIApplication, at contentSize: String) throws {
        let row = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Focus, \(Self.shortTitle),")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
        let tabBar = app.tabBars.firstMatch.frame
        XCTAssertTrue(revealWholly(row, in: app) && row.frame.maxY <= tabBar.minY, "\(contentSize): the row \(row.frame) is visible")
        let shot = XCUIScreen.main.screenshot()
        attachScreenshot("r55-au04-history-row-\(contentSize)")
        let trailingTenth = CGRect(x: row.frame.maxX - row.frame.width / 10, y: row.frame.minY,
            width: row.frame.width / 10, height: row.frame.height)
        let pill = try RenderedPixels.count(in: trailingTenth, of: shot, app: app, matching: Self.isPlatform)
        XCTAssertEqual(pill == 0, stacked, "\(contentSize): \(pill) pill pixels at the trailing edge of \(row.frame)")
    }

    /// Between the two labels lie the count's trailing letter space and the
    /// stack spacing. Spread across the card, the time label would start
    /// half a card away, at least five letters further.
    private func assertTotalsSitSideBySide(_ letters: [ClosedRange<CGFloat>]) {
        let starts = letters.map(\.lowerBound)
        let pitches = (1..<9).map { starts[$0] - starts[$0 - 1] }.sorted()
        let pitch = pitches[pitches.count / 2]
        let gap = starts[9] - starts[8]
        XCTAssertLessThan(gap, pitch * 4, "FOCUS TIME starts \(gap) pt after the D of COMPLETED; letter pitch \(pitch) pt")
    }

    private func assertArrivalsToolbarKeepsAccount(contentSize: String) {
        continueAfterFailure = false
        let app = arrivalsWithOneCompletedFocus(contentSize: contentSize)
        defer { app.terminate() }
        attachScreenshot("ios27-14-arrivals-\(contentSize)")
        let bar = app.navigationBars.firstMatch
        XCTAssertFalse(bar.buttons["More"].exists, "nothing on Arrivals overflows into More")
        let account = bar.buttons["Account"]
        XCTAssertTrue(account.waitForExistence(timeout: 5))
        XCTAssertTrue(account.isHittable)
        XCTAssertGreaterThan(account.frame.midX, app.frame.midX, "Account stays at the trailing edge")
        let breakdown = app.buttons["View focus breakdown"]
        XCTAssertTrue(breakdown.waitForExistence(timeout: 5))
        XCTAssertTrue(waitUntilHittable(breakdown), "the breakdown control is reachable without More")
        // A 3x screen reports the 44 pt minimum as 43.999999999999986.
        let height = breakdown.frame.height.rounded()
        XCTAssertGreaterThanOrEqual(height, 44, "the breakdown control is a usable touch target")
    }

    private func assertChartIsOneElementInsideTheScreen(_ chart: XCUIElement, app: XCUIApplication) {
        XCTAssertEqual(chart.descendants(matching: .any).count, 0, "the chart element has no sectors inside")
        XCTAssertGreaterThanOrEqual(chart.frame.minX, app.frame.minX - 1)
        XCTAssertLessThanOrEqual(chart.frame.maxX, app.frame.maxX + 1, "the chart \(chart.frame) fits the screen")
        // A sector element is wider than the screen and sits beside the
        // chart element, not inside it, so look at all of the screen's own
        // content. The scroll view's other children belong to the system:
        // iOS 26 puts an unlabelled 'AdditionalDimmingOverlay' image wider
        // than the screen in the scroll edge effect behind the tab bar.
        let screen = app.frame.insetBy(dx: -1, dy: 0)
        let elements = breakdownContent(in: app).descendants(matching: .any).allElementsBoundByIndex
        let offscreen = elements.map(\.frame).filter { $0.minX < screen.minX || $0.maxX > screen.maxX }
        XCTAssertEqual(offscreen, [], "no element is wider than the screen: \(app.debugDescription)")
    }

    /// The scroll view's child that holds the chart: the screen's totals,
    /// chart and task list, without the system's scroll edge effects and
    /// scroll bars.
    private func breakdownContent(in app: XCUIApplication) -> XCUIElement {
        let content = app.scrollViews.firstMatch.children(matching: .any)
            .containing(NSPredicate(format: "label == %@", Self.chartLabel)).firstMatch
        XCTAssertTrue(content.exists, "the chart sits in the scroll view's content")
        return content
    }

    private func arrivalsWithOneCompletedFocus(contentSize: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(contentSize: contentSize)
        tapWhenReachable(app.buttons["Start focus"], in: app)
        tapWhenReachable(app.buttons["Finish timer"], in: app)
        XCTAssertTrue(app.buttons["Start short break"].waitForExistence(timeout: 10))
        app.buttons["Arrivals"].tap()
        XCTAssertTrue(app.buttons["View focus breakdown"].waitForExistence(timeout: 10))
        return app
    }

    /// Finishes one focus on a long-titled task at the default size, where
    /// the task picker is quick to reach, then relaunches on the same
    /// simulator profile at `contentSize` and opens the breakdown.
    private func breakdownWithLongTitleFocus(contentSize: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(contentSize: Self.defaultText)
        addTasks([Self.longTitle], in: app)
        finishFocus(on: Self.longTitle, in: app)
        relaunch(app, contentSize: contentSize)
        tapWhenReachable(app.buttons["Arrivals"], in: app)
        tapWhenReachable(app.buttons["View focus breakdown"], in: app)
        return app
    }

    /// At the default size: a focus on the long-titled task, a short break,
    /// then a focus on a short-titled task, so Arrivals lists both kinds of
    /// row and the breakdown ranks the long title first.
    private func arrivalsWithTwoFinishedFocusTasks() -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(contentSize: Self.defaultText)
        addTasks([Self.longTitle, Self.shortTitle], in: app)
        finishFocus(on: Self.longTitle, in: app)
        tapWhenReachable(app.buttons["Start short break"], in: app)
        tapWhenReachable(app.buttons["Finish timer"], in: app)
        finishFocus(on: Self.shortTitle, in: app)
        return app
    }

    private func addTasks(_ titles: [String], in app: XCUIApplication) {
        app.buttons["Tasks"].tap()
        let field = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "New task")).firstMatch
        for title in titles {
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            field.tap()
            field.typeText(title)
            app.buttons["Add task"].tap()
        }
        app.buttons["Timer"].tap()
    }

    private func finishFocus(on title: String, in app: XCUIApplication) {
        selectFocusTask(title, in: app)
        tapWhenReachable(app.buttons["Start focus"], in: app)
        tapWhenReachable(app.buttons["Finish timer"], in: app)
        XCTAssertTrue(app.buttons["Start short break"].waitForExistence(timeout: 10))
    }

    /// Relaunches on the same simulator profile at another text size.
    private func relaunch(_ app: XCUIApplication, contentSize: String) {
        app.terminate()
        app.launchEnvironment["POMODOROUGH_UI_TEST_RESET"] = nil
        app.launchArguments = app.launchArguments.dropLast(2) + ["-UIPreferredContentSizeCategoryName", contentSize]
        app.launch()
    }

    private func selectFocusTask(_ title: String, in app: XCUIApplication) {
        let picker = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Focus task")).firstMatch
        tapWhenReachable(picker, in: app)
        let option = app.buttons[title]
        if option.waitForExistence(timeout: 5) {
            option.tap()
        } else {
            XCTAssertTrue(app.menuItems[title].waitForExistence(timeout: 5), "missing picker option \(title)")
            app.menuItems[title].tap()
        }
        XCTAssertTrue(picker.label.contains(title), "the picker shows \(picker.label)")
    }

    /// The row is one combined element labelled with the task title, and
    /// its value starts with the completed count. XCUITest still reports
    /// the badge, title and time inside it, so their frames are measurable.
    private func breakdownRow(_ taskTitle: String, in app: XCUIApplication) -> (row: XCUIElement, title: XCUIElement) {
        let row = app.staticTexts.matching(
            NSPredicate(format: "label == %@ AND value CONTAINS %@", taskTitle, "completed")
        ).firstMatch
        for _ in 0..<8 where !row.exists { app.swipeUp() }
        XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
        let title = row.staticTexts.matching(NSPredicate(format: "label == %@", taskTitle)).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5), row.debugDescription)
        return (row, title)
    }

    private func rowPart(matching pattern: String, in row: XCUIElement) -> XCUIElement {
        let part = row.staticTexts.matching(NSPredicate(format: "label MATCHES %@", pattern)).firstMatch
        XCTAssertTrue(part.waitForExistence(timeout: 5), row.debugDescription)
        return part
    }

    /// The totals card is one element, "Completed focus summary".
    private func totalsSummary(in app: XCUIApplication) -> XCUIElement {
        let summary = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Completed focus summary")).firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 10))
        XCTAssertTrue(revealWholly(summary, in: app), "the totals card \(summary.frame) is visible")
        return summary
    }

    /// The card's drawn fill, which can differ from the element frame: the
    /// outermost platform pixels on the row through the element's middle.
    private func drawnTotalsCard(_ summary: XCUIElement, of shot: XCUIScreenshot, app: XCUIApplication) throws -> CGRect {
        let frame = summary.frame
        let fill = try RenderedPixels.rowRuns(atY: frame.midY, from: app.frame.minX, to: app.frame.maxX,
            of: shot, app: app, matching: Self.isPlatform)
        let minX = try XCTUnwrap(fill.first?.lowerBound, "no card fill through \(frame)")
        let maxX = try XCTUnwrap(fill.last?.upperBound)
        return CGRect(x: minX, y: frame.minY, width: maxX - minX, height: frame.height)
    }

    /// The monospaced sky labels of the totals card, line by line: each line
    /// of label text is one band of sky rows, and each letter draws one run
    /// of columns in it. Values are porcelain and draw no band.
    private func totalsLabelLetters(in app: XCUIApplication, shot name: String) throws -> [[ClosedRange<CGFloat>]] {
        let summary = totalsSummary(in: app)
        let shot = XCUIScreen.main.screenshot()
        attachScreenshot(name)
        let card = try drawnTotalsCard(summary, of: shot, app: app)
        let bands = try RenderedPixels.rowBands(in: card, of: shot, app: app, matching: Self.isSky)
        let tallestBand = bands.map { $0.upperBound - $0.lowerBound }.max() ?? 0
        return try bands.filter { ($0.upperBound - $0.lowerBound) * 10 >= tallestBand * 6 }.map { band in
            let line = CGRect(x: card.minX, y: band.lowerBound, width: card.width, height: band.upperBound - band.lowerBound)
            let runs = try RenderedPixels.columnRuns(in: line, of: shot, app: app, matching: Self.isSkyInk)
            let tallest = runs.map(\.height).max() ?? 0
            return runs.filter { $0.height * 10 >= tallest * 6 }.map(\.span)
        }
    }

    /// The card fill, PomodoroughTheme.platform, in 0...255 sRGB.
    private static func isPlatform(_ red: Int, _ green: Int, _ blue: Int) -> Bool {
        abs(red - 20) <= 12 && abs(green - 44) <= 12 && abs(blue - 92) <= 12
    }

    /// The core pixels of the sky labels. Porcelain values blended into the
    /// platform fill never come this close to sky on all three channels.
    private static func isSky(_ red: Int, _ green: Int, _ blue: Int) -> Bool {
        abs(red - 220) <= 8 && abs(green - 234) <= 8 && abs(blue - 241) <= 8
    }

    /// Sky letters with their antialiased edges: well lighter than the fill
    /// and bluer than red, which excludes black, grey and white backgrounds.
    private static func isSkyInk(_ red: Int, _ green: Int, _ blue: Int) -> Bool {
        red + green + blue > 306 && red < 235 && blue > red
    }

    private func openBreakdownChart(_ app: XCUIApplication) -> XCUIElement {
        tapWhenReachable(app.buttons["View focus breakdown"], in: app)
        let chart = chartElement(in: app)
        XCTAssertTrue(chart.waitForExistence(timeout: 10))
        return chart
    }

    private func chartElement(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", Self.chartLabel)).firstMatch
    }

    private func tapWhenReachable(_ element: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(element.waitForExistence(timeout: 10))
        if !element.isHittable { app.swipeUp() }
        XCTAssertTrue(waitUntilHittable(element))
        element.tap()
    }

    private func attachScreenshot(_ name: String) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
