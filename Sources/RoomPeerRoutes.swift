import Foundation

/// The routes a peer sent in its hello: its own, and those of the peers it knows.
struct PeerRoutes: Equatable, Sendable {
    private static let maxEndpointIDBytes = 128

    struct Route: Equatable, Sendable {
        let endpointTicket: String
        let deviceID: String
        let displayName: String?
    }

    let own: Route
    /// Peers the sender knows, in the order sent.
    let known: [IrohPeer]

    /// Nil if the peer sent no route.
    init?(hello: [String: Any]) throws {
        guard hello["endpointTicket"] != nil else { return nil }
        guard let peers = (hello["peers"] ?? [Any]()) as? [Any], peers.count <= IrohProtocolV1.maxPeers else {
            throw IrohProtocolError.invalidMessage("peer hello has an invalid peer list")
        }
        own = try Self.route(hello)
        known = try peers.map(Self.knownPeer)
    }

    /// What this device's hello says about routes.
    static func helloFields(
        endpointTicket: String,
        displayName: String?,
        peers: [IrohPeer]
    ) -> [String: Any] {
        var fields: [String: Any] = [
            "endpointTicket": endpointTicket,
            "peers": peers.compactMap(sharedPeer).prefix(IrohProtocolV1.maxPeers).map { $0 },
        ]
        if let displayName, IrohProtocolV1.isValidDisplayName(displayName) {
            fields["displayName"] = displayName
        }
        return fields
    }

    /// Adds the peers another device told us about. A route this device saw
    /// itself wins over hearsay.
    func addingKnownPeers(to saved: [IrohPeer], localEndpointID: String) -> [IrohPeer] {
        var peers = saved
        var heardOf = Set([localEndpointID])
        for peer in known where heardOf.insert(peer.endpointID).inserted {
            // A ticket this build cannot read is a route it cannot use.
            guard (try? IrohEndpointIdentity.endpointID(from: peer.endpointTicket)) == peer.endpointID else { continue }
            if let index = peers.firstIndex(where: { $0.endpointID == peer.endpointID }) {
                if peers[index].lastSeenAt == nil, peers[index].endpointTicket != peer.endpointTicket {
                    peers[index] = peer
                }
            } else if peers.count < IrohProtocolV1.maxPeers {
                peers.append(peer)
            }
        }
        return peers
    }

    /// Nil for a saved peer whose route would make the whole hello invalid.
    private static func sharedPeer(_ peer: IrohPeer) -> [String: Any]? {
        guard let deviceID = peer.deviceID, IrohProtocolV1.isValidIdentifier(deviceID),
              isText(peer.endpointID, maxBytes: maxEndpointIDBytes),
              isText(peer.endpointTicket, maxBytes: IrohProtocolV1.maxEndpointTicketBytes) else { return nil }
        var fields = [
            "endpointId": peer.endpointID, "endpointTicket": peer.endpointTicket, "deviceId": deviceID,
        ]
        if IrohProtocolV1.isValidDisplayName(peer.displayName) { fields["displayName"] = peer.displayName }
        return fields
    }

    private static func knownPeer(_ value: Any) throws -> IrohPeer {
        guard let entry = value as? [String: Any], let endpointID = entry["endpointId"] as? String,
              isText(endpointID, maxBytes: maxEndpointIDBytes) else {
            throw IrohProtocolError.invalidMessage("peer hello has an invalid peer")
        }
        let route = try route(entry)
        return IrohPeer(
            endpointID: endpointID, endpointTicket: route.endpointTicket,
            deviceID: route.deviceID, displayName: route.displayName, lastSeenAt: nil
        )
    }

    /// A name is only a label, so a bad one is dropped and the route stays.
    private static func route(_ entry: [String: Any]) throws -> Route {
        guard let ticket = entry["endpointTicket"] as? String,
              isText(ticket, maxBytes: IrohProtocolV1.maxEndpointTicketBytes),
              let deviceID = entry["deviceId"] as? String, IrohProtocolV1.isValidIdentifier(deviceID) else {
            throw IrohProtocolError.invalidMessage("peer hello has an invalid route")
        }
        let name = entry["displayName"] as? String
        return Route(
            endpointTicket: ticket, deviceID: deviceID,
            displayName: IrohProtocolV1.isValidDisplayName(name) ? name : nil
        )
    }

    private static func isText(_ value: String, maxBytes: Int) -> Bool {
        (1...maxBytes).contains(value.utf8.count)
    }
}
