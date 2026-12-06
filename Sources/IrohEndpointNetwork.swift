import Foundation
import IrohLib

/// The networks an Iroh endpoint uses to find and reach peers.
enum IrohEndpointNetwork: Sendable, Equatable {
    /// The public n0 relays and discovery, plus direct addresses. Every
    /// endpoint outside a test uses this.
    case n0
    /// Direct addresses only: no relay and no discovery, so the endpoint
    /// never contacts an n0 host. It still asks the local gateway for a port
    /// mapping and reaches the peers it is told to dial. For tests.
    case directOnly

    /// The bind options of an endpoint on this network. A nil relay mode
    /// keeps the relays that the preset chose.
    func endpointOptions(secretKey: Data, alpns: [Data]) -> EndpointOptions {
        switch self {
        case .n0:
            EndpointOptions(preset: presetN0(), secretKey: secretKey, alpns: alpns)
        case .directOnly:
            EndpointOptions(
                preset: presetMinimal(),
                secretKey: secretKey,
                alpns: alpns,
                relayMode: RelayMode.disabled()
            )
        }
    }
}

/// Single source of the `network:` default of `IrohReplicationService`.
/// Release builds always get n0. A DEBUG test process and a UI-tested app
/// get direct addresses only, so a test that omits the network, or reaches
/// the service through the app model, can never contact the n0 relays.
enum IrohEndpointNetworkDefault {
    static func resolve() -> IrohEndpointNetwork {
#if DEBUG
        resolve(
            isTestProcess: KeychainTestProcessGuard.isTestProcess,
            environment: ProcessInfo.processInfo.environment
        )
#else
        .n0
#endif
    }

#if DEBUG
    /// A UI-tested app runs in another process and has no XCTest signal, so
    /// every UI-test launch sets this. `silentTestApplication()` must match.
    static let uiTestEnvironmentKey = "POMODOROUGH_UI_TEST_IROH_NETWORK"
    static let uiTestDirectOnlyValue = "direct-only"

    static func resolve(isTestProcess: Bool, environment: [String: String]) -> IrohEndpointNetwork {
        if isTestProcess || environment[uiTestEnvironmentKey] == uiTestDirectOnlyValue {
            return .directOnly
        }
        return .n0
    }
#endif
}
