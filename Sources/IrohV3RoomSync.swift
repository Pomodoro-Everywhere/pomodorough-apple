import CryptoKit
import Foundation

/// Iroh v3 unified Event Log sync and cryptographic member revocation (key rotation).
enum IrohV3Protocol {
    static let alpn = "me.egigoka.pomodorough/sync/3"
    static let version = 3
    static let invitePrefix = "pomodorough3."
    static let maxSafeInteger: UInt64 = 9_007_199_254_740_991
    private static let frameDomain = Data("pomodorough-iroh-frame-v3\0".utf8)
    static let maxFrameBytes = 16 * 1024 * 1024
    /// Length, then MAC.
    static let frameHeaderBytes = 36

    struct InviteV3: Equatable, Sendable {
        let roomID: String
        let keyEpoch: UInt64
        let roomName: String?
        let endpointTicket: String
        let roomSecret: Data
    }

    static func encodeEpochFrame(secret: Data, keyEpoch: UInt64, payload: [String: Any]) throws -> Data {
        guard secret.count == 32, keyEpoch >= 1, keyEpoch <= maxSafeInteger else {
            throw AppError.invalidResponse
        }
        let body = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        guard !body.isEmpty, body.count <= maxFrameBytes else { throw AppError.invalidResponse }
        var sizeBE = UInt32(body.count).bigEndian
        var frame = Data(bytes: &sizeBE, count: 4)
        frame.append(epochMAC(secret: secret, keyEpoch: keyEpoch, body: body))
        frame.append(body)
        return frame
    }

    static func decodeEpochFrame(_ frame: Data, secret: Data, keyEpoch: UInt64) throws -> [String: Any] {
        guard secret.count == 32, keyEpoch >= 1, keyEpoch <= maxSafeInteger,
              frame.count == frameHeaderBytes + (try frameBodySize(frame)) else {
            throw AppError.invalidResponse
        }
        let mac = frame.subdata(in: 4..<36)
        let body = frame.subdata(in: 36..<frame.count)
        let expected = epochMAC(secret: secret, keyEpoch: keyEpoch, body: body)
        guard constantTimeEqual(mac, expected),
              let obj = try StrictJSON.object(from: body) else {
            throw AppError.invalidResponse
        }
        return obj
    }

    /// The body size a frame announces. It is checked before the body is read.
    static func frameBodySize(_ frame: Data) throws -> Int {
        guard frame.count >= frameHeaderBytes else { throw AppError.invalidResponse }
        let size = Int(frame.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
        guard (1...maxFrameBytes).contains(size) else { throw AppError.invalidResponse }
        return size
    }

    static func createInvite(_ invite: InviteV3) throws -> String {
        guard !invite.roomID.isEmpty, invite.keyEpoch >= 1, invite.keyEpoch <= maxSafeInteger,
              invite.roomSecret.count == 32, invite.endpointTicket.hasPrefix("endpoint") else {
            throw AppError.invalidResponse
        }
        var obj: [String: Any] = [
            "v": version,
            "roomId": invite.roomID,
            "keyEpoch": invite.keyEpoch,
            "endpointTicket": invite.endpointTicket,
            "roomSecret": base64URLEncode(invite.roomSecret),
        ]
        if let name = invite.roomName, !name.isEmpty { obj["roomName"] = name }
        let body = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        return invitePrefix + base64URLEncode(body)
    }

    static func parseInvite(_ value: String) throws -> InviteV3 {
        guard value.hasPrefix(invitePrefix),
              let raw = base64URLDecode(String(value.dropFirst(invitePrefix.count))),
              let obj = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
              strictUInt64(obj["v"]) == UInt64(version),
              let roomID = obj["roomId"] as? String, !roomID.isEmpty,
              let keyEpoch = strictUInt64(obj["keyEpoch"]), keyEpoch >= 1, keyEpoch <= maxSafeInteger,
              let ticket = obj["endpointTicket"] as? String, ticket.hasPrefix("endpoint"),
              let secretStr = obj["roomSecret"] as? String,
              let secret = base64URLDecode(secretStr), secret.count == 32 else {
            throw AppError.invalidResponse
        }
        return InviteV3(
            roomID: roomID,
            keyEpoch: keyEpoch,
            roomName: obj["roomName"] as? String,
            endpointTicket: ticket,
            roomSecret: secret
        )
    }

    static func strictUInt64(_ raw: Any?) -> UInt64? {
        guard let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        let dbl = num.doubleValue
        guard dbl.isFinite, dbl >= 0, dbl == floor(dbl), dbl <= Double(maxSafeInteger) else { return nil }
        return UInt64(dbl)
    }

    static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func base64URLDecode(_ text: String) -> Data? {
        var b64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem == 1 { return nil }
        if rem > 0 { b64 += String(repeating: "=", count: 4 - rem) }
        return Data(base64Encoded: b64)
    }

    private static func epochMAC(secret: Data, keyEpoch: UInt64, body: Data) -> Data {
        var epochBE = keyEpoch.bigEndian
        var msg = frameDomain
        msg.append(Data(bytes: &epochBE, count: 8))
        msg.append(body)
        let key = SymmetricKey(data: secret)
        return Data(HMAC<SHA256>.authenticationCode(for: msg, using: key))
    }

    private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) { diff |= (a ^ b) }
        return diff == 0
    }
}

final class IrohV3RoomSession {
    private let engine: EventLogSyncEngine
    private let coreCall: EventLogSyncEngine.CoreCall
    private(set) var roomSecret: Data
    private(set) var membership: [String: Any]

    init(
        engine: EventLogSyncEngine,
        coreCall: @escaping EventLogSyncEngine.CoreCall,
        roomID: String,
        roomSecret: Data,
        keyEpoch: UInt64 = 1,
        activePeerIDs: [String] = [],
        revokedPeerIDs: [String] = []
    ) {
        self.engine = engine
        self.coreCall = coreCall
        self.roomSecret = roomSecret
        self.membership = [
            "roomId": roomID,
            "keyEpoch": keyEpoch,
            "activePeerIds": Array(Set(activePeerIDs)).sorted(),
            "revokedPeerIds": Array(Set(revokedPeerIDs)).sorted(),
        ]
    }

    var roomID: String { (membership["roomId"] as? String) ?? "" }
    var keyEpoch: UInt64 { IrohV3Protocol.strictUInt64(membership["keyEpoch"]) ?? 1 }

    func authorizePeer(_ peerID: String, keyEpoch peerEpoch: UInt64) throws -> Bool {
        let out = try callCore("iroh.authorizePeer.v1", [
            "state": membership, "peerId": peerID, "peerKeyEpoch": peerEpoch,
        ])
        return (out["authorized"] as? Bool) ?? false
    }

    func buildHelloFrame() throws -> Data {
        let hello = engine.buildIrohHello(roomID: roomID, keyEpoch: keyEpoch)
        return try IrohV3Protocol.encodeEpochFrame(secret: roomSecret, keyEpoch: keyEpoch, payload: hello)
    }

    func handleHelloFrame(peerID: String, frame: Data) throws -> Data {
        let hello = try IrohV3Protocol.decodeEpochFrame(frame, secret: roomSecret, keyEpoch: keyEpoch)
        guard (hello["type"] as? String) == "event_log_hello",
              (hello["roomId"] as? String) == roomID,
              let peerEpoch = IrohV3Protocol.strictUInt64(hello["keyEpoch"]),
              try authorizePeer(peerID, keyEpoch: peerEpoch) else {
            throw AppError.invalidResponse
        }
        let delta = try engine.buildIrohDelta(roomID: roomID, remoteHello: hello, keyEpoch: keyEpoch)
        return try IrohV3Protocol.encodeEpochFrame(secret: roomSecret, keyEpoch: keyEpoch, payload: delta)
    }

    func applyDeltaFrame(peerID: String, frame: Data, nowMs: Int64) throws {
        let delta = try IrohV3Protocol.decodeEpochFrame(frame, secret: roomSecret, keyEpoch: keyEpoch)
        guard (delta["type"] as? String) == "event_log_delta",
              (delta["roomId"] as? String) == roomID,
              let peerEpoch = IrohV3Protocol.strictUInt64(delta["keyEpoch"]),
              try authorizePeer(peerID, keyEpoch: peerEpoch) else {
            throw AppError.invalidResponse
        }
        try engine.applyIrohDelta(delta, nowMs: nowMs)
    }

    func revokeMember(
        _ removePeerID: String,
        rotatedByDeviceID: String,
        nowMs: Int64
    ) throws -> (retainedPeerIDs: [String], rotationFrame: Data) {
        let oldSecret = roomSecret
        let oldEpoch = keyEpoch
        let newSecret = Data(SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) })
        let out = try callCore("iroh.planRotation.v1", [
            "state": membership,
            "removePeerId": removePeerID,
            "newRoomSecret": IrohV3Protocol.base64URLEncode(newSecret),
            "rotatedByDeviceId": rotatedByDeviceID,
            "rotatedAtMs": max(nowMs, 1),
        ])
        guard let nextState = out["state"] as? [String: Any],
              let rotation = out["rotation"] as? [String: Any] else {
            throw AppError.invalidResponse
        }
        // Encode BEFORE mutating local session state so encoding failures cannot leave partial rotation.
        let frame = try IrohV3Protocol.encodeEpochFrame(secret: oldSecret, keyEpoch: oldEpoch, payload: rotation)
        membership = nextState
        roomSecret = newSecret
        return ((out["retainedPeerIds"] as? [String]) ?? [], frame)
    }

    func applyRotationFrame(localPeerID: String, frame: Data) throws -> Bool {
        let rotation = try IrohV3Protocol.decodeEpochFrame(frame, secret: roomSecret, keyEpoch: keyEpoch)
        let out = try callCore("iroh.applyRotation.v1", [
            "state": membership,
            "localPeerId": localPeerID,
            "rotation": rotation,
        ])
        guard let nextState = out["state"] as? [String: Any],
              let secretStr = out["newRoomSecret"] as? String,
              let newSecret = IrohV3Protocol.base64URLDecode(secretStr), newSecret.count == 32 else {
            throw AppError.invalidResponse
        }
        membership = nextState
        roomSecret = newSecret
        return (out["localRevoked"] as? Bool) ?? false
    }

    private func callCore(_ operation: String, _ input: [String: Any]) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: input)
        let output = try coreCall(operation, String(decoding: data, as: UTF8.self))
        guard let obj = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any] else {
            throw AppError.invalidResponse
        }
        return obj
    }
}
