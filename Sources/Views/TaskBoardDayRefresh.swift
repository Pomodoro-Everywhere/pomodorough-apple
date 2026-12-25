import Combine
import SwiftUI

#if os(iOS)
import UIKit
#endif

/// Keeps the Tasks board's day current: at the next local midnight, and
/// when the calendar day, the time zone or the system clock changes.
struct TaskBoardDayRefresh: ViewModifier {
    @Binding var today: Date
    var now: () -> Date = { Date.now }

    func body(content: Content) -> some View {
        content
            .task(id: today) {
                let midnight = Self.nextMidnight(after: today)
                let delay = midnight.timeIntervalSince(now())
                guard delay > 0 else {
                    today = now()
                    return
                }
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                today = now()
            }
            .onReceive(Self.mainThreadPublisher(for: .NSCalendarDayChanged)) { _ in
                today = now()
            }
            .onReceive(Self.mainThreadPublisher(for: .NSSystemTimeZoneDidChange)) { _ in
                today = now()
            }
            .onReceive(Self.mainThreadPublisher(for: Self.clockChange)) { _ in
                today = now()
            }
    }

    static func nextMidnight(after date: Date, calendar: Calendar = .current) -> Date {
        calendar.nextDate(
            after: date,
            matching: DateComponents(hour: 0, minute: 0),
            matchingPolicy: .nextTime
        ) ?? date.addingTimeInterval(24 * 60 * 60)
    }

    static func mainThreadPublisher(
        for name: Notification.Name,
        center: NotificationCenter = .default
    ) -> Publishers.ReceiveOn<NotificationCenter.Publisher, DispatchQueue> {
        center
            .publisher(for: name)
            .receive(on: DispatchQueue.main)
    }

#if os(iOS)
    static let clockChange = UIApplication.significantTimeChangeNotification
#else
    static let clockChange = Notification.Name.NSSystemClockDidChange
#endif
}
