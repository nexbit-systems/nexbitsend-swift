import Foundation

/// An error from Nexbit Send, or from reaching it. `status` is 0 when no answer arrived.
public struct NexbitSendError: Error, Sendable, CustomStringConvertible {
    public let status: Int
    /// Stable machine-readable code, for example `client_token_exhausted`, `missing_field` or `network_error`.
    public let code: String
    public let message: String
    public let param: String?
    public let requestID: String?
    /// Seconds the server asked to wait (`Retry-After`), if it said.
    public let retryAfter: Int?

    public init(status: Int, code: String, message: String, param: String? = nil, requestID: String? = nil, retryAfter: Int? = nil) {
        self.status = status
        self.code = code
        self.message = message
        self.param = param
        self.requestID = requestID
        self.retryAfter = retryAfter
    }

    /// The client token expired, was revoked or is unknown: ask your server for a new one.
    public var isClientTokenInvalid: Bool {
        code == "client_token_expired" || code == "client_token_revoked" || code == "invalid_client_token"
    }

    public var description: String {
        "NexbitSendError(\(status) \(code): \(message)\(param.map { ", param: \($0)" } ?? "")\(requestID.map { ", request: \($0)" } ?? ""))"
    }
}
