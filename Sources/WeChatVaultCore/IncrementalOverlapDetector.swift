import Foundation
import WeChatForAgentCore

/// Determines when an upward full-history backfill has solidly bridged back into
/// previously archived local history, allowing safe incremental early-stop on re-runs.
public enum IncrementalOverlapDetector: Sendable {
    public struct Evaluation: Equatable, Sendable {
        public let shouldStopEarly: Bool
        public let matchedCount: Int
        public let reason: String

        public init(shouldStopEarly: Bool, matchedCount: Int, reason: String) {
            self.shouldStopEarly = shouldStopEarly
            self.matchedCount = matchedCount
            self.reason = reason
        }
    }

    /// Evaluates whether `freshMessages` (chronological, oldest→newest, captured starting from bottom)
    /// solidly overlaps `archivedMessages` (chronological, oldest→newest) when `previouslyReachedTop` is true.
    public static func evaluate(
        freshMessages: [ChatMessage],
        archivedMessages: [ChatMessage],
        previouslyReachedTop: Bool
    ) -> Evaluation {
        guard previouslyReachedTop else {
            return Evaluation(shouldStopEarly: false, matchedCount: 0, reason: "history_not_yet_at_top")
        }

        // Only evaluate the contiguous suffix AFTER the latest gap marker in `freshMessages` so an
        // unbridged scroll gap near the bottom never triggers a premature early-stop.
        let freshContiguous: [ChatMessage]
        if let lastGapIdx = freshMessages.lastIndex(where: { $0.isGapMarker }) {
            freshContiguous = Array(freshMessages[(lastGapIdx + 1)...])
        } else {
            freshContiguous = freshMessages
        }

        let fresh = freshContiguous.filter { !$0.isGapMarker }
        let archived = archivedMessages.filter { !$0.isGapMarker }
        guard !fresh.isEmpty, !archived.isEmpty else {
            return Evaluation(shouldStopEarly: false, matchedCount: 0, reason: "insufficient_messages")
        }

        // Inspect the oldest slice of `fresh` (since we scroll upward from newest → oldest)
        // and check if it aligns cleanly onto any contiguous slice of `archived`.
        let maxAnchorLen = min(fresh.count, archived.count, 16)
        guard maxAnchorLen > 0 else {
            return Evaluation(shouldStopEarly: false, matchedCount: 0, reason: "no_overlap_window")
        }

        var bestMatchLen = 0
        var bestStrongAnchors = 0
        var bestExactTimestampMatches = 0

        // Allow up to 2 leading messages in `fresh` to be edge-clipped/newly-resolved before the exact anchor starts.
        let maxFreshOffset = min(2, max(0, fresh.count - 1))
        for freshStart in 0...maxFreshOffset {
            let remainingFresh = fresh.count - freshStart
            for archStart in 0..<archived.count {
                let limit = min(remainingFresh, archived.count - archStart, 20)
                var runLen = 0
                var strongAnchors = 0
                var exactTimeMatches = 0

                while runLen < limit {
                    let f = fresh[freshStart + runLen]
                    let a = archived[archStart + runLen]
                    guard messagesMatch(f, a) else { break }
                    if isStrongAnchor(f) { strongAnchors += 1 }
                    if hasExactTimestampMatch(f, a) { exactTimeMatches += 1 }
                    runLen += 1
                }

                if runLen > bestMatchLen
                    || (runLen == bestMatchLen && strongAnchors > bestStrongAnchors)
                {
                    bestMatchLen = runLen
                    bestStrongAnchors = strongAnchors
                    bestExactTimestampMatches = exactTimeMatches
                }
            }
        }

        // Case 1: Tiny archived chats (1-2 total messages) — require ALL archived messages to match consecutively.
        if archived.count <= 2 {
            if bestMatchLen == archived.count && (bestStrongAnchors >= 1 || bestExactTimestampMatches >= 1) {
                return Evaluation(
                    shouldStopEarly: true,
                    matchedCount: bestMatchLen,
                    reason: "matched_full_small_archive"
                )
            }
            return Evaluation(shouldStopEarly: false, matchedCount: bestMatchLen, reason: "small_archive_incomplete_match")
        }

        // Case 2: Standard chats (>= 3 archived messages) — require >= 3 consecutive matching messages
        // with at least 1 strong anchor (blocks false early-stops on repeated "好"/"收到" bursts).
        if bestMatchLen >= 3 && bestStrongAnchors >= 1 {
            return Evaluation(
                shouldStopEarly: true,
                matchedCount: bestMatchLen,
                reason: "contiguous_strong_overlap_\(bestMatchLen)"
            )
        }

        // Case 3: 2 consecutive matching messages where at least 1 has an exact timestamp match AND >= 6-char text.
        if bestMatchLen >= 2 && bestExactTimestampMatches >= 1 && bestStrongAnchors >= 1 {
            return Evaluation(
                shouldStopEarly: true,
                matchedCount: bestMatchLen,
                reason: "timestamped_overlap_\(bestMatchLen)"
            )
        }

        return Evaluation(shouldStopEarly: false, matchedCount: bestMatchLen, reason: "overlap_below_threshold")
    }

    private static func normalizeForOverlap(_ text: String) -> String {
        let canonicalPlaceholders = text.replacingOccurrences(
            of: #"\[(PHONE|EMAIL|ID|ID_CARD|BANK|BANK_CARD|API_KEY|KEY)_\d+\]"#,
            with: "[$1]",
            options: .regularExpression
        )
        return TextSanitizer.normalizeForDedup(canonicalPlaceholders)
    }

    private static func messagesMatch(_ lhs: ChatMessage, _ rhs: ChatMessage) -> Bool {
        guard lhs.side == rhs.side else { return false }
        let lNorm = normalizeForOverlap(lhs.text)
        let rNorm = normalizeForOverlap(rhs.text)
        guard !lNorm.isEmpty, lNorm == rNorm else { return false }

        // If BOTH carry explicit full timestamps, they must match within ±1 minute (tolerating OCR minute rollover).
        if let lt = lhs.timestampMs, let rt = rhs.timestampMs {
            if abs(lt - rt) > 120_000 { return false }
        } else if let ll = lhs.timeLabel, let rl = rhs.timeLabel,
                  ll.count >= 16, rl.count >= 16, ll != rl
        {
            return false
        }
        return true
    }

    private static func isStrongAnchor(_ message: ChatMessage) -> Bool {
        let norm = TextSanitizer.normalizeForDedup(message.text)
        if norm.count >= 6 { return true }
        if message.sharedURL != nil { return true }
        if message.text.hasPrefix("[图片] @") || message.text.hasPrefix("[附件] @") { return true }
        if let t = message.timeLabel, t.count >= 16, norm.count >= 3 { return true }
        return false
    }

    private static func hasExactTimestampMatch(_ lhs: ChatMessage, _ rhs: ChatMessage) -> Bool {
        if let lt = lhs.timestampMs, let rt = rhs.timestampMs, lt == rt {
            return true
        }
        if let ll = lhs.timeLabel, let rl = rhs.timeLabel, ll.count >= 16, ll == rl {
            return true
        }
        return false
    }
}
