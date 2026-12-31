import CryptoKit
import Foundation

enum IrohProtocolV1 {
    static let maxOperationBytes = 64 * 1_024
    static let maxEndpointTicketBytes = 16 * 1_024
    static let maxOperationReferences = 255
    static let maxPeers = 64

    static func roomID(for secret: Data) throws -> String {
        guard secret.count == 32 else { throw IrohProtocolError.invalidInvite("room secret must be 32 bytes") }
        var input = Data("pomodorough-room-v1\0".utf8)
        input.append(secret)
        return Base64URL.encode(Data(SHA256.hash(data: input)))
    }

    static func isValidIdentifier(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (8...128).contains(bytes.count), let first = bytes.first else { return false }
        func isAlphaNumeric(_ byte: UInt8) -> Bool {
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
        }
        guard isAlphaNumeric(first) else { return false }
        return bytes.dropFirst().allSatisfy {
            isAlphaNumeric($0) || $0 == 46 || $0 == 58 || $0 == 95 || $0 == 45
        }
    }

    static func isValidTaskID(_ value: String) -> Bool {
        isValidIdentifier(value) && UUID(uuidString: value) != nil
    }

    static func isValidRoomID(_ value: String) -> Bool {
        guard let data = try? Base64URL.decode(value), data.count == 32 else { return false }
        return Base64URL.encode(data) == value
    }

    static func isValidDisplayName(_ value: String?) -> Bool {
        guard let value else { return true }
        return (1...64).contains(value.unicodeScalars.count)
    }

    static func utf8Precedes(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }
}

enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ value: String) throws -> Data {
        guard !value.isEmpty,
              value.unicodeScalars.allSatisfy({ scalar in
                  switch scalar.value {
                  case 45, 48...57, 65...90, 95, 97...122: true
                  default: false
                  }
              }) else {
            throw IrohProtocolError.invalidInvite("malformed base64url")
        }
        let remainder = value.utf8.count % 4
        guard remainder != 1 else { throw IrohProtocolError.invalidInvite("malformed base64url") }
        let standard = value
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
            + String(repeating: "=", count: (4 - remainder) % 4)
        guard let data = Data(base64Encoded: standard), encode(data) == value else {
            throw IrohProtocolError.invalidInvite("malformed base64url")
        }
        return data
    }
}

enum IrohDomain: String, Codable, CaseIterable, Sendable {
    case genesis
    case timer
    case task
    case duration
    case autoStart
    case selectedTask
    case taskPlan
}

struct IrohInventoryReference: Codable, Equatable, Hashable, Sendable {
    let domain: IrohDomain
    let id: String
}
