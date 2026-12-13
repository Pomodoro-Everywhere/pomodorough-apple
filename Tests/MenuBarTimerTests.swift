import Combine
import Foundation
import Testing
#if os(iOS)
import UIKit
#endif
@testable import Pomodorough

#if os(macOS)
@Suite("Menu bar timer presentation")
struct MenuBarTimerTests {
    @Test
    func countdownRoundsUpAndTotalRoundsDown() {
        #expect(MenuBarTimerStatus.clock(59.2, roundingUp: true) == "1:00")
        #expect(MenuBarTimerStatus.clock(59.2, roundingUp: false) == "0:59")
        #expect(MenuBarTimerStatus.clock(-1, roundingUp: true) == "0:00")
        #expect(MenuBarTimerStatus.clock(3661, roundingUp: false) == "1:01:01")
    }

    @Test
    func displayModesKeepTotalDistinct() {
        #expect(MenuBarTimerDisplay.current.text(current: "24:59", total: "1:00:01") == "24:59")
        #expect(MenuBarTimerDisplay.total.text(current: "24:59", total: "1:00:01") == "Σ 1:00:01")
        #expect(MenuBarTimerDisplay.both.text(current: "24:59", total: "1:00:01") == "24:59 · Σ 1:00:01")
    }

    @Test
    func iconsDistinguishFocusBreakAndPause() {
        #expect(status(.focus, .running).symbol == "timer")
        #expect(status(.shortBreak, .running).symbol == "cup.and.saucer")
        #expect(status(.longBreak, .running).symbol == "cup.and.saucer")
        #expect(status(.focus, .paused).symbol == "pause.circle")
    }

    @Test
    @MainActor
    func calendarDayChangeFromBackgroundUpdatesDateOnMainActor() async {
        let center = NotificationCenter()
        let dayOne = Date(timeIntervalSince1970: 1_760_000_000)
        let dayTwo = dayOne.addingTimeInterval(86_400)
        var currentDate = dayOne
        let clock = MenuBarTimerClock(notificationCenter: center) { currentDate }

        #expect(clock.date == dayOne)
        currentDate = dayTwo

        var subscription: AnyCancellable?
        let observed: (onMainThread: Bool, date: Date) = await withCheckedContinuation { continuation in
            var resumed = false
            subscription = clock.$date
                .dropFirst()
                .sink { newDate in
                    guard !resumed else { return }
                    resumed = true
                    MainActor.assertIsolated()
                    continuation.resume(returning: (Thread.isMainThread, newDate))
                }

            DispatchQueue.global(qos: .userInitiated).async {
                precondition(!Thread.isMainThread)
                center.post(name: .NSCalendarDayChanged, object: nil)
            }
        }
        subscription?.cancel()

        #expect(observed.onMainThread)
        #expect(observed.date == dayTwo)
        #expect(clock.date == dayTwo)
    }

    private func status(_ phase: TimerPhase, _ status: CanonicalTimer.Status) -> MenuBarTimerStatus {
        MenuBarTimerStatus(phase: phase, status: status, remaining: 300, total: 1500)
    }
}
#endif

@Suite("Task board day refresh")
struct TaskBoardDayRefreshTests {
#if os(iOS)
    private static let platformClockChangeNotification = UIApplication.significantTimeChangeNotification
#else
    private static let platformClockChangeNotification = Notification.Name.NSSystemClockDidChange
#endif

    private static let refreshNotifications: [Notification.Name] = [
        .NSCalendarDayChanged,
        .NSSystemTimeZoneDidChange,
        platformClockChangeNotification,
    ]

    @Test(arguments: TaskBoardDayRefreshTests.refreshNotifications)
    @MainActor
    func backgroundNotificationDeliversOnMainThread(name: Notification.Name) async {
        let center = NotificationCenter()
        let publisher = TaskBoardDayRefresh.mainThreadPublisher(for: name, center: center)
        #expect(publisher.scheduler === DispatchQueue.main)
        #expect(publisher.upstream.center === center)
        #expect(publisher.upstream.name == name)

        var subscription: AnyCancellable?
        let observed: (onMainThread: Bool, name: Notification.Name) = await withCheckedContinuation { continuation in
            var resumed = false
            subscription = publisher.sink { notification in
                guard !resumed else { return }
                resumed = true
                MainActor.assertIsolated()
                continuation.resume(returning: (Thread.isMainThread, notification.name))
            }

            DispatchQueue.global(qos: .userInitiated).async {
                precondition(!Thread.isMainThread)
                center.post(name: name, object: nil)
            }
        }
        subscription?.cancel()

        #expect(observed.onMainThread)
        #expect(observed.name == name)
    }

    @Test
    @MainActor
    func defaultCenterAndPlatformClockChangeMatchContract() {
        let publisher = TaskBoardDayRefresh.mainThreadPublisher(for: .NSCalendarDayChanged)
        #expect(publisher.upstream.center === NotificationCenter.default)
        #expect(publisher.scheduler === DispatchQueue.main)
        #expect(TaskBoardDayRefresh.clockChange == Self.platformClockChangeNotification)
    }

    @Test
    func bodyWiresAllThreeNotificationsThroughMainThreadPublisher() throws {
        let sourceURL = URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Sources/Views/TaskBoardDayRefresh.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        let bodyCode = CompactSwiftCode(source: try extractBodySource(from: source))

        let receiveCalls = bodyCode.calls(to: "onReceive(")
        #expect(receiveCalls.count == 3)
        #expect(
            receiveCalls.map(\.arguments) == [
                ["Self.mainThreadPublisher(for:.NSCalendarDayChanged)"],
                ["Self.mainThreadPublisher(for:.NSSystemTimeZoneDidChange)"],
                ["Self.mainThreadPublisher(for:Self.clockChange)"],
            ]
        )
        #expect(bodyCode.calls(to: "publisher(").isEmpty)
    }

    private func extractBodySource(from source: String) throws -> String {
        let scrubbed = String(decoding: SwiftCodeText.code(of: source), as: UTF8.self)
        let signature = try #require(scrubbed.range(of: "func body(content: Content)"))
        let openBrace = try #require(scrubbed[signature.upperBound...].firstIndex(of: "{"))
        var depth = 0
        var cursor = openBrace
        while cursor < scrubbed.endIndex {
            let character = scrubbed[cursor]
            if character == "{" { depth += 1 }
            if character == "}" {
                depth -= 1
                if depth == 0 { return String(scrubbed[openBrace...cursor]) }
            }
            cursor = scrubbed.index(after: cursor)
        }
        Issue.record("Unterminated body(content:) block in TaskBoardDayRefresh.swift")
        return ""
    }
}
