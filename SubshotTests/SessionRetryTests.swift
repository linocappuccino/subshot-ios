import XCTest
@testable import Subshot

/// 2026-12-04 (Lino: «werde ausgeloggt, sobald ich das Handy sperre») — a 401 caused by an EXPIRED token (request
/// built before the lock, sent after the unlock) must not end the session: the request is sent once more with a
/// fresh token. Only a 401 on the fresh token counts as «session gone».
final class SessionRetryTests: XCTestCase {
    final class Stub: URLProtocol {
        nonisolated(unsafe) static var seen: [String] = []
        /// Bearer token the stub server accepts
        nonisolated(unsafe) static var valid = "fresh"
        override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "stub.subshot.test" }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
            Stub.seen.append(auth)
            let ok = auth == "Bearer \(Stub.valid)"
            let resp = HTTPURLResponse(url: request.url!, statusCode: ok ? 200 : 401, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(ok ? "{}".utf8 : "{\"detail\":\"Invalid or expired token\"}".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private var savedFresh: (() async throws -> String?)?

    override func setUp() {
        URLProtocol.registerClass(Stub.self)
        Stub.seen = []
        savedFresh = APIClient.shared.freshTokenProvider
    }

    override func tearDown() {
        URLProtocol.unregisterClass(Stub.self)
        APIClient.shared.freshTokenProvider = savedFresh
    }

    private func request(token: String) -> URLRequest {
        var r = URLRequest(url: URL(string: "https://stub.subshot.test/projects/x")!)
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return r
    }

    func testExpiredTokenIsRetriedWithAFreshOne() async throws {
        Stub.valid = "fresh"
        var freshCalls = 0
        APIClient.shared.freshTokenProvider = { freshCalls += 1; return "fresh" }
        let (_, resp) = try await APIClient.shared.performAuthorized(request(token: "expired"))
        XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(freshCalls, 1)
        XCTAssertEqual(Stub.seen, ["Bearer expired", "Bearer fresh"])
    }

    func testValidTokenIsNotRetried() async throws {
        Stub.valid = "ok"
        var freshCalls = 0
        APIClient.shared.freshTokenProvider = { freshCalls += 1; return "other" }
        let (_, resp) = try await APIClient.shared.performAuthorized(request(token: "ok"))
        XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(freshCalls, 0)
        XCTAssertEqual(Stub.seen.count, 1)
    }

    func testRevokedSessionStill401sAfterTheRetry() async throws {
        // a really revoked session: even the fresh token is refused → the caller (send) ends the session
        Stub.valid = "nothing-is-valid"
        APIClient.shared.freshTokenProvider = { "fresh" }
        let (_, resp) = try await APIClient.shared.performAuthorized(request(token: "expired"))
        XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 401)
        XCTAssertEqual(Stub.seen.count, 2) // exactly one retry, no loop
    }

    func testNoFreshTokenMeansNotAuthenticated() async {
        Stub.valid = "fresh"
        APIClient.shared.freshTokenProvider = { nil }
        do {
            _ = try await APIClient.shared.performAuthorized(request(token: "expired"))
            XCTFail("expected notAuthenticated")
        } catch {
            guard case APIError.notAuthenticated = error else { return XCTFail("\(error)") }
        }
    }
}
