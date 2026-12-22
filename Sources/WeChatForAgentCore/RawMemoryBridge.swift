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

    public init() {}

    @discardableResult
    public func push(draft: ChatSessionDraft, endpoint: String) async -> Bool {
        guard let url = Self.validatedLoopbackEndpoint(endpoint) else { return false }
        let nonGap = draft.messages.filter { !$0.isGapMarker }
        guard !nonGap.isEmpty else { return false }

        let sid = "wx_wfa_" + TextSanitizer.sha256Prefix(TextSanitizer.normalizeTitle(draft.title).lowercased(), length: 12)
        let baseMs = Int64(draft.exportedAt.timeIntervalSince1970 * 1000.0)
        var events: [[String: Any]] = []

        for (idx, msg) in nonGap.enumerated() {
            let tMs = msg.timestampMs ?? (baseMs + Int64(idx + 1))
            let actor = msg.side == .selfUser ? "self" : msg.sender
            var content: [String: Any] = [
                "title": "\(draft.title) · \(actor)",
                "text": msg.text,
            ]
            if let u = msg.sharedURL { content["url"] = u }
            events.append([
                "source": "wechat",
                "kind": "message",
                "t_start": tMs,
                "t_end": tMs,
                "actor": actor,
                "content": content,
                "context": [
                    "platform": "wechat",
                    "session_id": sid,
                    "session_name": draft.title,
                    "is_group": draft.isGroup,
                    "is_self": msg.side == .selfUser,
                    "surface": "chat",
                    "capture_mode": draft.source.rawValue,
                ],
                "provenance": [
                    "connector": "raw-context-wechat-for-agent",
                    "source_id": "wechat:\(sid):\(msg.id)",
                ],
                "privacy": [
                    "tier": "local_only",
                    "locked": true,
                ],
            ])
        }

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
