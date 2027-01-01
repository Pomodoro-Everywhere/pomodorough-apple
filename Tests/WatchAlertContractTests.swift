import Foundation
import Testing

/// AP48/AP46: watch alert strings stay localized and commandError clears on
/// success. Runs in the macOS/iOS bundle without a watchOS test host.
struct WatchAlertContractTests {
    static let alertKeys = [
        "iPhone connection is not ready. Try again shortly.",
        "Connect to your iPhone to start a timer. Start was not queued.",
        "Could not confirm Start. Check your iPhone before trying again. Start was not queued.",
        "This timer changed on your iPhone. Refreshing status.",
    ]

    static let watchAndWidgetKeys = [
        "Timer control",
        "Try again",
        "Short break",
        "Long break",
        "Focus",
        "Paused",
        "Ready",
        "Running",
        "%@, %@",
        "Pause",
        "Resume",
        "Start",
        "Finish timer",
        "Finish this timer?",
        "Cancel",
        "%@ remaining",
        "%lldm",
        "<1m",
        "Less than 1 minute remaining",
        "%lld minutes remaining",
        "Not connected",
        "iPhone unreachable, showing last synced timer",
        "Open Pomodorough on iPhone",
        "watch.phone_unavailable.two_line",
        "watch.phone_unavailable.three_line",
        "Open timer",
        "Time remaining",
        "Time remaining, paused",
        "Complete",
        "Pomodorough Timer",
        "Your current focus or break timer, on your Home Screen or in StandBy.",
        "Skip",
    ]

    @Test
    func alertStringsUseLocalizedAPI() throws {
        let source = try watchSource()
        for key in Self.alertKeys {
            #expect(source.contains("String(localized: \"\(key)\")"), "missing localized: \(key)")
        }
        #expect(!source.contains("commandError = \""), "raw commandError literal")
    }

    @Test
    func commandErrorClearedOnSuccessAndIngest() throws {
        let source = try watchSource()
        let clears = source.components(separatedBy: "commandError = nil").count - 1
        #expect(clears >= 3, "clear on live send, queued delivery, and ingest")
    }

    @Test
    func alertKeysInShippingCatalogAndPseudoFixture() throws {
        try assertCatalogAndPseudoFixture(contain: Self.alertKeys)
    }

    @Test
    func watchAndWidgetKeysInShippingCatalogAndPseudoFixture() throws {
        try assertCatalogAndPseudoFixture(contain: Self.watchAndWidgetKeys)
        let root = repoRoot()
        let catalog = try loadJSON(root.appending(path: "Resources/Localizable.xcstrings"))
        let pseudo = try loadJSON(root.appending(path: "UITests/Fixtures/Localizable.ar-XB.json"))
        let shipping = try #require(catalog["strings"] as? [String: Any])
        let fixture = try #require(pseudo["strings"] as? [String: Any])
        let pluralKey = "%lld minutes remaining"
        let enPlural = try #require(
            (((shipping[pluralKey] as? [String: Any])?["localizations"] as? [String: Any])?["en"] as? [String: Any])?["variations"] as? [String: Any]
        )["plural"] as? [String: Any]
        #expect(Set((enPlural ?? [:]).keys).isSuperset(of: ["one", "other"]))
        let arPlural = try #require(
            ((fixture[pluralKey] as? [String: Any])?["variations"] as? [String: Any])?["plural"] as? [String: Any]
        )
        #expect(Set(arPlural.keys).isSuperset(of: ["zero", "one", "two", "few", "many", "other"]))
    }

    @Test
    func watchAndLiveActivityTargetsIncludeLocalizationCatalog() throws {
        let root = repoRoot()
        let projectYML = try String(contentsOf: root.appending(path: "project.yml"), encoding: .utf8)
        let pbxproj = try String(
            contentsOf: root.appending(path: "Pomodorough.xcodeproj/project.pbxproj"),
            encoding: .utf8
        )
        for target in ["PomodoroughLiveActivity", "Pomodorough-watchOS"] {
            let block = try #require(yamlTargetBlock(in: projectYML, target: target), "missing \(target)")
            #expect(block.contains("path: Resources/Localizable.xcstrings"), "\(target) omits xcstrings")
            #expect(block.contains("buildPhase: resources"), "\(target) omits resources buildPhase")
            #expect(pbxTargetIncludesCatalog(in: pbxproj, target: target), "pbxproj \(target) omits xcstrings")
        }
    }

    @Test
    func watchAndLiveActivityViewsUseLocalizedAPIs() throws {
        let root = repoRoot()
        let watchView = try String(contentsOf: root.appending(path: "Watch/WatchTimerView.swift"), encoding: .utf8)
        let phase = try String(contentsOf: root.appending(path: "Sources/TimerPhase.swift"), encoding: .utf8)
        let taskSelection = try String(
            contentsOf: root.appending(path: "Sources/WatchTaskSelection.swift"),
            encoding: .utf8
        )
        // DESIGN.md §6: the caption shows the task first and falls back to the localized phase title.
        #expect(watchView.contains("dialCaption(header.title, sky: sky"))
        #expect(watchView.contains("WatchTaskSelection.headerTitle("))
        #expect(taskSelection.contains("return (phase.title, false)"))
        #expect(taskSelection.contains("String(localized: \"No task\")"))
        #expect(phase.contains("String(localized: \"Short break\")"))
        #expect(phase.contains("String(localized: \"Long break\")"))
        #expect(phase.contains("String(localized: \"Focus\")"))
        #expect(watchView.contains("String(localized: \"Paused\")"))
        #expect(watchView.contains("String(localized: \"Ready\")"))
        #expect(watchView.contains("String(localized: \"Running\")"))
        #expect(watchView.contains("String(localized: \"\\(phase.title), \\(spoken)\")"))
        #expect(!watchView.contains("case \"short_break\": \"Short break\""))
        #expect(!watchView.contains("status.isEmpty ? \"Running\""))

        let formatting = try String(contentsOf: root.appending(path: "Watch/WatchTimerFormatting.swift"), encoding: .utf8)
        #expect(formatting.contains("String(localized: \"\\(text) remaining\")"))
        #expect(formatting.contains("String(localized: \"\\(minutes) minutes remaining\")"))
        #expect(formatting.contains("String(localized: \"Less than 1 minute remaining\")"))
        #expect(!formatting.contains("minutes == 1 ? \"minute\" : \"minutes\""))

        let liveActivity = try String(contentsOf: root.appending(path: "LiveActivity/TimerLiveActivity.swift"), encoding: .utf8)
        #expect(liveActivity.contains("String(localized: \"Time remaining, paused\")"))
        #expect(liveActivity.contains("String(localized: \"Time remaining\")"))
        #expect(!liveActivity.contains("display.paused ? \"Time remaining, paused\" : \"Time remaining\""))
    }

    private func assertCatalogAndPseudoFixture(contain keys: [String]) throws {
        let root = repoRoot()
        let catalog = try loadJSON(root.appending(path: "Resources/Localizable.xcstrings"))
        let pseudo = try loadJSON(root.appending(path: "UITests/Fixtures/Localizable.ar-XB.json"))
        let shipping = try #require(catalog["strings"] as? [String: Any])
        let fixture = try #require(pseudo["strings"] as? [String: Any])
        for key in keys {
            let entry = try #require(shipping[key] as? [String: Any], "shipping: \(key)")
            let localizations = try #require(entry["localizations"] as? [String: Any])
            let english = try #require(localizations["en"] as? [String: Any])
            #expect(!stringUnits(english).joined().isEmpty, "empty en: \(key)")
            let pseudoEntry = try #require(fixture[key] as? [String: Any], "pseudo: \(key)")
            let values = stringUnits(pseudoEntry)
            #expect(!values.isEmpty, "missing pseudo: \(key)")
            for value in values {
                #expect(value.hasPrefix("\u{200F}⟦") && value.hasSuffix("⟧"), "decoration: \(key)")
            }
        }
    }

    private func yamlTargetBlock(in projectYML: String, target: String) -> String? {
        guard let targetsStart = projectYML.range(of: "\ntargets:\n")?.upperBound else { return nil }
        let targetsSection = projectYML[targetsStart...]
        let marker = "  \(target):\n"
        guard let start = targetsSection.range(of: marker)?.upperBound else { return nil }
        let remainder = targetsSection[start...]
        for line in remainder.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("  "), !line.hasPrefix("    "), line.hasSuffix(":") {
                return String(remainder[..<line.startIndex])
            }
        }
        return String(remainder)
    }

    private func pbxTargetIncludesCatalog(in pbx: String, target: String) -> Bool {
        let quoted = target.contains("-") ? "\"\(target)\"" : target
        guard let nameRange = pbx.range(of: "name = \(quoted);"),
              let isaRange = pbx.range(of: "isa = PBXNativeTarget;", options: .backwards, range: pbx.startIndex..<nameRange.lowerBound)
        else { return false }
        let targetBlock = String(pbx[isaRange.lowerBound..<nameRange.upperBound])
        let pattern = /([0-9A-F]{24}) \/\* Resources \*\//
        for match in targetBlock.matches(of: pattern) {
            let phaseHeader = "\(match.output.1) /* Resources */ = {"
            guard let phaseStart = pbx.range(of: phaseHeader)?.upperBound,
                  let phaseEnd = pbx.range(of: "};", range: phaseStart..<pbx.endIndex)?.lowerBound
            else { continue }
            if pbx[phaseStart..<phaseEnd].contains("Localizable.xcstrings in Resources") {
                return true
            }
        }
        return false
    }

    private func repoRoot() -> URL {
        URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func watchSource() throws -> String {
        try String(contentsOf: repoRoot().appending(path: "Watch/WatchSyncService.swift"), encoding: .utf8)
    }

    private func loadJSON(_ url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        let decoded = try JSONSerialization.jsonObject(with: data)
        return try #require(decoded as? [String: Any])
    }

    private func stringUnits(_ node: Any) -> [String] {
        guard let dict = node as? [String: Any] else { return [] }
        var values: [String] = []
        if let unit = dict["stringUnit"] as? [String: Any],
           let value = unit["value"] as? String {
            values.append(value)
        }
        for key in ["variations", "substitutions"] {
            guard let child = dict[key] as? [String: Any] else { continue }
            for value in child.values {
                if let nested = value as? [String: Any] {
                    for leaf in nested.values { values += stringUnits(leaf) }
                }
            }
        }
        return values
    }
}
