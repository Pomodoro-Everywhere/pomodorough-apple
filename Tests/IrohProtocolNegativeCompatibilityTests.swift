import Foundation
import IrohLib
import Testing
@testable import Pomodorough

@Suite("Iroh protocol negative compatibility")
struct IrohProtocolNegativeCompatibilityTests {
    @Test func base64RejectsNonCanonicalAlphabetBeforeDecode() {
        #expect(protocolErrorSignature { _ = try Base64URL.decode("AP-Af_8=") }
            == "invalidInvite:malformed base64url")
    }

    @Test func inviteValidationKeepsStructuralErrorsBeforeFieldErrors() throws {
        let missingFields = IrohV3Protocol.invitePrefix
            + Base64URL.encode(Data(#"{"v":false}"#.utf8))
        #expect(protocolErrorSignature { _ = try IrohRoomInvite.decode(missingFields) }
            == "invalidInvite:payload has missing fields")

        let invalidTypes = IrohV3Protocol.invitePrefix + Base64URL.encode(Data(
            #"{"endpointTicket":"bad","keyEpoch":1,"roomId":false,"roomSecret":"not+base64","v":3}"#.utf8
        ))
        #expect(protocolErrorSignature { _ = try IrohRoomInvite.decode(invalidTypes) }
            == "invalidInvite:payload field types are invalid")
        #expect(protocolErrorSignature { _ = try IrohEndpointIdentity.endpointID(from: "bad") }
            == "invalidInvite:endpoint ticket is malformed")
    }

    @Test(arguments: [
        ("v", "2", "unsupported version"),
        ("v", "true", "unsupported version"),
        ("keyEpoch", "2", "unsupported room key epoch"),
        ("keyEpoch", "\"1\"", "unsupported room key epoch"),
        ("roomName", "null", "roomName must be text or omitted"),
        ("roomName", "7", "roomName must be text or omitted"),
        ("roomSecret", "\"AAEC\"", "room secret must be 32 bytes"),
    ])
    func inviteRefusesAFieldItCannotUse(field: String, json: String, reason: String) throws {
        let invite = try inviteText { $0[field] = json }
        #expect(protocolErrorSignature { _ = try IrohRoomInvite.decode(invite) } == "invalidInvite:\(reason)")
    }

    @Test func inviteIgnoresFieldsOfANewerApp() async throws {
        let ticket = try await localEndpointTicket()
        let invite = try inviteText {
            $0["endpointTicket"] = "\"\(ticket)\""
            $0["extra"] = "true"
        }
        #expect(try IrohRoomInvite.decode(invite).endpointTicket == ticket)
    }

    @Test func inviteRefusesADamagedOrOversizedPayload() {
        let damaged = IrohV3Protocol.invitePrefix + Base64URL.encode(Data(#"{"v":3"#.utf8))
        #expect(protocolErrorSignature { _ = try IrohRoomInvite.decode(damaged) }
            == "invalidInvite:payload must be a JSON object")
        let oversized = IrohV3Protocol.invitePrefix + String(repeating: "A", count: 174_764)
        #expect(protocolErrorSignature { _ = try IrohRoomInvite.decode(oversized) }
            == "invalidInvite:payload exceeds the maximum size")
    }

    private func inviteText(_ change: (inout [String: String]) -> Void) throws -> String {
        let secret = Data(0...31)
        var fields = [
            "v": "3", "keyEpoch": "1", "endpointTicket": "\"endpoint\"",
            "roomId": "\"\(try IrohProtocolV1.roomID(for: secret))\"",
            "roomSecret": "\"\(Base64URL.encode(secret))\"",
        ]
        change(&fields)
        let json = "{" + fields.map { "\"\($0)\":\($1)" }.joined(separator: ",") + "}"
        return IrohV3Protocol.invitePrefix + Base64URL.encode(Data(json.utf8))
    }

    private func localEndpointTicket() async throws -> String {
        let endpoint = try await Endpoint.bind(options: EndpointOptions(
            preset: presetMinimal(), secretKey: Data(repeating: 7, count: 32), relayMode: RelayMode.disabled()
        ))
        let ticket = try EndpointTicket.fromAddr(addr: endpoint.addr()).description
        try await endpoint.close()
        return ticket
    }

    @Test func authenticatedFrameKeepsErrorOrdering() throws {
        let secret = Data(0...31)
        let frame = try IrohAuthenticatedFrameCodec.encode(body: Data("x".utf8), roomSecret: secret)

        var wrongLength = frame
        wrongLength[3] = 2
        #expect(protocolErrorSignature { _ = try IrohFrameCodec.decode(wrongLength, roomSecret: secret) }
            == "invalidFrame")

        var wrongMAC = frame
        wrongMAC[4] ^= 1
        #expect(protocolErrorSignature { _ = try IrohFrameCodec.decode(wrongMAC, roomSecret: secret) }
            == "authenticationFailed")
        #expect(protocolErrorSignature { _ = try IrohFrameCodec.decode(wrongMAC, roomSecret: Data()) }
            == "invalidFrame")
    }

    @Test func RPCValidationKeepsEnvelopeAndRecordStructureOrdering() throws {
        let invalidEnvelope = Data(
            #"{"kind":"unknown","protocolVersion":false,"requestId":"bad","roomId":"bad"}"#.utf8
        )
        #expect(protocolErrorSignature { _ = try IrohMessageCodec.decode(invalidEnvelope) }
            == "invalidMessage:envelope is invalid")

        let roomID = try IrohProtocolV1.roomID(for: Data(0...31))
        let requestID = try IrohProtocolV1.makeRequestID(at: Date(timeIntervalSince1970: 1_000))
        let missingSelectedTaskID = Data("""
        {
          "protocolVersion": 2,
          "roomId": "\(roomID)",
          "requestId": "\(requestID)",
          "kind": "operationsResult",
          "records": [{
            "domain": "selectedTask",
            "deviceId": "device-test0001",
            "operation": {
              "id": "selected-task-operation-test0001",
              "occurredAt": "1970-01-01T00:00:00Z",
              "hlcWallMs": 0,
              "hlcCounter": 0
            }
          }]
        }
        """.utf8)
        #expect(protocolErrorSignature { _ = try IrohMessageCodec.decode(missingSelectedTaskID) }
            == "invalidMessage:message has missing or unknown fields")
    }

    private func protocolErrorSignature(_ operation: () throws -> Void) -> String {
        do {
            try operation()
            return "none"
        } catch IrohProtocolError.invalidInvite(let reason) {
            return "invalidInvite:\(reason)"
        } catch IrohProtocolError.invalidFrame {
            return "invalidFrame"
        } catch IrohProtocolError.authenticationFailed {
            return "authenticationFailed"
        } catch IrohProtocolError.wrongRoom {
            return "wrongRoom"
        } catch IrohProtocolError.invalidMessage(let reason) {
            return "invalidMessage:\(reason)"
        } catch IrohProtocolError.immutableConflict {
            return "immutableConflict"
        } catch IrohProtocolError.limit(let reason) {
            return "limit:\(reason)"
        } catch IrohProtocolError.notFound {
            return "notFound"
        } catch IrohProtocolError.unavailable(let reason) {
            return "unavailable:\(reason)"
        } catch {
            return "unexpected:\(error)"
        }
    }
}
