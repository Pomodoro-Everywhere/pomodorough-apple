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
