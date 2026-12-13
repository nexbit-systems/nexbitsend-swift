# NexbitSend for iOS, macOS and server-side Swift

Sends email through [Nexbit Send](https://send.getnexbit.com) with async/await and `URLSession`. iOS 15, macOS 12,
tvOS 15, watchOS 8 and Linux (Swift 5.9 or newer). No dependencies. MIT licence.

## Install (Swift Package Manager)

In Xcode: File > Add Package Dependencies, then the package URL from the docs. In `Package.swift`:

```swift
.product(name: "NexbitSend", package: "NexbitSend")
```

## In an app: use client tokens, never an API key

An API key inside an app can be extracted from the binary and used to send anything from your domains. Your backend
mints a short-lived **client token** for the signed-in user, limited to your templates and that user's address:

```swift
import NexbitSend

let send = NexbitSend(tokenProvider: {
    let t = try await MyAPI.shared.nexbitToken()          // your backend
    return ClientToken(token: t.token, expiresAt: t.expiresAt)
})

let result = try await send.sendTemplate("sign-in-code",
                                         from: "Kolade Market <hello@kolade.example>",
                                         to: [user.email],
                                         data: ["code": .string(code)])
```

The client keeps the token until 30 seconds before it expires, and asks your provider again when it expires, is
revoked or has used its sends. `try await send.message(result.id)` reads back a message the token sent.

## On your server

```swift
let nexbit = NexbitSend(apiKey: ProcessInfo.processInfo.environment["NEXBIT_SEND_KEY"]!)
let grant = try await nexbit.createClientToken(templateIDs: ["sign-in-code"], allowedRecipients: [user.email],
                                               maxSends: 3, ttlSeconds: 600)
// return grant.token and grant.expiresAt to the app
```

The key needs the `client_tokens:write` scope (or `full_access`). A client token can only send its templates to its
recipients; it cannot set the subject, HTML, attachments, headers or bcc.

## Behaviour

- Retries 429 (`rate_limited`), 5xx and network failures up to `maxRetries` (default 2), honouring `Retry-After`,
  otherwise 0.5 s, 1 s, 2 s with jitter. Sends carry an `Idempotency-Key` that stays the same on retries.
- Errors are `NexbitSendError` with `status`, `code`, `param` and `requestID`.
- `NexbitSendOptions(baseURL:timeout:maxRetries:)`; pass your own `URLSession` if you need one.
- In an iOS, tvOS or watchOS app, `NexbitSend(apiKey:)` prints a one-time warning.

Docs: https://send.getnexbit.com/docs/mobile/ios

## Develop

`swift test` (tests stub the network with `URLProtocol`). CI runs them on Linux (`sdks:mobile:swift`).
