import Foundation

/// Optional opt-in bridge that forwards exported WeChat messages to a local Raw Memory engine
/// (`http://127.0.0.1:8765/api/v2/events/batch`) strictly as `local_only` (fail-closed).
public final class RawMemoryBridge: Sendable {
    private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    public static func validatedLoopbackEndpoint(_ raw: String) -> URL? {
        guard var parts = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              ["", "/", "/api/v2/events/batch", "/api/v2/events/batch/"].contains(parts.path),
              (1...65535).contains(parts.port ?? 80) else {
            return nil
        }
        parts.path = "/api/v2/events/batch"
        return parts.url
    }

    /// Resolves local device identifier aligned with Raw Memory Hub (`CONTEXT_HUB_DEVICE_ID` ->
    /// short hostname matching `socket.gethostname().split(".")[0]` -> `"mac-local"`).
    public static func defaultDeviceID(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        hostName: String = ProcessInfo.processInfo.hostName
    ) -> String {
        if let env = environment["CONTEXT_HUB_DEVICE_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }
        if let shortHost = hostName.split(separator: ".").first.map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !shortHost.isEmpty {
            return shortHost
        }
        return "mac-local"
    }

    /// Validates an explicit native reply target ID against Hub's `chat.py` rule
    /// (`[A-Za-z0-9_-]{1,120}`, rejecting boolean/zero placeholders). Never fabricates IDs.
    public static func sanitizedReplyToID(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.count <= 120,
              !["0", "true", "false"].contains(trimmed.lowercased()),
              trimmed.unicodeScalars.allSatisfy({
                  ($0.value >= 0x30 && $0.value <= 0x39)
                      || ($0.value >= 0x41 && $0.value <= 0x5A)
                      || ($0.value >= 0x61 && $0.value <= 0x7A)
                      || $0.value == 0x5F
                      || $0.value == 0x2D
              }) else {
            return nil
        }
        return trimmed
    }

    /// Deterministic 16-char SHA-256 content hash aligned with `rawmemory-connector-wechat@76e491a`
    /// (`EngineManager.computeContentHash`) and Hub `provenance.content_hash`.
    public static func computeContentHash(
        title: String,
        text: String,
        extra: [String: String] = [:]
    ) -> String {
        var parts = [
            "t=" + title.trimmingCharacters(in: .whitespacesAndNewlines),
            "b=" + text.trimmingCharacters(in: .whitespacesAndNewlines),
        ]
        for key in extra.keys.sorted() {
            parts.append("\(key)=\(extra[key] ?? "")")
        }
        return TextSanitizer.sha256Prefix(parts.joined(separator: "\u{1F}"), length: 16)
    }

    public init() {}

    /// Builds `/api/v2/events/batch` event dictionaries aligned with Raw Memory Hub `RawEventIn`
    /// (`origin/main`) and `rawmemory-connector-wechat@76e491a`.
    public static func buildEvents(
        draft: ChatSessionDraft,
        deviceID: String? = nil
    ) -> [[String: Any]] {
        let nonGap = draft.messages.filter { !$0.isGapMarker }
        guard !nonGap.isEmpty else { return [] }

        let sid = "wx_wfa_" + TextSanitizer.sha256Prefix(TextSanitizer.normalizeTitle(draft.title).lowercased(), length: 12)
        let baseMs = Int64(draft.exportedAt.timeIntervalSince1970 * 1000.0)
        let explicitDeviceID = deviceID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDeviceID = (explicitDeviceID?.isEmpty == false) ? explicitDeviceID! : defaultDeviceID()
        var events: [[String: Any]] = []
        events.reserveCapacity(nonGap.count)

        for (idx, msg) in nonGap.enumerated() {
            let tMs = msg.timestampMs ?? (baseMs + Int64(idx + 1))
            let actor = msg.side == .selfUser ? "self" : msg.sender
            let evTitle = "\(draft.title) · \(actor)"
            let isRecalled = msg.recalled
            let validReplyToID = isRecalled ? nil : sanitizedReplyToID(msg.replyToId)

            var content: [String: Any] = [
                "title": evTitle,
                "text": msg.text,
            ]
            if !isRecalled, let u = msg.sharedURL { content["url"] = u }

            var context: [String: Any] = [
                "platform": "wechat",
                "session_id": sid,
                "session_name": draft.title,
                "is_group": draft.isGroup,
                "is_self": msg.side == .selfUser,
                "surface": "chat",
                "capture_mode": draft.source.rawValue,
                "recalled": isRecalled,
                "message_state": isRecalled ? "recalled" : "active",
            ]
            var hashExtra: [String: String] = [
                "sid": sid,
                "actor": actor,
                "recalled": isRecalled ? "1" : "0",
            ]
            if let replyToID = validReplyToID {
                context["reply_to_id"] = replyToID
                hashExtra["reply_to_id"] = replyToID
            }

            let contentHash = computeContentHash(title: evTitle, text: msg.text, extra: hashExtra)
            events.append([
                "source": "wechat",
                "kind": "message",
                "t_start": tMs,
                "t_end": tMs,
                "actor": actor,
                "device_id": resolvedDeviceID,
                "content": content,
                "context": context,
                "provenance": [
                    "connector": "raw-context-wechat-for-agent",
                    "source_id": "wechat:\(sid):\(msg.id)",
                    "content_hash": contentHash,
                ],
                "privacy": [
                    "tier": "local_only",
                    "locked": true,
                ],
            ])
        }

        return events
    }

    @discardableResult
    public func push(draft: ChatSessionDraft, endpoint: String, deviceID: String? = nil) async -> Bool {
        guard let url = Self.validatedLoopbackEndpoint(endpoint) else { return false }
        let events = Self.buildEvents(draft: draft, deviceID: deviceID)
        guard !events.isEmpty else { return false }

        let payload: [String: Any] = ["events": events]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return false }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 4.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let delegate = NoRedirects()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        do {
            let (_, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse {
                return (200...299).contains(http.statusCode)
            }
            return false
        } catch {
            return false
        }
    }
}
