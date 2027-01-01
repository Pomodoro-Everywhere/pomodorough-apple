import Foundation
import IrohLib
import Testing
@testable import Pomodorough

/// R55-AP03: unit tests started the real service on the public n0 relays.
/// The production network stays n0; a test process and a UI-tested app get
/// direct addresses only. No test here binds an n0 endpoint.
@Suite("Iroh endpoint network")
struct IrohEndpointNetworkTests {
    private static let key = IrohEndpointNetworkDefault.uiTestEnvironmentKey

    static let launchesOutsideUITests: [[String: String]] = [
        [:],
        ["POMODOROUGH_SILENCE_AUDIO": "1"],
        ["POMODOROUGH_UI_TEST_RESET": "1", "POMODOROUGH_UI_TEST_ROOM_SECRETS": "unavailable"],
        [key: ""], [key: "1"], [key: "n0"], [key: "Direct-Only"], [key + "X": "direct-only"],
    ]

    @Test(arguments: launchesOutsideUITests)
    func productionDefaultIsN0(environment: [String: String]) {
        #expect(IrohEndpointNetworkDefault.resolve(isTestProcess: false, environment: environment) == .n0)
    }

    @Test func uiTestLaunchDefaultIsDirectOnly() {
        let environment = [Self.key: IrohEndpointNetworkDefault.uiTestDirectOnlyValue]
        #expect(IrohEndpointNetworkDefault.resolve(isTestProcess: false, environment: environment) == .directOnly)
        #expect(Self.key == "POMODOROUGH_UI_TEST_IROH_NETWORK")
        #expect(Self.key.hasPrefix(UITestStorageReset.uiTestEnvironmentPrefix), "macOS must refuse this setting")
    }

    @Test(arguments: launchesOutsideUITests)
    func testProcessDefaultIsDirectOnly(environment: [String: String]) {
        #expect(IrohEndpointNetworkDefault.resolve(isTestProcess: true, environment: environment) == .directOnly)
    }

    /// The default that a service built here, or by the app model, receives.
    @Test func thisTestProcessDefaultsToDirectOnly() {
        #expect(KeychainTestProcessGuard.isTestProcess)
        #expect(IrohEndpointNetworkDefault.resolve() == .directOnly)
    }

    /// The n0 options carry no relay override, so the n0 preset keeps its
    /// relays. Which preset each case names is pinned by the source contract.
    @Test func n0OptionsKeepThePresetRelays() {
        let secret = Data(repeating: 5, count: 32)
        let options = IrohEndpointNetwork.n0.endpointOptions(secretKey: secret, alpns: [IrohReplicationService.logALPN])
        #expect(options.preset != nil)
        #expect(options.relayMode == nil)
        #expect(options.bindAddr == nil)
        #expect(options.secretKey == secret)
        #expect(options.alpns == [IrohReplicationService.logALPN])
        #expect(options.protocols == nil)
    }

    @Test func directOnlyOptionsDisableRelays() throws {
        let secret = Data(repeating: 6, count: 32)
        let options = IrohEndpointNetwork.directOnly.endpointOptions(secretKey: secret, alpns: [IrohReplicationService.logALPN])
        let relayMode = try #require(options.relayMode)
        #expect(relayMode.relayMap().isEmpty())
        #expect(options.preset != nil)
        #expect(options.bindAddr == nil)
        #expect(options.secretKey == secret)
        #expect(options.alpns == [IrohReplicationService.logALPN])
        #expect(options.protocols == nil)
    }

    @Test func directOnlyEndpointHasDirectAddressesAndNoRelay() async throws {
        let secret = SecretKey.generate().toBytes()
        let endpoint = try await Endpoint.bind(
            options: IrohEndpointNetwork.directOnly.endpointOptions(secretKey: secret, alpns: [IrohReplicationService.logALPN])
        )
        let address = endpoint.addr()
        let hasRelay = address.relayUrl() != nil
        let directAddresses = address.directAddresses()
        try await endpoint.close()

        #expect(!hasRelay)
        #expect(!directAddresses.isEmpty)
    }
}

extension EndpointAddr {
    /// Both real endpoints live in the test process. Dial their advertised UDP
    /// ports over loopback so VPN routes and local-network consent cannot
    /// prevent a peer from reaching another socket on the same host.
    func localTestPeer() throws -> EndpointAddr {
        let sockets = try directAddresses().map { socket in
            let suffix = try #require(socket.split(separator: ":").last)
            let port = try #require(UInt16(suffix))
            let host = socket.hasPrefix("[") ? "[::1]" : "127.0.0.1"
            return "\(host):\(port)"
        }
        try #require(!sockets.isEmpty)
        return EndpointAddr(id: id(), relayUrl: nil, addresses: sockets)
    }
}
