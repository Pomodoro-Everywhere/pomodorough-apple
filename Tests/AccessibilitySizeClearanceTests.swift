import Foundation
import SwiftUI
import Testing
@testable import Pomodorough

#if os(iOS)
import UIKit

// IOS27-18: at accessibility sizes the stepper symbols and the launch
// caption must keep clear of their neighbours and the screen edge.
@Suite("Accessibility size clearance")
@MainActor
struct AccessibilitySizeClearanceTests {
    private func fittingSize(_ view: some View, width: CGFloat = .greatestFiniteMagnitude) -> CGSize {
        let host = UIHostingController(rootView: view)
        return host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
    }

    @Test func stepButtonKeepsTouchMinimumAtDefaultSize() {
        let size = fittingSize(
            StepButton(title: "Increase focus duration", symbol: "plus", action: {})
                .environment(\.dynamicTypeSize, .large)
        )
        #expect(abs(size.width - 44) < 0.5, "default step button \(size)")
        #expect(abs(size.height - 44) < 0.5, "default step button \(size)")
    }

    @Test func stepButtonGrowsAroundItsSymbolAtAccessibilitySizes() {
        let size = fittingSize(
            StepButton(title: "Increase focus duration", symbol: "plus", action: {})
                .environment(\.dynamicTypeSize, .accessibility5)
        )
        // The symbol alone outgrows 44 pt here; a fixed box clipped it
        // against the minutes text and the stepper border.
        #expect(size.width > 44, "AX5 step button \(size)")
    }

    /// The launch content stays off the outer columns of a phone-wide
    /// launch screen at the largest text size. The light page is the brand
    /// sky, so every pixel that is not sky is content.
    @Test func launchCaptionKeepsScreenMargins() throws {
        let width: CGFloat = 375
        let view = LaunchView()
            .environment(\.dynamicTypeSize, .accessibility5)
            .frame(width: width, height: 667)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        let margin = try contentFreeMargin(in: image)
        #expect(margin >= 16, "caption margin \(margin) pt at AX5")
    }

    /// Smallest distance from either side to a pixel away from the sky colour.
    private func contentFreeMargin(in image: CGImage) throws -> Int {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let drawn: Void? = bytes.withUnsafeMutableBytes { storage in
            guard let context = CGContext(data: storage.baseAddress, width: image.width,
                height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        try #require(drawn != nil)
        let sky = PomodoroughTheme.skySRGB
        let target = [Int(sky.red * 255), Int(sky.green * 255), Int(sky.blue * 255)]
        var margin = image.width
        for offset in stride(from: 0, to: bytes.count, by: 4) {
            let pixel = [Int(bytes[offset]), Int(bytes[offset + 1]), Int(bytes[offset + 2])]
            guard zip(pixel, target).contains(where: { abs($0 - $1) > 12 }) else { continue }
            let column = (offset / 4) % image.width
            margin = min(margin, column, image.width - 1 - column)
        }
        return margin
    }
}
#endif

// R56-AP14: LaunchView labels its ProgressView for VoiceOver, and tab/join
// transitions respect @Environment(\.accessibilityReduceMotion).
@Suite("R56-AP14 launch accessibility and reduce motion")
struct R56AP14AccessibilityAndReduceMotionTests {
    private static var viewsDirectory: URL {
        URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Sources/Views")
    }

    @MainActor
    @Test func launchViewProgressExposesLocalizedAccessibilityLabel() throws {
        #expect(LaunchView.loadingAccessibilityLabel == "Loading workspace")
        let source = try String(
            contentsOf: Self.viewsDirectory.appending(path: "LaunchView.swift"),
            encoding: .utf8
        )
        let code = CompactSwiftCode(source: source)
        #expect(code.calls(to: "ProgressView(").count == 1)
        let labels = code.calls(to: "accessibilityLabel(")
        #expect(labels.count == 1)
        #expect(labels.first?.arguments == ["Self.loadingAccessibilityLabel"])

        let renderer = ImageRenderer(content: LaunchView().frame(width: 320, height: 480))
        renderer.scale = 1
        #expect(renderer.cgImage != nil)
    }

    @Test(arguments: ["ModernTabs.swift", "LegacyTabs.swift"])
    func tabContainersGuardSelectionAnimationWithReduceMotion(fileName: String) throws {
        let source = try String(
            contentsOf: Self.viewsDirectory.appending(path: fileName),
            encoding: .utf8
        )
        let code = CompactSwiftCode(source: source)
        let reduceMotionEnv = code.calls(to: "Environment(")
            .filter { $0.arguments == ["\\.accessibilityReduceMotion"] }
        #expect(!reduceMotionEnv.isEmpty, "\(fileName) must read @Environment(\\.accessibilityReduceMotion)")

        let animations = code.calls(to: "animation(")
        #expect(!animations.isEmpty, "\(fileName) should keep its tab selection animation")
        for call in animations {
            let firstArg = try #require(call.arguments.first)
            #expect(
                firstArg.hasPrefix("reduceMotion?nil:"),
                "\(fileName):\(call.line) must guard .animation with reduceMotion"
            )
        }
    }

    @MainActor
    @Test func joinIrohRoomViewGuardsRevealAnimationWithReduceMotion() throws {
        let source = try String(
            contentsOf: Self.viewsDirectory.appending(path: "JoinIrohRoomView.swift"),
            encoding: .utf8
        )
        let code = CompactSwiftCode(source: source)
        let reduceMotionEnv = code.calls(to: "Environment(")
            .filter { $0.arguments == ["\\.accessibilityReduceMotion"] }
        #expect(!reduceMotionEnv.isEmpty, "JoinIrohRoomView must read @Environment(\\.accessibilityReduceMotion)")
        #expect(
            code.lines(ofIdentifiersStartingWith: "withAnimation{").isEmpty,
            "JoinIrohRoomView must not use unguarded withAnimation { ... }"
        )

        let withAnimations = code.calls(to: "withAnimation(")
        #expect(withAnimations.count == 1)
        let firstArg = try #require(withAnimations.first?.arguments.first)
        #expect(firstArg.hasPrefix("reduceMotion?nil:"))

#if os(iOS)
        let host = UIHostingController(rootView: JoinIrohRoomView(model: AppModel.preview(.local)))
        let size = host.sizeThatFits(in: CGSize(width: 520, height: 460))
        #expect(size.width > 0 && size.height > 0)
#else
        let view = JoinIrohRoomView(model: AppModel.preview(.local))
            .frame(width: 520, height: 460)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        #expect(renderer.cgImage != nil)
#endif
    }
}

#if os(iOS) || os(macOS)
import IrohLib
#if os(macOS)
import AppKit
#endif

// Pins R56-AP10: HistoryRow, NetworkSectionView, and PermissionIntroductionCard
// must not clip scaled glyphs inside fixed icon/badge frames (44x44 / 52x52 /
// 46x46) and must reflow horizontal rows into vertical VStack layouts at
// accessibility Dynamic Type sizes.
@MainActor
@Suite("R56-AP10 accessibility icon boxes and reflow")
struct R56AP10AccessibilityIconBoxTests {
    @Test func fixedFrameInspectorCatchesClippingBoxes() {
        let clipped44 = Text("SB").frame(width: 44, height: 44)
        let clipped52 = Image(systemName: "network").frame(width: 52, height: 52)
        let clipped46 = Image(systemName: "bell.badge.fill").frame(width: 46, height: 46)
        let flexible = Image(systemName: "bell.badge.fill").padding(10).frame(minWidth: 44, minHeight: 44)

        #expect(FixedFrameInspector.fixedFrames(in: clipped44) == [FixedFrameBox(width: 44, height: 44)])
        #expect(FixedFrameInspector.fixedFrames(in: clipped52) == [FixedFrameBox(width: 52, height: 52)])
        #expect(FixedFrameInspector.fixedFrames(in: clipped46) == [FixedFrameBox(width: 46, height: 46)])
        #expect(FixedFrameInspector.fixedFrames(in: flexible).isEmpty)
    }

    @Test func targetViewsContainNoFixedWidthOrHeightFrames() async throws {
        let historyRow = HistoryRow(item: Self.sampleHistoryItem, taskContext: "Quarterly planning review")
        #expect(FixedFrameInspector.fixedFrames(in: historyRow.body).isEmpty)

        let permissionCard = Self.samplePermissionCard
        #expect(FixedFrameInspector.fixedFrames(in: permissionCard.body).isEmpty)

        let fixture = try AXIconBoxRoomFixture()
        defer { fixture.remove() }
        let model = fixture.makeModel()
        let emptyNetwork = NetworkSectionView(
            model: model,
            roomName: .constant(""),
            isCreating: .constant(false),
            join: {}
        )
        #expect(FixedFrameInspector.fixedFrames(in: emptyNetwork.body).isEmpty)

        #expect(await model.createIrohRoom(name: "Accessibility Audit Room"))
        let roomNetwork = NetworkSectionView(
            model: model,
            roomName: .constant(""),
            isCreating: .constant(false),
            join: {}
        )
        #expect(FixedFrameInspector.fixedFrames(in: roomNetwork.body).isEmpty)
    }

    @Test(arguments: [DynamicTypeSize.accessibility3, .accessibility5])
    func permissionIntroductionCardReflowsAndGrowsAtAccessibilitySizes(size: DynamicTypeSize) {
        let standard = Self.measuredSize(Self.samplePermissionCard, width: 345, dynamicType: .large)
        let accessible = Self.measuredSize(Self.samplePermissionCard, width: 345, dynamicType: size)

        #expect(standard.width > 0 && standard.height > 0)
        #expect(accessible.width <= 346, "\(size): card overflowed width: \(accessible)")
        #expect(
            accessible.height > standard.height,
            "\(size): expected VStack reflow to grow height past \(standard.height), got \(accessible.height)"
        )
    }

    @Test(arguments: [DynamicTypeSize.accessibility3, .accessibility5])
    func historyRowReflowsAndGrowsAtAccessibilitySizes(size: DynamicTypeSize) {
        let row = HistoryRow(item: Self.sampleHistoryItem, taskContext: "Quarterly planning review")
        let standard = Self.measuredSize(row, width: 345, dynamicType: .large)
        let accessible = Self.measuredSize(row, width: 345, dynamicType: size)

        #expect(standard.width > 0 && standard.height > 0)
        #expect(accessible.width <= 346, "\(size): history row overflowed width: \(accessible)")
        #expect(
            accessible.height > standard.height,
            "\(size): expected AX history row to grow height past \(standard.height), got \(accessible.height)"
        )
    }

    @Test(arguments: [DynamicTypeSize.accessibility3, .accessibility5])
    func networkSectionWithActiveRoomReflowsAndGrowsAtAccessibilitySizes(size: DynamicTypeSize) async throws {
        let fixture = try AXIconBoxRoomFixture()
        defer { fixture.remove() }
        let model = fixture.makeModel()
        #expect(await model.createIrohRoom(name: "Quarterly Replication Room"))
        try #require(model.preferredRoom != nil)

        let view = NetworkSectionView(
            model: model,
            roomName: .constant(""),
            isCreating: .constant(false),
            join: {}
        )
        let standard = Self.measuredSize(view, width: 375, dynamicType: .large)
        let accessible = Self.measuredSize(view, width: 375, dynamicType: size)

        #expect(standard.width > 0 && standard.height > 0)
        #expect(accessible.width <= 376, "\(size): network section overflowed width: \(accessible)")
        #expect(
            accessible.height > standard.height,
            "\(size): expected AX network section to reflow taller than \(standard.height), got \(accessible.height)"
        )
    }

    private static var samplePermissionCard: PermissionIntroductionCard {
        PermissionIntroductionCard(
            icon: "bell.badge.fill",
            title: "Notifications",
            detail: "Sends an alert when an interval ends.",
            color: PomodoroughTheme.sky
        )
    }

    private static var sampleHistoryItem: HistoryItem {
        HistoryItem(
            id: "r56-ap10-history",
            timerId: "r56-ap10-timer",
            commandId: nil,
            taskId: nil,
            phase: .shortBreak,
            status: CanonicalTimerStatus.completed.rawValue,
            plannedDurationMs: 5 * 60_000,
            completedAt: Date(timeIntervalSince1970: 1_795_000_000),
            endedAt: nil,
            elapsedMs: nil
        )
    }

    private static func measuredSize<V: View>(_ view: V, width: CGFloat, dynamicType: DynamicTypeSize) -> CGSize {
        let configured = view.environment(\.dynamicTypeSize, dynamicType)
#if os(iOS)
        let host = UIHostingController(rootView: configured)
        return host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
#elseif os(macOS)
        let host = NSHostingView(rootView: configured.frame(maxWidth: width))
        return host.fittingSize
#endif
    }
}

private struct FixedFrameBox: Equatable {
    let width: CGFloat?
    let height: CGFloat?
}

@MainActor
private enum FixedFrameInspector {
    static func fixedFrames(in root: Any) -> [FixedFrameBox] {
        var found: [FixedFrameBox] = []
        var visited = ViewMirrorVisited()
        var stack: [Any] = [root]
        while let current = stack.popLast() {
            let typeName = String(describing: type(of: current))
            if !typeName.hasPrefix("ModifiedContent<") && typeName.contains("ConfirmationDialog") {
                continue
            }
            if typeName.contains("_FrameLayout") {
                let box = extractBox(from: current)
                if box.width != nil || box.height != nil {
                    found.append(box)
                }
            }
            guard visited.shouldDescend(into: current) else {
                continue
            }
            for child in Mirror(reflecting: current).children {
                stack.append(child.value)
            }
        }
        return found
    }

    private static func extractBox(from layout: Any) -> FixedFrameBox {
        var width: CGFloat?
        var height: CGFloat?
        for child in Mirror(reflecting: layout).children {
            if child.label == "width" {
                width = unwrapCGFloat(child.value)
            } else if child.label == "height" {
                height = unwrapCGFloat(child.value)
            }
        }
        return FixedFrameBox(width: width, height: height)
    }

    private static func unwrapCGFloat(_ value: Any) -> CGFloat? {
        if let cgFloat = value as? CGFloat { return cgFloat }
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional, let wrapped = mirror.children.first?.value {
            return wrapped as? CGFloat
        }
        return nil
    }
}

@MainActor
private struct AXIconBoxRoomFixture {
    let suite: String
    let defaults: UserDefaults
    let directory: URL
    let roomStore: IrohRoomStore
    let ticket: String

    init() throws {
        suite = "PomodoroughTests.R56AP10.\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suite))
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        roomStore = IrohRoomStore(
            fileURL: directory.appendingPathComponent("iroh-rooms.json"),
            secretStore: PreviewRoomSecretStore()
        )
        let identity = try SecretKey.fromBytes(bytes: Data(repeating: 42, count: 32))
        let address = EndpointAddr(id: identity.public(), relayUrl: nil, addresses: [])
        ticket = try EndpointTicket.fromAddr(addr: address).description
    }

    func makeModel() -> AppModel {
        let stubService = AXIconBoxStubRoomService(ticket: ticket)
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

private actor AXIconBoxStubRoomService: RoomReplicationServing {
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
#endif
