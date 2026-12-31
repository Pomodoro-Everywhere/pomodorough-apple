import Foundation
import Testing
@testable import Pomodorough

/// Swift source with comments and string literals blanked. Line breaks stay,
/// so an offset still maps to its line. Regex literals are not recognized; a
/// quote inside one would start a string here.
struct SwiftCodeText {
    private struct StringLiteral {
        let pounds: Int
        let quotes: Int
    }

    private let source: [UInt8]
    private var index = 0
    private var code: [UInt8] = []

    static func code(of source: String) -> [UInt8] {
        var text = SwiftCodeText(source: Array(source.utf8))
        text.scan()
        return text.code
    }

    private init(source: [UInt8]) {
        self.source = source
        self.code.reserveCapacity(source.count)
    }

    private mutating func scan() {
        while index < source.count {
            let byte = source[index]
            if byte == 0x2F, index + 1 < source.count {
                let next = source[index + 1]
                if next == 0x2F {
                    while index < source.count, !Self.isNewline(source[index]) { blank() }
                    continue
                }
                if next == 0x2A {
                    blankBlockComment()
                    continue
                }
            }
            if (byte == 0x22 || byte == 0x23), let literal = stringLiteralStart() {
                blankString(literal)
            } else {
                code.append(byte)
                index += 1
            }
        }
    }

    private static func isNewline(_ byte: UInt8) -> Bool {
        byte == 0x0A || byte == 0x0D
    }

    private func hasBytes(_ bytes: [UInt8], at offset: Int? = nil) -> Bool {
        let start = offset ?? index
        guard start + bytes.count <= source.count else { return false }
        for i in 0..<bytes.count where source[start + i] != bytes[i] { return false }
        return true
    }

    private mutating func blank(_ count: Int = 1) {
        for _ in 0..<count where index < source.count {
            code.append(Self.isNewline(source[index]) ? source[index] : 0x20)
            index += 1
        }
    }

    /// Block comments nest in Swift.
    private mutating func blankBlockComment() {
        var depth = 0
        repeat {
            if source[index] == 0x2F, index + 1 < source.count, source[index + 1] == 0x2A {
                depth += 1
                blank(2)
            } else if source[index] == 0x2A, index + 1 < source.count, source[index + 1] == 0x2F {
                depth -= 1
                blank(2)
            } else {
                blank()
            }
        } while depth > 0 && index < source.count
    }

    private func stringLiteralStart() -> StringLiteral? {
        var cursor = index
        while cursor < source.count, source[cursor] == 0x23 { cursor += 1 }
        guard cursor < source.count, source[cursor] == 0x22 else { return nil }
        let triple = cursor + 2 < source.count && source[cursor + 1] == 0x22 && source[cursor + 2] == 0x22
        return StringLiteral(pounds: cursor - index, quotes: triple ? 3 : 1)
    }

    private mutating func blankString(_ literal: StringLiteral) {
        let pounds = [UInt8](repeating: 0x23, count: literal.pounds)
        let close = [UInt8](repeating: 0x22, count: literal.quotes) + pounds
        let escape = [UInt8(0x5C)] + pounds
        let interp = escape + [UInt8(0x28)]
        blank(literal.pounds + literal.quotes)
        while index < source.count, !hasBytes(close) {
            if hasBytes(interp) {
                blank(interp.count)
                blankInterpolation()
            } else if hasBytes(escape) {
                blank(escape.count + 1)
            } else {
                blank()
            }
        }
        blank(close.count)
    }

    /// An interpolation may hold string literals of its own.
    private mutating func blankInterpolation() {
        var depth = 1
        while index < source.count, depth > 0 {
            let byte = source[index]
            if (byte == 0x22 || byte == 0x23), let nested = stringLiteralStart() {
                blankString(nested)
                continue
            }
            if byte == 0x28 { depth += 1 }
            if byte == 0x29 { depth -= 1 }
            blank()
        }
    }
}

/// One call in Swift code: its line and its top-level arguments without
/// white space.
struct SwiftCall: Equatable {
    let line: Int
    let arguments: [String]
}

/// Code with white space removed, so one spelling matches every layout.
/// `offsets` maps each kept byte back to its place in the code.
struct CompactSwiftCode {
    private let code: [UInt8]
    private let bytes: [UInt8]
    private let offsets: [Int]
    private let lineStarts: [Int]

    init(source: String) {
        let scanned = SwiftCodeText.code(of: source)
        code = scanned
        var keptBytes: [UInt8] = []
        var keptOffsets: [Int] = []
        var starts: [Int] = [0]
        keptBytes.reserveCapacity(scanned.count)
        keptOffsets.reserveCapacity(scanned.count)
        for i in 0..<scanned.count {
            let b = scanned[i]
            if b == 0x0A {
                starts.append(i + 1)
                continue
            }
            if b == 0x20 || b == 0x09 || b == 0x0D || b == 0x0B || b == 0x0C {
                continue
            }
            keptBytes.append(b)
            keptOffsets.append(i)
        }
        bytes = keptBytes
        offsets = keptOffsets
        lineStarts = starts
    }

    /// Calls whose callee is spelled `callee`, which ends with `(`. A match
    /// inside a longer identifier is another name, not this callee.
    func calls(to callee: String) -> [SwiftCall] {
        matches(of: callee).map { start in
            SwiftCall(line: line(at: start), arguments: arguments(from: start + callee.utf8.count))
        }
    }

    /// Lines where an identifier starts with `prefix`.
    func lines(ofIdentifiersStartingWith prefix: String) -> [Int] {
        matches(of: prefix).map(line(at:))
    }

    private func matches(of text: String) -> [Int] {
        let wanted = Array(text.utf8)
        guard !wanted.isEmpty, bytes.count >= wanted.count else { return [] }
        let first = wanted[0]
        let limit = bytes.count - wanted.count
        var result: [Int] = []
        for start in 0...limit where bytes[start] == first {
            var matched = true
            for j in 1..<wanted.count where bytes[start + j] != wanted[j] {
                matched = false
                break
            }
            if matched && !continuesIdentifier(before: offsets[start]) {
                result.append(start)
            }
        }
        return result
    }

    private func continuesIdentifier(before offset: Int) -> Bool {
        guard offset > 0 else { return false }
        let b = code[offset - 1]
        return (b >= 0x41 && b <= 0x5A)
            || (b >= 0x61 && b <= 0x7A)
            || (b >= 0x30 && b <= 0x39)
            || b == 0x5F
            || b >= 0x80
    }

    private func line(at index: Int) -> Int {
        let target = offsets[index]
        var lo = 0
        var hi = lineStarts.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if lineStarts[mid] <= target { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// Splits at commas outside nested brackets, up to the closing bracket.
    private func arguments(from start: Int) -> [String] {
        var arguments: [String] = []
        var current: [UInt8] = []
        var depth = 0
        for index in start..<bytes.count {
            let b = bytes[index]
            if depth == 0, b == 0x29 { break }
            if depth == 0, b == 0x2C {
                arguments.append(String(decoding: current, as: UTF8.self))
                current.removeAll(keepingCapacity: true)
                continue
            }
            if b == 0x28 || b == 0x5B || b == 0x7B { depth += 1 }
            if b == 0x29 || b == 0x5D || b == 0x7D { depth -= 1 }
            current.append(b)
        }
        return current.isEmpty ? arguments : arguments + [String(decoding: current, as: UTF8.self)]
    }
}

/// The rule that keeps test targets off the public n0 relays: every Iroh
/// endpoint that a test target builds is direct-only, and says so in place.
enum IrohEndpointNetworkSourceContract {
    enum Rule: String, Sendable {
        case serviceWithoutDirectOnlyNetwork
        case endpointOptionsNotDirectOnly
        case bindWithoutInlineDirectOnlyOptions
        case n0Preset
    }

    struct Violation: Equatable, Sendable {
        let line: Int
        let rule: Rule
    }

    static let serviceConstructors = [
        "IrohReplicationService(", "IrohReplicationService.init(", "IrohReplicationService=.init(",
    ]
    private static let directOnlyNetworks = ["network:.directOnly", "network:IrohEndpointNetwork.directOnly"]
    private static let disabledRelays = ["relayMode:RelayMode.disabled()", "relayMode:.disabled()"]
    private static let directOnlyOptions = [
        "options:EndpointOptions(", "options:IrohEndpointNetwork.directOnly.endpointOptions(",
    ]
    private static let n0Identifiers = ["presetN0", "applyN0"]
    private static let keywords = ["IrohReplicationService", "EndpointOptions", "Endpoint.bind"] + n0Identifiers

    /// A cheap test on the raw text; only matching files need the full scan.
    static func mentionsIrohEndpoint(_ source: String) -> Bool {
        keywords.contains { source.contains($0) }
    }

    static func serviceConstructions(in code: CompactSwiftCode) -> [SwiftCall] {
        serviceConstructors.flatMap { code.calls(to: $0) }
    }

    static func violations(in source: String) -> [Violation] {
        let code = CompactSwiftCode(source: source)
        let services = serviceConstructions(in: code)
            .filter { call in !call.arguments.contains { directOnlyNetworks.contains($0) } }
            .map { Violation(line: $0.line, rule: .serviceWithoutDirectOnlyNetwork) }
        let options = code.calls(to: "EndpointOptions(")
            .filter { !isDirectOnly(optionArguments: $0.arguments) }
            .map { Violation(line: $0.line, rule: .endpointOptionsNotDirectOnly) }
        let binds = code.calls(to: "Endpoint.bind(")
            .filter { call in !call.arguments.contains { argument in directOnlyOptions.contains { argument.hasPrefix($0) } } }
            .map { Violation(line: $0.line, rule: .bindWithoutInlineDirectOnlyOptions) }
        let presets = n0Identifiers.flatMap { code.lines(ofIdentifiersStartingWith: $0) }
            .map { Violation(line: $0, rule: .n0Preset) }
        return (services + options + binds + presets).sorted { $0.line < $1.line }
    }

    private static func isDirectOnly(optionArguments: [String]) -> Bool {
        optionArguments.contains("preset:presetMinimal()")
            && optionArguments.contains { disabledRelays.contains($0) }
    }
}

/// One source text and the violations the contract must report for it.
struct IrohNetworkContractCase: Sendable, CustomTestStringConvertible {
    let label: String
    let source: String
    let rules: [IrohEndpointNetworkSourceContract.Rule]

    var testDescription: String { label }
}

@Suite("Iroh endpoint network source contract")
struct IrohEndpointNetworkSourceContractTests {
    private typealias Contract = IrohEndpointNetworkSourceContract

    private static let testTargetDirectories = ["Tests", "UITests", "MacCommandTests", "WatchTests", "WatchUITests"]

    private static var appleRepository: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private static func swiftFiles(in directory: String) throws -> [URL] {
        let url = appleRepository.appending(path: directory)
        let enumerator = try #require(FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil))
        return enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    }

    /// Fails when a test target builds the service, or binds an endpoint,
    /// without the direct-only network.
    @Test func testTargetsKeepEveryIrohEndpointOffN0() throws {
        var scanned = 0
        var serviceConstructions = 0
        for directory in Self.testTargetDirectories {
            let files = try Self.swiftFiles(in: directory)
            #expect(!files.isEmpty, "\(directory) has no Swift files; the scan is blind there")
            for file in files {
                scanned += 1
                let source = try String(contentsOf: file, encoding: .utf8)
                guard Contract.mentionsIrohEndpoint(source) else { continue }
                for violation in Contract.violations(in: source) {
                    Issue.record("\(directory)/\(file.lastPathComponent):\(violation.line) \(violation.rule.rawValue)")
                }
                serviceConstructions += Contract.serviceConstructions(in: CompactSwiftCode(source: source)).count
            }
        }
        #expect(scanned > 100)
        #expect(serviceConstructions >= 4, "the scan no longer sees the service fixtures")
    }

    /// The app binds an endpoint in one place and takes its options from the
    /// network. The n0 options are the ones the service used before the
    /// network became injectable: the n0 preset, the key and the protocols.
    @Test func appSourcesBindOnlyThroughTheNetwork() throws {
        var optionCalls: [String: [SwiftCall]] = [:]
        var bindCalls: [String: [SwiftCall]] = [:]
        var n0Files: Set<String> = []
        for file in try Self.swiftFiles(in: "Sources") {
            let source = try String(contentsOf: file, encoding: .utf8)
            guard Contract.mentionsIrohEndpoint(source) else { continue }
            let code = CompactSwiftCode(source: source)
            let name = file.lastPathComponent
            optionCalls[name] = code.calls(to: "EndpointOptions(").nilIfEmpty
            bindCalls[name] = code.calls(to: "Endpoint.bind(").nilIfEmpty
            if !code.lines(ofIdentifiersStartingWith: "presetN0").isEmpty { n0Files.insert(name) }
        }
        #expect(n0Files == ["IrohEndpointNetwork.swift"])
        #expect(optionCalls.keys.sorted() == ["IrohEndpointNetwork.swift"])
        #expect(optionCalls["IrohEndpointNetwork.swift"]?.map(\.arguments) == [
            ["preset:presetN0()", "secretKey:secretKey", "alpns:alpns"],
            ["preset:presetMinimal()", "secretKey:secretKey", "alpns:alpns", "relayMode:RelayMode.disabled()"],
        ])
        #expect(bindCalls.keys.sorted() == ["IrohReplicationService.swift"])
        #expect(bindCalls["IrohReplicationService.swift"]?.map(\.arguments) == [
            ["options:network.endpointOptions(secretKey:secret,alpns:[IrohProtocolV1.alpn,Self.logALPN])"],
        ])
    }

    /// The app model names no network, so the default decides: n0 in the app,
    /// direct-only in a test process and in a UI-tested app.
    @Test func appModelLeavesTheNetworkToTheDefault() throws {
        let sources = Self.appleRepository.appending(path: "Sources")
        let service = try String(contentsOf: sources.appending(path: "IrohReplicationService.swift"), encoding: .utf8)
        let model = try String(contentsOf: sources.appending(path: "AppModel.swift"), encoding: .utf8)
        let constructions = Contract.serviceConstructions(in: CompactSwiftCode(source: model))

        #expect(service.contains("network: IrohEndpointNetwork = IrohEndpointNetworkDefault.resolve(),"))
        #expect(constructions.count == 1)
        #expect(constructions.first?.arguments.contains { $0.hasPrefix("network:") } == false)
    }

    /// The UI-tested app has no XCTest signal; this launch setting is its
    /// only way to the direct-only network.
    @Test func everyUITestLaunchAsksForTheDirectOnlyNetwork() throws {
        let launcher = try String(
            contentsOf: Self.appleRepository.appending(path: "UITests/SilentTestApplication.swift"),
            encoding: .utf8
        )
        let key = IrohEndpointNetworkDefault.uiTestEnvironmentKey
        let value = IrohEndpointNetworkDefault.uiTestDirectOnlyValue
        #expect(launcher.contains("app.launchEnvironment[\"\(key)\"] = \"\(value)\""))
        let applications = try Self.swiftFiles(in: "UITests")
            .map { try String(contentsOf: $0, encoding: .utf8) }
            .map { CompactSwiftCode(source: $0).calls(to: "XCUIApplication(").count }
            .reduce(0, +)
        #expect(applications == 1, "a UI test builds its own app and skips silentTestApplication()")
    }

    @Test(arguments: IrohNetworkContractCases.lookalikes + IrohNetworkContractCases.directOnly)
    func contractAccepts(_ accepted: IrohNetworkContractCase) {
        #expect(Contract.violations(in: accepted.source) == [])
    }

    @Test(arguments: IrohNetworkContractCases.violations)
    func contractReports(_ reported: IrohNetworkContractCase) {
        #expect(Contract.violations(in: reported.source).map(\.rule) == reported.rules)
    }

    @Test func violationCarriesTheLineOfTheCall() {
        let source = "// one\n/* two\n three */\nlet text = \"four\"\nlet service =\n    IrohReplicationService(store: store)\n"
        #expect(Contract.violations(in: source) == [.init(line: 6, rule: .serviceWithoutDirectOnlyNetwork)])
    }
}

private extension Array {
    var nilIfEmpty: [Element]? { isEmpty ? nil : self }
}

/// Fixtures of the contract itself. The sources live in string literals, so
/// the scan of this file sees none of them.
enum IrohNetworkContractCases {
    static let lookalikes = [
        IrohNetworkContractCase(label: "line comment", source: "// IrohReplicationService(store: store)", rules: []),
        IrohNetworkContractCase(
            label: "nested block comment",
            source: "/* outer /* IrohReplicationService(store: store) */ Endpoint.bind(options: options) */",
            rules: []
        ),
        IrohNetworkContractCase(
            label: "string",
            source: #"let text = "IrohReplicationService(store: store) presetN0()""#,
            rules: []
        ),
        IrohNetworkContractCase(
            label: "string with an escaped quote",
            source: #"let text = "quote \" IrohReplicationService(store: store)""#,
            rules: []
        ),
        IrohNetworkContractCase(
            label: "string with an interpolated string",
            source: #"let text = "room \(name(")")) IrohReplicationService(store: store)""#,
            rules: []
        ),
        IrohNetworkContractCase(
            label: "multiline string",
            source: "let text = \"\"\"\nIrohReplicationService(store: store)\n\"quoted\" presetN0()\n\"\"\"",
            rules: []
        ),
        IrohNetworkContractCase(
            label: "raw string",
            source: ##"let text = #"a " IrohReplicationService(store: store) \(x)"#"##,
            rules: []
        ),
        IrohNetworkContractCase(
            label: "types with a similar name",
            source: """
            let fake = FakeIrohReplicationService(store: store)
            let fixture = IrohReplicationServiceFixture(keyStore: keyStore)
            let options = IrohEndpointOptions(preset: other)
            let endpoint = try await FakeEndpoint.bind(options: options)
            let preset = my_presetN0()
            """,
            rules: []
        ),
        IrohNetworkContractCase(
            label: "static member and type reference",
            source: """
            let delay = IrohReplicationService.retryDelaySeconds(base: 1, jitterUnit: 0)
            var service: IrohReplicationService?
            extension IrohReplicationService: RoomReplicationServing {}
            """,
            rules: []
        ),
    ]

    static let directOnly = [
        IrohNetworkContractCase(
            label: "service on the direct-only network",
            source: """
            let service = IrohReplicationService(
                store: store,
                network: .directOnly,
                statusHandler: { _ in }
            )
            let other = IrohReplicationService.init(store: store, network: IrohEndpointNetwork.directOnly)
            """,
            rules: []
        ),
        IrohNetworkContractCase(
            label: "inline direct-only options",
            source: """
            let peer = try await Endpoint.bind(options: EndpointOptions(
                preset: presetMinimal(),
                alpns: [alpn],
                relayMode: RelayMode.disabled()
            ))
            let other = try await Endpoint.bind(
                options: IrohEndpointNetwork.directOnly.endpointOptions(secretKey: key, alpns: [alpn])
            )
            """,
            rules: []
        ),
    ]

    static let violations = [
        IrohNetworkContractCase(
            label: "service on the default network",
            source: "let service = IrohReplicationService(store: store, statusHandler: { _ in })",
            rules: [.serviceWithoutDirectOnlyNetwork]
        ),
        IrohNetworkContractCase(
            label: "service after a keyword",
            source: "return IrohReplicationService (store: store)",
            rules: [.serviceWithoutDirectOnlyNetwork]
        ),
        IrohNetworkContractCase(
            label: "explicit and inferred initializers",
            source: """
            let first = IrohReplicationService.init(store: store)
            let second: IrohReplicationService = .init(store: store)
            let third = Pomodorough.IrohReplicationService(store: store)
            """,
            rules: [.serviceWithoutDirectOnlyNetwork, .serviceWithoutDirectOnlyNetwork, .serviceWithoutDirectOnlyNetwork]
        ),
        IrohNetworkContractCase(
            label: "service on n0",
            source: "let service = IrohReplicationService(store: store, network: .n0)",
            rules: [.serviceWithoutDirectOnlyNetwork]
        ),
        IrohNetworkContractCase(
            label: "network named only in a comment, a string and a closure",
            source: """
            let service = IrohReplicationService(
                store: store, // network: .directOnly
                keyStore: Store(name: "network: .directOnly"),
                statusHandler: { _ in record(network: .directOnly) }
            )
            """,
            rules: [.serviceWithoutDirectOnlyNetwork]
        ),
        IrohNetworkContractCase(
            label: "options that keep the preset relays",
            source: "let peer = try await Endpoint.bind(options: EndpointOptions(preset: presetMinimal(), alpns: [alpn]))",
            rules: [.endpointOptionsNotDirectOnly]
        ),
        IrohNetworkContractCase(
            label: "options with the default preset",
            source: "let peer = try await Endpoint.bind(options: EndpointOptions(relayMode: RelayMode.disabled()))",
            rules: [.endpointOptionsNotDirectOnly]
        ),
        IrohNetworkContractCase(
            label: "n0 preset",
            source: """
            let peer = try await Endpoint.bind(options: EndpointOptions(
                preset: presetN0DisableRelay(), relayMode: RelayMode.disabled()
            ))
            builder.applyN0()
            """,
            rules: [.endpointOptionsNotDirectOnly, .n0Preset, .n0Preset]
        ),
        IrohNetworkContractCase(
            label: "options that the bind site does not show",
            source: """
            let first = try await Endpoint.bind(options: options)
            let second = try await Endpoint.bind(options: IrohEndpointNetwork.n0.endpointOptions(secretKey: key, alpns: []))
            """,
            rules: [.bindWithoutInlineDirectOnlyOptions, .bindWithoutInlineDirectOnlyOptions]
        ),
    ]
}
