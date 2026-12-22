import CryptoKit
import Foundation

/// One WeChat share (≤100 messages per WeChat merged-forward) collected into a multi-batch session.
public struct CollectedShareBatch: Identifiable, Equatable, Sendable {
    public var id: String
    public var receivedAt: Date
    public var title: String
    public var isGroup: Bool
    public var messages: [ChatMessage]
    public var attachments: [ExtractedForwardAttachment]
    /// Anchor for where this batch starts, e.g. `14:20 张三: 第一条消息…`.
    public var firstMessagePreview: String
    /// Anchor for where the next batch should start, e.g. `15:02 李四: 最后一条…`.
    public var lastMessagePreview: String

    public init(
        id: String,
        receivedAt: Date,
        title: String,
        isGroup: Bool,
        messages: [ChatMessage],
        attachments: [ExtractedForwardAttachment],
        firstMessagePreview: String,
        lastMessagePreview: String
    ) {
        self.id = id
        self.receivedAt = receivedAt
        self.title = title
        self.isGroup = isGroup
        self.messages = messages
        self.attachments = attachments
        self.firstMessagePreview = firstMessagePreview
        self.lastMessagePreview = lastMessagePreview
    }

    public var messageCount: Int { messages.filter { !$0.isGapMarker }.count }

    /// `HH:mm Sender: text…` single-line preview used as a batch boundary anchor.
    public static func preview(of message: ChatMessage?, maxTextLength: Int = 24) -> String {
        guard let message else { return "" }
        var time = ""
        if let label = message.timeLabel, !label.isEmpty {
            if let range = label.range(of: #"\d{1,2}:\d{2}"#, options: .regularExpression) {
                time = String(label[range])
            } else {
                time = TextSanitizer.singleLine(label)
            }
        }
        let sender = TextSanitizer.singleLine(message.sender)
        let text = TextSanitizer.singleLine(message.text)
        let clipped = text.count > maxTextLength ? String(text.prefix(maxTextLength)) + "…" : text
        let head = [time, sender.isEmpty ? "" : "\(sender):"].filter { !$0.isEmpty }.joined(separator: " ")
        return head.isEmpty ? clipped : "\(head) \(clipped)"
    }
}

/// Collects several WeChat merged-forward shares (WeChat caps each at 100 messages) and merges them into one
/// chronological, de-duplicated session — even when the user re-selects overlapping messages between batches.
public final class ShareBatchCollector: @unchecked Sendable {
    public static let defaultSessionTitle = "微信分批聊天记录"

    private let lock = NSLock()
    private var _batches: [CollectedShareBatch] = []
    private var _sessionTitleOverride: String?

    public init() {}

    public private(set) var batches: [CollectedShareBatch] {
        get { lock.withLock { _batches } }
        set { lock.withLock { _batches = newValue } }
    }

    public private(set) var sessionTitleOverride: String? {
        get { lock.withLock { _sessionTitleOverride } }
        set { lock.withLock { _sessionTitleOverride = newValue } }
    }

    public var isEmpty: Bool { lock.withLock { _batches.isEmpty } }
    public var batchCount: Int { lock.withLock { _batches.count } }
    public var rawTotalMessageCount: Int { lock.withLock { _batches.reduce(0) { $0 + $1.messageCount } } }
    public var totalAttachmentCount: Int { lock.withLock { _batches.reduce(0) { $0 + $1.attachments.count } } }

    public var effectiveTitle: String {
        lock.withLock { Self.effectiveTitle(override: _sessionTitleOverride, batches: _batches) }
    }

    public var distinctNonGenericTitles: [String] {
        lock.withLock {
            var seen = Set<String>()
            var result: [String] = []
            for batch in _batches {
                let cleaned = TextSanitizer.sanitize(batch.title, as: .title)
                guard !cleaned.isEmpty, !ParsedNativeForward.isGenericTitle(cleaned) else { continue }
                let key = cleaned.lowercased()
                if seen.insert(key).inserted {
                    result.append(cleaned)
                }
            }
            return result
        }
    }

    public var hasMixedChats: Bool {
        distinctNonGenericTitles.count > 1
    }

    @discardableResult
    public func appendBatch(_ parsed: ParsedNativeForward, batchID: String, receivedAt: Date = Date()) -> CollectedShareBatch {
        let visible = parsed.messages.filter { !$0.isGapMarker }
        let batch = CollectedShareBatch(
            id: batchID,
            receivedAt: receivedAt,
            title: parsed.title,
            isGroup: parsed.isGroup,
            messages: parsed.messages,
            attachments: parsed.attachments,
            firstMessagePreview: CollectedShareBatch.preview(of: visible.first),
            lastMessagePreview: CollectedShareBatch.preview(of: visible.last)
        )
        lock.withLock {
            if let idx = _batches.firstIndex(where: { $0.id == batchID }) {
                _batches[idx] = batch
            } else {
                _batches.append(batch)
            }
        }
        return batch
    }

    public func removeBatch(id: String) {
        lock.withLock { _batches.removeAll { $0.id == id } }
    }

    public func setSessionTitle(_ title: String?) {
        let cleaned = title.map { TextSanitizer.sanitize($0, as: .title) }
        lock.withLock { _sessionTitleOverride = (cleaned?.isEmpty ?? true) ? nil : cleaned }
    }

    public func clear() {
        lock.withLock {
            _batches.removeAll()
            _sessionTitleOverride = nil
        }
    }

    /// Chronologically merges all batches, removing overlapping duplicates between batches and duplicate attachments.
    public func buildMergedResult() -> (draft: ChatSessionDraft, attachments: [ExtractedForwardAttachment], deduplicatedCount: Int)? {
        let (snapshot, override) = lock.withLock { (_batches, _sessionTitleOverride) }
        guard !snapshot.isEmpty else { return nil }

        let ordered = Self.chronologicalOrder(snapshot)
        var merged: [ChatMessage] = []
        var deduplicated = 0
        for batch in ordered {
            let (appended, dropped) = Self.mergeBatch(batch.messages, into: merged)
            merged = appended
            deduplicated += dropped
        }
        if !merged.isEmpty, merged.allSatisfy({ $0.isGapMarker || $0.timestampMs != nil }) {
            // Stable re-sort so messages recovered from a later batch's overlap window land in time order.
            var lastTs: Int64 = Int64.min
            let keyed = merged.enumerated().map { pair -> (Int64, Int, ChatMessage) in
                if let ts = pair.element.timestampMs { lastTs = ts }
                return (lastTs, pair.offset, pair.element)
            }
            merged = keyed.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2)
        }

        let attachments = Self.dedupAttachments(ordered.flatMap(\.attachments))
        var senders = Set<String>()
        for msg in merged where !msg.isGapMarker && msg.side != .system {
            senders.insert(msg.sender.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let isGroup = ordered.contains(where: \.isGroup) || senders.count > 2
        let draft = ChatSessionDraft(
            title: Self.effectiveTitle(override: override, batches: snapshot),
            isGroup: isGroup,
            source: .fileImport,
            messages: merged,
            exportedAt: Date(),
            gapCount: merged.filter(\.isGapMarker).count,
            sourceDetail: "wechat_native_forward · \(snapshot.count) 批 · 去重 \(deduplicated) 条"
        )
        return (draft, attachments, deduplicated)
    }

    // MARK: - Internals

    static func effectiveTitle(override: String?, batches: [CollectedShareBatch]) -> String {
        if let override, !override.isEmpty { return override }
        var counts: [String: Int] = [:]
        var firstSeen: [String: Int] = [:]
        for (idx, batch) in batches.enumerated() {
            let title = TextSanitizer.sanitize(batch.title, as: .title)
            guard !title.isEmpty, !ParsedNativeForward.isGenericTitle(title) else { continue }
            counts[title, default: 0] += 1
            if firstSeen[title] == nil { firstSeen[title] = idx }
        }
        let best = counts.max { lhs, rhs in
            lhs.value == rhs.value ? firstSeen[lhs.key]! > firstSeen[rhs.key]! : lhs.value < rhs.value
        }
        return best?.key ?? defaultSessionTitle
    }

    /// Sorts by earliest message timestamp when every batch has one; otherwise keeps arrival order.
    static func chronologicalOrder(_ batches: [CollectedShareBatch]) -> [CollectedShareBatch] {
        let keys = batches.map { batch in batch.messages.compactMap(\.timestampMs).min() }
        guard keys.allSatisfy({ $0 != nil }) else { return batches }
        return batches.enumerated().sorted { lhs, rhs in
            let l = keys[lhs.offset]!, r = keys[rhs.offset]!
            return l == r ? lhs.offset < rhs.offset : l < r
        }.map(\.element)
    }

    static func dedupKey(_ m: ChatMessage) -> String {
        let sender = TextSanitizer.singleLine(m.sender).lowercased()
        return "\(sender)|\(m.timeLabel ?? "")|\(TextSanitizer.normalizeForDedup(m.text))"
    }

    static func sameMessage(_ a: ChatMessage, _ b: ChatMessage) -> Bool {
        a.id == b.id || dedupKey(a) == dedupKey(b)
    }

    /// 1) Drops the longest prefix of `incoming` that equals a suffix of `merged` (classic re-selected overlap).
    /// 2) Within the remaining time-overlap window, drops messages already present (multiset-aware so genuinely
    ///    repeated short replies like "好的" are preserved).
    static func mergeBatch(_ rawIncoming: [ChatMessage], into merged: [ChatMessage]) -> ([ChatMessage], Int) {
        let incoming = rawIncoming
        guard !merged.isEmpty else { return (incoming, 0) }
        guard !incoming.isEmpty else { return (merged, 0) }

        let mergedReal = merged.filter { !$0.isGapMarker }
        var overlap = 0
        let maxK = min(mergedReal.count, incoming.count)
        if maxK > 0 {
            for k in stride(from: maxK, through: 1, by: -1) {
                var ok = true
                let base = mergedReal.count - k
                for j in 0..<k where !sameMessage(mergedReal[base + j], incoming[j]) {
                    ok = false
                    break
                }
                if ok {
                    overlap = k
                    break
                }
            }
        }
        var remaining = Array(incoming.dropFirst(overlap))
        var dropped = overlap

        // Interior subset dedup for fallback batches lacking `timestampMs`:
        // if the entire incoming slice already appears contiguously in `mergedReal`, drop it.
        if overlap == 0,
           !remaining.isEmpty,
           remaining.count <= mergedReal.count,
           remaining.allSatisfy({ $0.timestampMs == nil })
        {
            let maxStart = mergedReal.count - remaining.count
            var isContiguousSubset = false
            for start in 0...maxStart {
                var matched = true
                for j in 0..<remaining.count where !sameMessage(mergedReal[start + j], remaining[j]) {
                    matched = false
                    break
                }
                if matched {
                    isContiguousSubset = true
                    break
                }
            }
            if isContiguousSubset {
                return (merged, dropped + remaining.count)
            }
        }

        // Time-window multiset dedup for partially overlapping / reordered selections.
        if let windowStart = remaining.compactMap(\.timestampMs).min(),
           let mergedEnd = mergedReal.compactMap(\.timestampMs).max(),
           windowStart <= mergedEnd {
            var available: [String: Int] = [:]
            for m in mergedReal {
                if let ts = m.timestampMs, ts >= windowStart { available[dedupKey(m), default: 0] += 1 }
            }
            // Messages consumed by the suffix/prefix overlap are already accounted for.
            for m in incoming.prefix(overlap) {
                let key = dedupKey(m)
                if let c = available[key], c > 0 { available[key] = c - 1 }
            }
            remaining = remaining.filter { m in
                guard !m.isGapMarker, let ts = m.timestampMs, ts <= mergedEnd else { return true }
                let key = dedupKey(m)
                if let c = available[key], c > 0 {
                    available[key] = c - 1
                    dropped += 1
                    return false
                }
                return true
            }
        }
        return (merged + remaining, dropped)
    }

    static func dedupAttachments(_ attachments: [ExtractedForwardAttachment]) -> [ExtractedForwardAttachment] {
        var seen = Set<String>()
        var result: [ExtractedForwardAttachment] = []
        for att in attachments {
            let key = fileDigest(att.fileURL).map { "sha256:\($0)" }
                ?? "name:\(att.displayName.lowercased())|\(att.byteSize)"
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            result.append(att)
        }
        return result
    }

    static func fileDigest(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        do {
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        } catch {
            return nil
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
