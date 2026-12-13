import Foundation

/// A client token minted by your server (`POST /v1/client-tokens`), as your app receives it.
public struct ClientToken: Sendable, Equatable, CustomStringConvertible {
    /// `nbct_live_...` or `nbct_test_...`.
    public let token: String
    /// When it stops working. The client asks for a new one 30 seconds before.
    public let expiresAt: Date

    public init(token: String, expiresAt: Date) {
        self.token = token
        self.expiresAt = expiresAt
    }

    public var description: String { "ClientToken(\(token.prefix(14))…, expiresAt: \(expiresAt))" }
}

/// A message to send. With a client token only `from`, `to`, `cc`, `templateID`, `templateData`, `tags` and `metadata`
/// are allowed; the rest is for servers.
public struct SendRequest: Sendable, Encodable {
    public var from: String
    public var to: [String]
    public var cc: [String] = []
    public var templateID: String?
    public var templateData: [String: JSONValue] = [:]
    public var subject: String?
    public var html: String?
    public var text: String?
    public var bcc: [String] = []
    public var replyTo: [String] = []
    public var tags: [String: String] = [:]
    public var metadata: [String: String] = [:]

    public init(from: String, to: [String], templateID: String? = nil, templateData: [String: JSONValue] = [:], cc: [String] = [],
                subject: String? = nil, html: String? = nil, text: String? = nil, bcc: [String] = [], replyTo: [String] = [],
                tags: [String: String] = [:], metadata: [String: String] = [:]) {
        self.from = from
        self.to = to
        self.templateID = templateID
        self.templateData = templateData
        self.cc = cc
        self.subject = subject
        self.html = html
        self.text = text
        self.bcc = bcc
        self.replyTo = replyTo
        self.tags = tags
        self.metadata = metadata
    }

    enum CodingKeys: String, CodingKey {
        case from, to, cc, bcc, subject, html, text, tags, metadata
        case templateID = "template_id", templateData = "template_data", replyTo = "reply_to"
    }

    /// Leaves out empty and unset fields, which a client token would otherwise be refused for.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(from, forKey: .from)
        try c.encode(to, forKey: .to)
        if !cc.isEmpty { try c.encode(cc, forKey: .cc) }
        if !bcc.isEmpty { try c.encode(bcc, forKey: .bcc) }
        if !replyTo.isEmpty { try c.encode(replyTo, forKey: .replyTo) }
        try c.encodeIfPresent(subject, forKey: .subject)
        try c.encodeIfPresent(html, forKey: .html)
        try c.encodeIfPresent(text, forKey: .text)
        try c.encodeIfPresent(templateID, forKey: .templateID)
        if !templateData.isEmpty { try c.encode(templateData, forKey: .templateData) }
        if !tags.isEmpty { try c.encode(tags, forKey: .tags) }
        if !metadata.isEmpty { try c.encode(metadata, forKey: .metadata) }
    }
}

public struct Recipient: Sendable, Decodable, Equatable {
    public let id: String
    public let address: String
    public let kind: String
    public let status: String
}

/// The answer to a send.
public struct MessageResult: Sendable, Decodable, Equatable {
    public let id: String
    public let status: String
    public let mode: String
    public let recipients: [Recipient]
}

/// A message with its recipients.
public struct Message: Sendable, Decodable, Equatable {
    public let id: String
    public let status: String
    public let from: String
    public let subject: String
    public let templateID: String?
    public let createdAt: String
    public let recipients: [Recipient]

    enum CodingKeys: String, CodingKey {
        case id, status, from, subject, recipients
        case templateID = "template_id", createdAt = "created_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? ""
        from = try c.decodeIfPresent(String.self, forKey: .from) ?? ""
        subject = try c.decodeIfPresent(String.self, forKey: .subject) ?? ""
        templateID = try c.decodeIfPresent(String.self, forKey: .templateID)
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        recipients = try c.decodeIfPresent([Recipient].self, forKey: .recipients) ?? []
    }
}

/// A client token as minted on your server. `token` is only in the mint answer.
public struct ClientTokenGrant: Sendable, Decodable, CustomStringConvertible {
    public let id: String
    public let token: String?
    public let mode: String
    public let templateIDs: [String]
    public let allowedRecipients: [String]
    public let allowedRecipientDomains: [String]
    public let maxSends: Int
    public let sendsUsed: Int
    public let expiresAt: Date
    public let metadata: [String: String]

    enum CodingKeys: String, CodingKey {
        case id, token, mode, metadata
        case templateIDs = "template_ids", allowedRecipients = "allowed_recipients"
        case allowedRecipientDomains = "allowed_recipient_domains", maxSends = "max_sends", sendsUsed = "sends_used", expiresAt = "expires_at"
    }

    /// What to hand to your app.
    public var clientToken: ClientToken? { token.map { ClientToken(token: $0, expiresAt: expiresAt) } }

    public var description: String { "ClientTokenGrant(\(id), mode: \(mode), maxSends: \(maxSends), expiresAt: \(expiresAt))" }
}
