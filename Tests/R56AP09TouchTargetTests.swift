import Foundation
import IrohLib
import SwiftUI
import Testing
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
@testable import Pomodorough

// Pins R56-AP09: bordered controls in NetworkSectionView ("Create invite",
// "Share invite", plus sibling bordered buttons) and RoomMembershipActions
// ("Join another room", "Leave room") must carry a >= 44 pt minimum touch
// target on their label so iOS never renders them ~34-36 pt tall.
@MainActor
@Suite("R56-AP09 bordered control touch targets")
struct R56AP09TouchTargetTests {
    private static let minimumTouchTarget: CGFloat = 44

    @Test func roomMembershipActionsGiveBothBorderedButtons44ptLabelMinimum() throws {
        let actions = RoomMembershipActions(canLeave: true, isLeaving: false, join: {}, leave: {})
        let controls = BorderedControlInspector.inspect(actions.body)
        let titles = Set(controls.map(\.title))
        #expect(titles.contains("Join another room"), "found: \(titles)")
        #expect(titles.contains("Leave room"), "found: \(titles)")
        for control in controls {
            #expect(
                control.minHeight ?? 0 >= Self.minimumTouchTarget,
                "\(control.title) missing label minHeight >= 44 (got \(String(describing: control.minHeight)))"
            )
            #expect(
                control.minWidth ?? 0 >= Self.minimumTouchTarget,
                "\(control.title) missing label minWidth >= 44 (got \(String(describing: control.minWidth)))"
            )
            #expect(!control.hasFixedHeight, "\(control.title) must not hardcode a fixed height")
            #expect(control.hasContentShape, "\(control.title) label missing contentShape")
        }
    }

    @Test func networkSectionWithActiveRoomAndInviteEnforces44ptMinimumOnBorderedControls() async throws {
        let fixture = try RoomTouchTargetFixture()
        defer { fixture.remove() }
        let model = fixture.makeModel()
        #expect(await model.createIrohRoom(name: "Audit Room"))
        try #require(model.preferredRoom != nil)
        try #require(model.replicationMode == .iroh)
        try #require(model.roomInvite != nil)

        let view = NetworkSectionView(
            model: model,
            roomName: .constant(""),
            isCreating: .constant(false),
            join: {}
        )
        let controls = BorderedControlInspector.inspect(view.body)
        let titles = Set(controls.map(\.title))
        for expected in ["Create invite", "Share invite", "Join another room", "Leave room"] {
            #expect(titles.contains(expected), "missing \(expected) in \(titles)")
        }
        for control in controls {
            #expect(
                control.minHeight ?? 0 >= Self.minimumTouchTarget,
                "\(control.title) missing label minHeight >= 44 (got \(String(describing: control.minHeight)))"
            )
            #expect(!control.hasFixedHeight, "\(control.title) must not hardcode a fixed height")
            #expect(control.hasContentShape, "\(control.title) label missing contentShape")
        }
    }

    @Test func networkSectionWithoutRoomKeeps44ptMinimumOnJoinAndCreateButtons() throws {
        let fixture = try RoomTouchTargetFixture()
        defer { fixture.remove() }
        let model = fixture.makeModel()
        try #require(model.preferredRoom == nil)

        let view = NetworkSectionView(
            model: model,
            roomName: .constant(""),
            isCreating: .constant(false),
            join: {}
        )
        let controls = BorderedControlInspector.inspect(view.body)
        let titles = Set(controls.map(\.title))
        #expect(titles.contains("Join with invite"), "found: \(titles)")
        #expect(titles.contains("Create Iroh room"), "found: \(titles)")
        for control in controls {
            #expect(
                control.minHeight ?? 0 >= Self.minimumTouchTarget,
                "\(control.title) missing label minHeight >= 44 (got \(String(describing: control.minHeight)))"
            )
            #expect(!control.hasFixedHeight, "\(control.title) must not hardcode a fixed height")
            #expect(control.hasContentShape, "\(control.title) label missing contentShape")
        }
    }

    @Test func touchTargetPinRejectsMissingOuterOnlyAndFixedHeightControls() {
        let bare = Button("Create invite", systemImage: "ticket") {}
            .buttonStyle(.borderedProminent)
        let outerOnly = Button("Leave room", role: .destructive) {}
            .buttonStyle(.bordered)
            .frame(minHeight: 44)
        let fixedHeight = Button {} label: {
            Label("Share invite", systemImage: "square.and.arrow.up")
                .frame(height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.bordered)

        let bareControls = BorderedControlInspector.inspect(bare)
        #expect(bareControls.count == 1)
        #expect((bareControls.first?.minHeight ?? 0) < Self.minimumTouchTarget)

        let outerControls = BorderedControlInspector.inspect(outerOnly)
        #expect(outerControls.count == 1)
        #expect((outerControls.first?.minHeight ?? 0) < Self.minimumTouchTarget)

        let fixedControls = BorderedControlInspector.inspect(fixedHeight)
        #expect(fixedControls.count == 1)
        #expect(fixedControls.first?.hasFixedHeight == true)
    }

#if os(iOS)
    @Test func roomMembershipActionsMeet44ptHeightAndGrowAtAccessibilitySizesOnIOS() {
        let unbounded = CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        let joinOnly = RoomMembershipActions(canLeave: false, isLeaving: false, join: {}, leave: {})
            .environment(\.dynamicTypeSize, .large)
        let pair = RoomMembershipActions(canLeave: true, isLeaving: false, join: {}, leave: {})
            .environment(\.dynamicTypeSize, .large)
        let pairAX5 = RoomMembershipActions(canLeave: true, isLeaving: false, join: {}, leave: {})
            .environment(\.dynamicTypeSize, .accessibility5)

        let singleSize = UIHostingController(rootView: joinOnly).sizeThatFits(in: unbounded)
        let rowSize = UIHostingController(rootView: pair).sizeThatFits(in: unbounded)
        let stackedSize = UIHostingController(rootView: pair).sizeThatFits(
            in: CGSize(width: rowSize.width * 0.9, height: .greatestFiniteMagnitude)
        )
        let ax5Size = UIHostingController(rootView: pairAX5).sizeThatFits(in: unbounded)

        #expect(singleSize.height >= Self.minimumTouchTarget, "single button \(singleSize)")
        #expect(rowSize.height >= Self.minimumTouchTarget, "row \(rowSize)")
        #expect(stackedSize.height >= Self.minimumTouchTarget * 2, "stacked \(stackedSize)")
        #expect(ax5Size.height > rowSize.height, "AX5 should grow past single-row height: \(ax5Size)")
    }
#elseif os(macOS)
    @Test func roomMembershipActionsHostCleanlyOnMacOS() {
        let standard = NSHostingView(
            rootView: RoomMembershipActions(canLeave: true, isLeaving: false, join: {}, leave: {})
                .environment(\.dynamicTypeSize, .large)
        )
        let ax5 = NSHostingView(
            rootView: RoomMembershipActions(canLeave: true, isLeaving: false, join: {}, leave: {})
                .environment(\.dynamicTypeSize, .accessibility5)
        )
        #expect(standard.fittingSize.width > 0 && standard.fittingSize.height > 0)
        #expect(ax5.fittingSize.height > standard.fittingSize.height)
    }
#endif
}

private struct InspectedBorderedControl {
    let title: String
    let minWidth: CGFloat?
    let minHeight: CGFloat?
    let hasFixedHeight: Bool
    let hasContentShape: Bool
}

@MainActor
private enum BorderedControlInspector {
    static func inspect(_ root: Any) -> [InspectedBorderedControl] {
        var found: [InspectedBorderedControl] = []
        var visited = ViewMirrorVisited()
        walk(root, insideBorderedStyle: false, visited: &visited, into: &found)
        return found
    }

    private static func walk(
        _ value: Any,
        insideBorderedStyle: Bool,
        visited: inout ViewMirrorVisited,
        into found: inout [InspectedBorderedControl]
    ) {
        let typeName = String(describing: type(of: value))
        if !typeName.hasPrefix("ModifiedContent<") && typeName.contains("ConfirmationDialog") {
            return
        }
        if let actions = value as? RoomMembershipActions {
            walk(actions.body, insideBorderedStyle: insideBorderedStyle, visited: &visited, into: &found)
            return
        }
        if isBorderedStyleWrapper(value, typeName: typeName) {
            for child in Mirror(reflecting: value).children where child.label == "content" {
                walk(child.value, insideBorderedStyle: true, visited: &visited, into: &found)
            }
            return
        }
        if insideBorderedStyle && (typeName.hasPrefix("Button<") || typeName.hasPrefix("ShareLink<")) {
            found.append(analyzeControl(value))
            return
        }
        guard visited.shouldDescend(into: value) else {
            return
        }
        for child in Mirror(reflecting: value).children {
            walk(child.value, insideBorderedStyle: insideBorderedStyle, visited: &visited, into: &found)
        }
    }

    private static func isBorderedStyleWrapper(_ value: Any, typeName: String) -> Bool {
        guard typeName.hasPrefix("ModifiedContent<") else { return false }
        for child in Mirror(reflecting: value).children where child.label == "modifier" {
            let modifierType = String(describing: type(of: child.value))
            if modifierType.contains("BorderedButtonStyle")
                || modifierType.contains("BorderedProminentButtonStyle") {
                return true
            }
        }
        return false
    }

    private static func analyzeControl(_ control: Any) -> InspectedBorderedControl {
        let labelRoot = Mirror(reflecting: control).children.first { $0.label == "label" }?.value ?? control
        var minWidth: CGFloat?
        var minHeight: CGFloat?
        var hasFixedHeight = false
        var hasContentShape = false
        var texts: [String] = []
        var visited = ViewMirrorVisited()
        var stack: [Any] = [labelRoot]

        while let current = stack.popLast() {
            let typeName = String(describing: type(of: current))
            if typeName.contains("_FlexFrameLayout") {
                for child in Mirror(reflecting: current).children {
                    if child.label == "minWidth", let value = unwrapCGFloat(child.value) {
                        minWidth = max(minWidth ?? 0, value)
                    } else if child.label == "minHeight", let value = unwrapCGFloat(child.value) {
                        minHeight = max(minHeight ?? 0, value)
                    }
                }
            } else if typeName.contains("_FrameLayout") {
                for child in Mirror(reflecting: current).children where child.label == "height" {
                    if unwrapCGFloat(child.value) != nil {
                        hasFixedHeight = true
                    }
                }
            } else if typeName.contains("ContentShape") {
                hasContentShape = true
            } else if let key = current as? LocalizedStringKey, let keyString = extractLocalizedKey(key) {
                texts.append(keyString)
            } else if typeName == "Text" {
                texts.append(contentsOf: extractTextStrings(current))
                continue
            }
            guard visited.shouldDescend(into: current) else { continue }
            for child in Mirror(reflecting: current).children {
                stack.append(child.value)
            }
        }

        return InspectedBorderedControl(
            title: texts.first ?? "",
            minWidth: minWidth,
            minHeight: minHeight,
            hasFixedHeight: hasFixedHeight,
            hasContentShape: hasContentShape
        )
    }

    private static func unwrapCGFloat(_ value: Any) -> CGFloat? {
        if let cgFloat = value as? CGFloat { return cgFloat }
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional, let wrapped = mirror.children.first?.value {
            return wrapped as? CGFloat
        }
        return nil
    }

    private static func extractLocalizedKey(_ key: LocalizedStringKey) -> String? {
        for child in Mirror(reflecting: key).children where child.label == "key" {
            return child.value as? String
        }
        return nil
    }

    private static func extractTextStrings(_ text: Any) -> [String] {
        var found: [String] = []
        var visited = ViewMirrorVisited()
        var stack: [Any] = [text]
        while let current = stack.popLast() {
            if let key = current as? LocalizedStringKey, let keyString = extractLocalizedKey(key) {
                found.append(keyString)
                continue
            }
            if let verbatim = current as? String, !verbatim.isEmpty {
                found.append(verbatim)
                continue
            }
            guard visited.shouldDescend(into: current) else { continue }
            for child in Mirror(reflecting: current).children {
                stack.append(child.value)
            }
        }
        return found
    }
}

@MainActor
private struct RoomTouchTargetFixture {
    let suite: String
    let defaults: UserDefaults
    let directory: URL
    let roomStore: IrohRoomStore
    let ticket: String

    init() throws {
        suite = "PomodoroughTests.R56AP09.\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suite))
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        roomStore = IrohRoomStore(
            fileURL: directory.appendingPathComponent("iroh-rooms.json"),
            secretStore: PreviewRoomSecretStore()
        )
        let identity = try SecretKey.fromBytes(bytes: Data(repeating: 41, count: 32))
        let address = EndpointAddr(id: identity.public(), relayUrl: nil, addresses: [])
        ticket = try EndpointTicket.fromAddr(addr: address).description
    }

    func makeModel() -> AppModel {
        let stubService = StubRoomService(ticket: ticket)
        return AppModel(
            api: APIClient(keychain: PreviewTokenStore()),
            defaults: defaults,
            roomStore: roomStore,
            endpointKeyStore: PreviewEndpointKeyStore(),
            roomServiceFactory: { _ in stubService },
            alarmScheduler: RecordingAlarmScheduler(),
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            retryDelay: .seconds(3600)
        )
    }

    func remove() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}

private actor StubRoomService: RoomReplicationServing {
    let ticket: String
    init(ticket: String) { self.ticket = ticket }
    func start(_ context: IrohServiceContext) async throws -> String { ticket }
    func stop() async {}
    func currentEndpointTicket() async throws -> String { ticket }
    func syncNow() async {}
    func foregroundSync() async -> RoomSyncOutcome { .synchronizedWithPeer }
    func markConflict(roomID: String?) async {}
    func join(invite: IrohRoomInvite) async throws {}
}
