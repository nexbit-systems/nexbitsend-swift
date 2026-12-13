import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Settings shared by both ways of signing in.
public struct NexbitSendOptions: Sendable {
    public var baseURL: URL
    /// Per attempt.
    public var timeout: TimeInterval
    /// Extra attempts after a 429 (`rate_limited`), a 5xx answer or a network failure. `Retry-After` is honoured.
    public var maxRetries: Int

    public init(baseURL: URL = URL(string: "https://api.send.getnexbit.com")!, timeout: TimeInterval = 30, maxRetries: Int = 2) {
        precondition((0...10).contains(maxRetries), "maxRetries must be between 0 and 10")
        precondition(timeout > 0, "timeout must be positive")
        self.baseURL = baseURL
        self.timeout = timeout
        self.maxRetries = maxRetries
    }
}

/// Holds the current client token so concurrent sends share one fetch.
actor TokenCache {
    private var current: ClientToken?
    private var pending: Task<ClientToken, Error>?

    func token(now: Date, forceNew: Bool, fetch: @escaping @Sendable () async throws -> ClientToken) async throws -> String {
        if !forceNew, let c = current, now.addingTimeInterval(30) < c.expiresAt { return c.token }
        // Callers that arrive while a fetch runs share it, and its checks.
        let task: Task<ClientToken, Error>
        if let p = pending {
            task = p
        } else {
            task = Task {
                let fresh: ClientToken
                do {
                    fresh = try await fetch()
                } catch let e as NexbitSendError {
                    throw e
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw NexbitSendError(status: 0, code: "client_token_unavailable", message: "Could not get a client token from your server: \(error)")
                }
                guard fresh.token.hasPrefix("nbct_") else {
                    throw NexbitSendError(status: 0, code: "client_token_unavailable",
                                          message: "The token provider must return a client token (nbct_...), never an API key.")
                }
                return fresh
            }
            pending = task
        }
        do {
            let fresh = try await task.value
            if pending == task { pending = nil }
            current = fresh
            return fresh.token
        } catch {
            if pending == task { pending = nil }
            throw error
        }
    }

    func clear() { current = nil }
}

/// The Nexbit Send client for iOS, macOS and server-side Swift.
///
/// In an app, sign in with a token provider: your backend mints a short-lived client token for the signed-in user
/// (`POST /v1/client-tokens`). API keys belong on servers only: a key in an app can be extracted and used to send
/// anything from your domains.
///
/// ```swift
/// let send = NexbitSend(tokenProvider: { try await api.nexbitToken() })
/// let result = try await send.sendTemplate("sign-in-code", from: "Kolade Market <hello@kolade.example>",
///                                          to: [email], data: ["code": .string(code)])
/// ```
public final class NexbitSend: Sendable {
    public static let version = "0.1.0"

    private let apiKey: String?
    private let provider: (@Sendable () async throws -> ClientToken)?
    private let options: NexbitSendOptions
    private let session: URLSession
    private let cache = TokenCache()
    let now: @Sendable () -> Date
    let sleep: @Sendable (UInt64) async throws -> Void
    let jitter: @Sendable () -> Double

    /// For servers. Keep the key out of apps.
    public convenience init(apiKey: String, options: NexbitSendOptions = NexbitSendOptions(), session: URLSession = .shared) {
        precondition(apiKey.hasPrefix("nbk_live_") || apiKey.hasPrefix("nbk_test_"), "An API key starts with nbk_live_ or nbk_test_.")
        NexbitSend.warnIfApp()
        self.init(apiKey: apiKey, provider: nil, options: options, session: session)
    }

    /// For apps: `tokenProvider` returns a client token from your backend. It is called again when the token is about
    /// to expire, has expired, was revoked or has used its sends.
    public convenience init(options: NexbitSendOptions = NexbitSendOptions(), session: URLSession = .shared,
                            tokenProvider: @escaping @Sendable () async throws -> ClientToken) {
        self.init(apiKey: nil, provider: tokenProvider, options: options, session: session)
    }

    init(apiKey: String?, provider: (@Sendable () async throws -> ClientToken)?, options: NexbitSendOptions, session: URLSession,
         now: @escaping @Sendable () -> Date = { Date() },
         sleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
         jitter: @escaping @Sendable () -> Double = { Double.random(in: 0...1) }) {
        self.apiKey = apiKey
        self.provider = provider
        self.options = options
        self.session = session
        self.now = now
        self.sleep = sleep
        self.jitter = jitter
    }

    private static let warned = WarnOnce()

    static func warnIfApp() {
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        if warned.first() {
            print("Nexbit Send: this app holds an API key. Anyone can extract it and send email as you. "
                + "Mint client tokens on your server instead: https://send.getnexbit.com/docs/mobile")
        }
        #endif
    }

    // MARK: Messages

    /// Sends a template: the call an app makes. The idempotency key is made up when omitted and reused on retries.
    @discardableResult
    public func sendTemplate(_ templateID: String, from: String, to: [String], data: [String: JSONValue] = [:], cc: [String] = [],
                             idempotencyKey: String? = nil) async throws -> MessageResult {
        try await send(SendRequest(from: from, to: to, templateID: templateID, templateData: data, cc: cc), idempotencyKey: idempotencyKey)
    }

    /// `POST /v1/messages`.
    @discardableResult
    public func send(_ request: SendRequest, idempotencyKey: String? = nil) async throws -> MessageResult {
        guard !request.to.isEmpty else {
            throw NexbitSendError(status: 0, code: "missing_field", message: "Add at least one recipient.", param: "to")
        }
        let body = try JSONEncoder().encode(request)
        return try await call("POST", "/v1/messages", body: body, idempotencyKey: idempotencyKey ?? UUID().uuidString)
    }

    /// `GET /v1/messages/{id}`. With a client token, only messages that token sent.
    public func message(_ id: String) async throws -> Message {
        guard id.hasPrefix("msg_"), id.count == 30, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) else {
            throw NexbitSendError(status: 0, code: "invalid_id", message: "A message id looks like msg_ followed by 26 characters.", param: "id")
        }
        return try await call("GET", "/v1/messages/\(id)", body: nil, idempotencyKey: nil)
    }

    // MARK: Client tokens (servers)

    /// `POST /v1/client-tokens`: on your server, for one app session.
    public func createClientToken(templateIDs: [String], allowedRecipients: [String] = [], allowedRecipientDomains: [String] = [],
                                  maxSends: Int = 1, ttlSeconds: Int = 600, metadata: [String: String] = [:]) async throws -> ClientTokenGrant {
        guard apiKey != nil else {
            throw NexbitSendError(status: 0, code: "api_key_required", message: "Mint client tokens on your server, with an API key.")
        }
        var o: [String: JSONValue] = ["template_ids": .array(templateIDs.map { .string($0) }), "max_sends": .int(maxSends), "ttl_seconds": .int(ttlSeconds)]
        if !allowedRecipients.isEmpty { o["allowed_recipients"] = .array(allowedRecipients.map { .string($0) }) }
        if !allowedRecipientDomains.isEmpty { o["allowed_recipient_domains"] = .array(allowedRecipientDomains.map { .string($0) }) }
        if !metadata.isEmpty { o["metadata"] = .object(metadata.mapValues { .string($0) }) }
        return try await call("POST", "/v1/client-tokens", body: try JSONEncoder().encode(JSONValue.object(o)), idempotencyKey: UUID().uuidString)
    }

    /// `DELETE /v1/client-tokens/{id}`.
    public func revokeClientToken(_ id: String) async throws {
        guard apiKey != nil else {
            throw NexbitSendError(status: 0, code: "api_key_required", message: "Revoke client tokens on your server, with an API key.")
        }
        let _: JSONValue = try await call("DELETE", "/v1/client-tokens/\(id)", body: nil, idempotencyKey: nil)
    }

    /// Forgets the cached client token (after sign-out, for example).
    public func clearClientToken() async { await cache.clear() }

    // MARK: Transport

    private func bearer(forceNew: Bool) async throws -> String {
        if let k = apiKey { return k }
        return try await cache.token(now: now(), forceNew: forceNew, fetch: provider!)
    }

    /// Retry-After when given (capped at a minute), else 0.5 s, 1 s, 2 s... with jitter. In nanoseconds.
    func backoff(attempt: Int, retryAfter: Int?) -> UInt64 {
        if let r = retryAfter, r >= 0 { return UInt64(min(r, 60)) * 1_000_000_000 }
        let base = 0.5 * Double(1 << min(attempt - 1, 6))
        return UInt64(base * (0.8 + 0.4 * jitter()) * 1_000_000_000)
    }

    func call<T: Decodable>(_ method: String, _ path: String, body: Data?, idempotencyKey: String?) async throws -> T {
        var refreshed = false
        var attempt = 0
        while true {
            let token = try await bearer(forceNew: false)
            var req = URLRequest(url: options.baseURL.appendingPathComponent(path), timeoutInterval: options.timeout)
            req.httpMethod = method
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue("nexbit-send-swift/\(NexbitSend.version)", forHTTPHeaderField: "User-Agent")
            if let k = idempotencyKey { req.setValue(k, forHTTPHeaderField: "Idempotency-Key") }
            if let b = body {
                req.httpBody = b
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let err: NexbitSendError
            do {
                let (data, res) = try await fetch(req)
                if (200..<300).contains(res.statusCode) {
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .custom(NexbitSend.decodeDate)
                    if T.self == JSONValue.self, data.isEmpty { return JSONValue.null as! T }
                    return try decoder.decode(T.self, from: data)
                }
                err = NexbitSend.error(status: res.statusCode, data: data, headers: res)
            } catch let e as NexbitSendError {
                throw e
            } catch is CancellationError {
                throw CancellationError()
            } catch let e as DecodingError {
                throw NexbitSendError(status: 0, code: "invalid_response", message: "Nexbit Send answered in an unexpected shape: \(e)")
            } catch {
                err = NexbitSendError(status: 0, code: "network_error", message: "Could not reach Nexbit Send: \(error.localizedDescription)")
            }
            // A client token that lapsed or ran out: ask the provider once for a new one.
            if provider != nil, !refreshed, err.isClientTokenInvalid || err.code == "client_token_exhausted" {
                refreshed = true
                await cache.clear()
                _ = try await bearer(forceNew: true)
                continue
            }
            let retryable = err.status == 0 || err.status >= 500 || (err.status == 429 && err.code == "rate_limited")
            if !retryable || attempt >= options.maxRetries { throw err }
            attempt += 1
            try await sleep(backoff(attempt: attempt, retryAfter: err.retryAfter))
        }
    }

    private func fetch(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await withCheckedThrowingContinuation { cont in
            let task = session.dataTask(with: req) { data, res, error in
                if let error = error { return cont.resume(throwing: error) }
                guard let http = res as? HTTPURLResponse else {
                    return cont.resume(throwing: URLError(.badServerResponse))
                }
                cont.resume(returning: (data ?? Data(), http))
            }
            task.resume()
        }
    }

    static func error(status: Int, data: Data, headers: HTTPURLResponse) -> NexbitSendError {
        struct Envelope: Decodable {
            struct E: Decodable { let code: String?; let message: String?; let param: String?; let request_id: String? }
            let error: E?
        }
        let e = (try? JSONDecoder().decode(Envelope.self, from: data))?.error
        let retryAfter = (headers.value(forHTTPHeaderField: "Retry-After")).flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        return NexbitSendError(status: status, code: e?.code ?? (status == 429 ? "rate_limited" : "http_\(status)"),
                               message: e?.message ?? "Nexbit Send answered \(status).", param: e?.param,
                               requestID: e?.request_id ?? headers.value(forHTTPHeaderField: "X-Request-Id"), retryAfter: retryAfter)
    }

    @Sendable static func decodeDate(_ decoder: Decoder) throws -> Date {
        let s = try decoder.singleValueContainer().decode(String.self)
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: s) { return d }
        throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not an RFC 3339 time: \(s)"))
    }
}

/// True the first time only, across threads.
final class WarnOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func first() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
