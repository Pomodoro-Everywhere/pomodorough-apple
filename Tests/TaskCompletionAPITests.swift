import Foundation
import Testing
@testable import Pomodorough

struct TaskCompletionAPITests {
    @Test(arguments: ["compatible.invalid", "legacy.invalid"])
    func scopedWritesAreOptionalOnOlderServers(host: String) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TaskCompletionStub.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let baseURL = try #require(URL(string: "https://\(host)"))
        let client = APIClient(baseURL: baseURL, session: session, keychain: StaticTokenStore())
        _ = try await client.restoreTokens()
        let edit = TaskCompletionEdit(taskId: UUID(), done: false, updatedAtMs: 123)
        let result = try await client.syncTaskCompletions([edit], incarnation: TaskCompletionStub.account)
        if host == "legacy.invalid" {
            #expect(result == nil)
        } else {
            #expect(result?.completions == [edit])
        }
    }
}

private final class TaskCompletionStub: URLProtocol, @unchecked Sendable {
    static let account = String(repeating: "a", count: 64)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, url.path == "/api/v1/task-completions",
              request.httpMethod == "POST",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer access-token",
              request.value(forHTTPHeaderField: "X-Pomodorough-Account-Incarnation") == Self.account,
              let payload = body(),
              let contents = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let edits = contents["changes"] as? [[String: Any]],
              let responseBody = try? JSONSerialization.data(withJSONObject: ["completions": edits]),
              let response = HTTPURLResponse(url: url, statusCode: url.host == "legacy.invalid" ? 404 : 200,
                                             httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: responseBody)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func body() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var bytes = [UInt8](repeating: 0, count: 1024)
        var result = Data()
        while true {
            let count = stream.read(&bytes, maxLength: 1024)
            if count <= 0 { return count == 0 ? result : nil }
            result.append(contentsOf: bytes.prefix(count))
        }
    }

    override func stopLoading() {}
}
