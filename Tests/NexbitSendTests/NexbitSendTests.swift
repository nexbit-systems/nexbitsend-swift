import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import NexbitSend

/// Answers requests from a queue and records them; no network.
final class StubProtocol: URLProtocol {
    struct Reply { var status: Int; var body: String; var headers: [String: String] = [:]; var fail = false }
    static let lock = NSLock()
    static var replies: [Reply] = []
    static var requests: [URLRequest] = []
    static var bodies: [Data] = []

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        replies = []; requests = []; bodies = []
    }

    static func enqueue(_ r: Reply) {
        lock.lock(); defer { lock.unlock() }
        replies.append(r)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        StubProtocol.lock.lock()
        StubProtocol.requests.append(request)
        StubProtocol.bodies.append(request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data())
        let reply = StubProtocol.replies.isEmpty ? Reply(status: 599, body: "{}") : StubProtocol.replies.removeFirst()
        StubProtocol.lock.unlock()
        if reply.fail {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let res = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: res, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func read(_ s: InputStream) -> Data {
        s.open(); defer { s.close() }
        var d = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while s.hasBytesAvailable {
            let n = s.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            d.append(buf, count: n)
        }
        return d
    }
}

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}

let key = "nbk_test_0123456789abcdefghjkmnpqrstvwxyz0123456789abcdefghjk"
let msg = "msg_01jd8x6x6p3v1k4m7q9r2s5t8w"
let accepted = StubProtocol.Reply(status: 202, body: #"{"id":"\#(msg)","object":"message","status":"queued","mode":"test","recipients":[{"id":"rcp_1","address":"ada@example.test","kind":"to","status":"queued"}]}"#)
func failure(_ status: Int, _ code: String, headers: [String: String] = [:]) -> StubProtocol.Reply {
    StubProtocol.Reply(status: status, body: #"{"error":{"type":"x","code":"\#(code)","message":"m","param":"from","request_id":"req_1"}}"#, headers: headers)
}

final class NexbitSendTests: XCTestCase {
    var sleeps = Box<[UInt64]>([])
    var now = Box(Date(timeIntervalSince1970: 1_800_000_000))

    override func setUp() {
        StubProtocol.reset()
        sleeps = Box([])
        now = Box(Date(timeIntervalSince1970: 1_800_000_000))
    }

    func session() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: c)
    }

    func client(apiKey: String? = key, provider: (@Sendable () async throws -> ClientToken)? = nil, retries: Int = 2) -> NexbitSend {
        let s = sleeps, n = now
        return NexbitSend(apiKey: apiKey, provider: provider, options: NexbitSendOptions(baseURL: URL(string: "https://api.send.test")!, maxRetries: retries),
                          session: session(), now: { n.value }, sleep: { s.value.append($0) }, jitter: { 0.5 })
    }

    func body(_ i: Int) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: StubProtocol.bodies[i]) as! [String: Any]
    }

    func testSendsATemplateWithAKey() async throws {
        StubProtocol.enqueue(accepted)
        let r = try await client().sendTemplate("sign-in-code", from: "Kolade <hello@kolade.example>", to: ["ada@example.test"],
                                                 data: ["code": "482913", "items": [["qty": 2]], "paid": true])
        XCTAssertEqual(r.id, msg)
        XCTAssertEqual(r.recipients.first?.address, "ada@example.test")
        let req = StubProtocol.requests[0]
        XCTAssertEqual(req.url?.path, "/v1/messages")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer \(key)")
        XCTAssertNotNil(req.value(forHTTPHeaderField: "Idempotency-Key"))
        let b = try body(0)
        XCTAssertEqual(b["template_id"] as? String, "sign-in-code")
        XCTAssertNil(b["html"])
        XCTAssertNil(b["cc"], "empty fields are left out")
    }

    func testRetriesWithTheSameIdempotencyKey() async throws {
        StubProtocol.enqueue(failure(503, "unavailable"))
        StubProtocol.enqueue(StubProtocol.Reply(status: 0, body: "", fail: true))
        StubProtocol.enqueue(accepted)
        _ = try await client().sendTemplate("t", from: "a@acme.test", to: ["ada@example.test"])
        let keys = Set(StubProtocol.requests.map { $0.value(forHTTPHeaderField: "Idempotency-Key") ?? "" })
        XCTAssertEqual(StubProtocol.requests.count, 3)
        XCTAssertEqual(keys.count, 1)
        XCTAssertEqual(sleeps.value, [500_000_000, 1_000_000_000])
    }

    func testHonoursRetryAfter() async throws {
        StubProtocol.enqueue(failure(429, "rate_limited", headers: ["Retry-After": "3"]))
        StubProtocol.enqueue(accepted)
        _ = try await client().sendTemplate("t", from: "a@acme.test", to: ["ada@example.test"])
        XCTAssertEqual(sleeps.value, [3_000_000_000])
    }

    func testDoesNotRetryClientErrors() async {
        StubProtocol.enqueue(failure(422, "missing_field"))
        do {
            _ = try await client().sendTemplate("t", from: "", to: ["ada@example.test"])
            XCTFail("no error")
        } catch let e as NexbitSendError {
            XCTAssertEqual(e.code, "missing_field")
            XCTAssertEqual(e.param, "from")
            XCTAssertEqual(e.requestID, "req_1")
        } catch { XCTFail("\(error)") }
        XCTAssertEqual(StubProtocol.requests.count, 1)
    }

    func testTokenIsCachedAndRefreshed() async throws {
        let calls = Box(0)
        let n = now
        let c = client(apiKey: nil, provider: { calls.value += 1; return ClientToken(token: "nbct_test_\(calls.value)", expiresAt: n.value.addingTimeInterval(600)) })
        for _ in 0..<3 { StubProtocol.enqueue(accepted) }
        _ = try await c.sendTemplate("t", from: "a@acme.test", to: ["ada@example.test"])
        _ = try await c.sendTemplate("t", from: "a@acme.test", to: ["ada@example.test"])
        XCTAssertEqual(calls.value, 1)
        now.value = now.value.addingTimeInterval(580)
        _ = try await c.sendTemplate("t", from: "a@acme.test", to: ["ada@example.test"])
        XCTAssertEqual(calls.value, 2)
        XCTAssertEqual(StubProtocol.requests.map { $0.value(forHTTPHeaderField: "Authorization") ?? "" },
                       ["Bearer nbct_test_1", "Bearer nbct_test_1", "Bearer nbct_test_2"])
    }

    func testExpiredOrExhaustedTokenIsRefreshedOnce() async throws {
        let calls = Box(0)
        let n = now
        let c = client(apiKey: nil, provider: { calls.value += 1; return ClientToken(token: "nbct_test_\(calls.value)", expiresAt: n.value.addingTimeInterval(600)) })
        StubProtocol.enqueue(failure(401, "client_token_expired"))
        StubProtocol.enqueue(accepted)
        _ = try await c.sendTemplate("t", from: "a@acme.test", to: ["ada@example.test"])
        XCTAssertEqual(calls.value, 2)
        StubProtocol.enqueue(failure(429, "client_token_exhausted"))
        StubProtocol.enqueue(failure(429, "client_token_exhausted"))
        do {
            _ = try await c.sendTemplate("t", from: "a@acme.test", to: ["ada@example.test"])
            XCTFail("no error")
        } catch let e as NexbitSendError {
            XCTAssertEqual(e.code, "client_token_exhausted")
        }
        XCTAssertEqual(calls.value, 3)
        XCTAssertTrue(sleeps.value.isEmpty)
    }

    func testProviderMustNotReturnAnAPIKey() async {
        let n = now
        let c = client(apiKey: nil, provider: { ClientToken(token: key, expiresAt: n.value.addingTimeInterval(600)) })
        do {
            _ = try await c.sendTemplate("t", from: "a@acme.test", to: ["ada@example.test"])
            XCTFail("no error")
        } catch let e as NexbitSendError {
            XCTAssertEqual(e.code, "client_token_unavailable")
        } catch { XCTFail("\(error)") }
        XCTAssertTrue(StubProtocol.requests.isEmpty)
    }

    func testAppsCannotMint() async {
        let n = now
        let c = client(apiKey: nil, provider: { ClientToken(token: "nbct_test_1", expiresAt: n.value.addingTimeInterval(600)) })
        do {
            _ = try await c.createClientToken(templateIDs: ["t"], allowedRecipients: ["ada@example.test"])
            XCTFail("no error")
        } catch let e as NexbitSendError {
            XCTAssertEqual(e.code, "api_key_required")
        } catch { XCTFail("\(error)") }
    }

    func testServerMintsAndRevokes() async throws {
        StubProtocol.enqueue(StubProtocol.Reply(status: 201, body: #"""
        {"id":"ctk_1","object":"client_token","token":"nbct_test_abc","mode":"test","template_ids":["tpl_1"],"allowed_recipients":["ada@example.test"],
         "allowed_recipient_domains":[],"max_sends":2,"sends_used":0,"metadata":{"user":"42"},"created_at":"2026-12-13T10:00:00.000Z","expires_at":"2026-12-13T10:10:00.000Z"}
        """#))
        StubProtocol.enqueue(StubProtocol.Reply(status: 200, body: #"{"id":"ctk_1","object":"client_token","deleted":true}"#))
        let c = client()
        let g = try await c.createClientToken(templateIDs: ["sign-in-code"], allowedRecipients: ["ada@example.test"], maxSends: 2, metadata: ["user": "42"])
        XCTAssertEqual(g.clientToken?.token, "nbct_test_abc")
        XCTAssertEqual(g.metadata["user"], "42")
        XCTAssertFalse(g.description.contains("nbct_test_abc"))
        let b = try body(0)
        XCTAssertEqual(b["max_sends"] as? Int, 2)
        XCTAssertNil(b["allowed_recipient_domains"])
        try await c.revokeClientToken("ctk_1")
        XCTAssertEqual(StubProtocol.requests[1].httpMethod, "DELETE")
    }

    func testReadsAMessageAndChecksTheID() async throws {
        StubProtocol.enqueue(StubProtocol.Reply(status: 200, body: #"{"id":"\#(msg)","status":"delivered","from":"a@acme.test","subject":"Code","template_id":"tpl_1","created_at":"x","recipients":[{"id":"rcp_1","address":"ada@example.test","kind":"to","status":"delivered"}]}"#))
        let m = try await client().message(msg)
        XCTAssertEqual(m.recipients.first?.status, "delivered")
        do {
            _ = try await client().message("../v1/api-keys")
            XCTFail("no error")
        } catch let e as NexbitSendError { XCTAssertEqual(e.code, "invalid_id") }
    }

    func testBackoff() {
        let c = client()
        XCTAssertEqual(c.backoff(attempt: 1, retryAfter: nil), 500_000_000)
        XCTAssertEqual(c.backoff(attempt: 4, retryAfter: nil), 4_000_000_000)
        XCTAssertEqual(c.backoff(attempt: 1, retryAfter: 600), 60_000_000_000)
    }
}
