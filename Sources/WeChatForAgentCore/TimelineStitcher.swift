import Foundation

/// Stitches overlapping top-to-bottom WeChat OCR frames into one strictly chronological timeline.
/// Handles upward scrolling (prepend), downward scrolling (append), edge-clipped bubble upgrades,
/// jitter frames, and discontinuous scroll gaps cleanly.
public final class TimelineStitcher {
    public enum ScrollDirection: String, Equatable, Sendable {
        case initial
        case up
        case down
        case unchanged
        case gapUp
        case gapDown
    }

    public struct FrameMergeReport: Equatable, Sendable {
        public let direction: ScrollDirection
        public let addedCount: Int
        public let upgradedCount: Int
        public let totalMessages: Int
        public let gapCount: Int
        public let discardedMediaPaths: [String]

        public init(
            direction: ScrollDirection,
            addedCount: Int,
            upgradedCount: Int,
            totalMessages: Int,
            gapCount: Int,
            discardedMediaPaths: [String] = []
        ) {
            self.direction = direction
            self.addedCount = addedCount
            self.upgradedCount = upgradedCount
            self.totalMessages = totalMessages
            self.gapCount = gapCount
            self.discardedMediaPaths = discardedMediaPaths
        }
    }

    private static let genericFallbackSessionTitles: Set<String> = [
        "当前微信会话",
        "微信会话",
    ]

    private struct Entry {
        var bubble: CapturedBubble
        var norm: String
        var isGapMarker: Bool = false

        init(bubble: CapturedBubble) {
            self.bubble = bubble
            self.norm = TextSanitizer.normalizeForDedup(bubble.text)
        }

        static func gap() -> Entry {
            let b = CapturedBubble(
                side: .system,
                senderLabel: nil,
                text: "（此处滚动较快，可能省略了部分消息）",
                timeLabel: nil,
                isGreen: false,
                isTopClipped: false,
                isBottomClipped: false
            )
            var e = Entry(bubble: b)
            e.isGapMarker = true
            return e
        }
    }

    public private(set) var sessionTitle: String = ""
    public private(set) var isGroup: Bool = false
    public private(set) var gapCount: Int = 0
    public private(set) var frameCount: Int = 0

    private var entries: [Entry] = []
    private var defaultGapDirection: ScrollDirection = .up

    public init() {}

    public func reset() {
        sessionTitle = ""
        isGroup = false
        gapCount = 0
        frameCount = 0
        entries.removeAll()
        defaultGapDirection = .up
    }

    public var messageCount: Int {
        entries.filter { !$0.isGapMarker }.count
    }

    @discardableResult
    public func ingestFrame(
        title: String,
        isGroup: Bool,
        bubbles: [CapturedBubble],
        preferredGapDirection: ScrollDirection = .up
    ) -> FrameMergeReport {
        if sessionTitle.isEmpty && !title.isEmpty {
            sessionTitle = title
            self.isGroup = isGroup
        } else if isGroup {
            self.isGroup = true
        }
        if preferredGapDirection == .up || preferredGapDirection == .down {
            defaultGapDirection = preferredGapDirection
        }

        let filtered = bubbles.filter {
            let trimmed = $0.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && !TextSanitizer.isSystemOrStickerNoise(trimmed)
        }.map(Entry.init)

        guard !filtered.isEmpty else {
            return FrameMergeReport(
                direction: .unchanged,
                addedCount: 0,
                upgradedCount: 0,
                totalMessages: messageCount,
                gapCount: gapCount
            )
        }
        frameCount += 1

        if entries.isEmpty {
            entries = filtered
            return FrameMergeReport(
                direction: .initial,
                addedCount: filtered.count,
                upgradedCount: 0,
                totalMessages: messageCount,
                gapCount: gapCount
            )
        }

        // 1. Check whether the entire frame matches a contiguous slice already in `entries` (stationary/jitter).
        if let interiorIdx = findContainedIndex(frame: filtered) {
            let (upgraded, discarded) = upgradeSlice(entriesStart: interiorIdx, frame: filtered, frameStart: 0, count: filtered.count)
            return FrameMergeReport(
                direction: .unchanged,
                addedCount: 0,
                upgradedCount: upgraded,
                totalMessages: messageCount,
                gapCount: gapCount,
                discardedMediaPaths: finalizeDiscardedMediaPaths(discarded)
            )
        }

        // 2. Evaluate upward-scroll overlap: suffix of `filtered` aligns with prefix of `entries`.
        let upOverlap = bestSuffixPrefixOverlap(frame: filtered, timeline: entries)
        // 3. Evaluate downward-scroll overlap: prefix of `filtered` aligns with suffix of `entries`.
        let downOverlap = bestPrefixSuffixOverlap(frame: filtered, timeline: entries)

        // Choose stronger overlap by anchor quality `(strongAnchors, matchedChars, count)` so genuinely
        // unique longer messages beat coincidental repeated short tokens (e.g. ["收到", "收到"]);
        // exact ties break toward preferred/recent scroll direction.
        if upOverlap > 0 || downOverlap > 0 {
            let upScore = overlapQuality(
                frame: filtered, frameStart: filtered.count - upOverlap,
                timeline: entries, timelineStart: 0,
                count: upOverlap
            )
            let downScore = overlapQuality(
                frame: filtered, frameStart: 0,
                timeline: entries, timelineStart: entries.count - downOverlap,
                count: downOverlap
            )
            let chooseUp: Bool
            if upScore != downScore {
                chooseUp = upScore > downScore
            } else {
                chooseUp = (defaultGapDirection != .down)
            }

            if chooseUp {
                let k = upOverlap
                let (upgraded, discarded) = upgradeSlice(entriesStart: 0, frame: filtered, frameStart: filtered.count - k, count: k)
                let newPrefix = Array(filtered.prefix(filtered.count - k))
                if !newPrefix.isEmpty {
                    entries.insert(contentsOf: newPrefix, at: 0)
                }
                defaultGapDirection = .up
                return FrameMergeReport(
                    direction: newPrefix.isEmpty ? .unchanged : .up,
                    addedCount: newPrefix.count,
                    upgradedCount: upgraded,
                    totalMessages: messageCount,
                    gapCount: gapCount,
                    discardedMediaPaths: finalizeDiscardedMediaPaths(discarded)
                )
            } else {
                let k = downOverlap
                let (upgraded, discarded) = upgradeSlice(entriesStart: entries.count - k, frame: filtered, frameStart: 0, count: k)
                let newSuffix = Array(filtered.dropFirst(k))
                if !newSuffix.isEmpty {
                    entries.append(contentsOf: newSuffix)
                }
                defaultGapDirection = .down
                return FrameMergeReport(
                    direction: newSuffix.isEmpty ? .unchanged : .down,
                    addedCount: newSuffix.count,
                    upgradedCount: upgraded,
                    totalMessages: messageCount,
                    gapCount: gapCount,
                    discardedMediaPaths: finalizeDiscardedMediaPaths(discarded)
                )
            }
        }

        // 4. Clipped-edge fallback alignment: tolerate 1 clipped sliver at a boundary when >= 2 interior bubbles match,
        // or 1 strong single anchor when trimming a single trailing/leading clipped boundary bubble from the new frame.
        let clippedUp = findClippedUpwardAnchor(frame: filtered)
        let clippedDown = findClippedDownwardAnchor(frame: filtered)
        let chooseClippedUp: Bool = {
            switch (clippedUp, clippedDown) {
            case let (.some(u), .some(d)):
                if u.matchCount != d.matchCount { return u.matchCount > d.matchCount }
                return defaultGapDirection != .down
            case (.some, .none):
                return true
            default:
                return false
            }
        }()

        if chooseClippedUp, let clippedUp {
            let (upgraded, sliceDiscarded) = upgradeSlice(
                entriesStart: clippedUp.timelineStart,
                frame: filtered,
                frameStart: clippedUp.frameStart,
                count: clippedUp.matchCount
            )
            var discarded = sliceDiscarded
            let trimmedFrameStart = clippedUp.frameStart + clippedUp.matchCount
            if trimmedFrameStart < filtered.count {
                discarded.append(contentsOf: imageMediaPaths(in: filtered[trimmedFrameStart..<filtered.count]))
            }
            let replaceCount = clippedUp.timelineStart // 1 clipped sliver at head of timeline (or 0)
            let replacementPrefix = Array(filtered.prefix(clippedUp.frameStart))
            // Only replace a top-clipped head sliver when the new frame actually provides replacement prefix entries;
            // NEVER silently delete `entries[0]` when `replacementPrefix` is empty!
            if replaceCount == 0 || !replacementPrefix.isEmpty {
                if replaceCount > 0 {
                    discarded.append(contentsOf: imageMediaPaths(in: entries[0..<replaceCount]))
                }
                entries.replaceSubrange(0..<replaceCount, with: replacementPrefix)
                defaultGapDirection = .up
                return FrameMergeReport(
                    direction: (replacementPrefix.isEmpty && replaceCount == 0) ? .unchanged : .up,
                    addedCount: max(0, replacementPrefix.count - replaceCount),
                    upgradedCount: upgraded + replaceCount,
                    totalMessages: messageCount,
                    gapCount: gapCount,
                    discardedMediaPaths: finalizeDiscardedMediaPaths(discarded)
                )
            }
            return FrameMergeReport(
                direction: .unchanged,
                addedCount: 0,
                upgradedCount: upgraded,
                totalMessages: messageCount,
                gapCount: gapCount,
                discardedMediaPaths: finalizeDiscardedMediaPaths(discarded)
            )
        }
        if let clippedDown {
            let (upgraded, sliceDiscarded) = upgradeSlice(
                entriesStart: clippedDown.timelineStart,
                frame: filtered,
                frameStart: clippedDown.frameStart,
                count: clippedDown.matchCount
            )
            var discarded = sliceDiscarded
            if clippedDown.frameStart > 0 {
                discarded.append(contentsOf: imageMediaPaths(in: filtered[0..<clippedDown.frameStart]))
            }
            let suffixStartInTimeline = clippedDown.timelineStart + clippedDown.matchCount
            let replacedTailCount = entries.count - suffixStartInTimeline
            let replacementSuffix = Array(filtered.dropFirst(clippedDown.frameStart + clippedDown.matchCount))
            if replacedTailCount == 0 || !replacementSuffix.isEmpty {
                if replacedTailCount > 0 {
                    discarded.append(contentsOf: imageMediaPaths(in: entries[suffixStartInTimeline..<entries.count]))
                }
                entries.replaceSubrange(suffixStartInTimeline..<entries.count, with: replacementSuffix)
                defaultGapDirection = .down
                return FrameMergeReport(
                    direction: (replacementSuffix.isEmpty && replacedTailCount == 0) ? .unchanged : .down,
                    addedCount: max(0, replacementSuffix.count - replacedTailCount),
                    upgradedCount: upgraded + replacedTailCount,
                    totalMessages: messageCount,
                    gapCount: gapCount,
                    discardedMediaPaths: finalizeDiscardedMediaPaths(discarded)
                )
            }
            return FrameMergeReport(
                direction: .unchanged,
                addedCount: 0,
                upgradedCount: upgraded,
                totalMessages: messageCount,
                gapCount: gapCount,
                discardedMediaPaths: finalizeDiscardedMediaPaths(discarded)
            )
        }

        // 4b. Post-gap active-segment upward stitch: if `entries` already ends with a discontinuous segment
        // after a gap marker (e.g. `[M1, M2, GAP, M20, M21]`) and the user scrolls UP from the bottom segment,
        // align against that trailing segment instead of prepending a second gap before `M1`!
        if let lastGapIdx = entries.lastIndex(where: \.isGapMarker), lastGapIdx + 1 < entries.count {
            let segStart = lastGapIdx + 1
            let tailSegment = Array(entries[segStart...])
            let segUp = bestSuffixPrefixOverlap(frame: filtered, timeline: tailSegment)
            if segUp > 0 {
                let (upgraded, discarded) = upgradeSlice(entriesStart: segStart, frame: filtered, frameStart: filtered.count - segUp, count: segUp)
                let newPrefix = Array(filtered.prefix(filtered.count - segUp))
                if !newPrefix.isEmpty {
                    entries.insert(contentsOf: newPrefix, at: segStart)
                }
                defaultGapDirection = .up
                return FrameMergeReport(
                    direction: newPrefix.isEmpty ? .unchanged : .up,
                    addedCount: newPrefix.count,
                    upgradedCount: upgraded,
                    totalMessages: messageCount,
                    gapCount: gapCount,
                    discardedMediaPaths: finalizeDiscardedMediaPaths(discarded)
                )
            }
        }

        // 5. Check partial interior overlap (e.g., frame covers entire current timeline plus extensions on one/both sides).
        if let partial = findPartialBoundaryAnchor(frame: filtered) {
            let originalEntriesCount = entries.count
            let (upgraded, discarded) = upgradeSlice(entriesStart: partial.timelineIdx, frame: filtered, frameStart: partial.frameIdx, count: partial.count)
            var added = 0
            var dir: ScrollDirection = .unchanged
            if partial.frameIdx > 0 && partial.timelineIdx == 0 {
                let newPrefix = Array(filtered.prefix(partial.frameIdx))
                entries.insert(contentsOf: newPrefix, at: 0)
                added += newPrefix.count
                dir = .up
            }
            let frameAfter = partial.frameIdx + partial.count
            let timelineAfter = partial.timelineIdx + partial.count
            if frameAfter < filtered.count && timelineAfter == originalEntriesCount {
                let newSuffix = Array(filtered.dropFirst(frameAfter))
                entries.append(contentsOf: newSuffix)
                added += newSuffix.count
                dir = added > 0 && dir == .unchanged ? .down : dir
            }
            let finalDiscarded = finalizeDiscardedMediaPaths(discarded)
            if added > 0 || upgraded > 0 || !finalDiscarded.isEmpty {
                return FrameMergeReport(
                    direction: dir,
                    addedCount: added,
                    upgradedCount: upgraded,
                    totalMessages: messageCount,
                    gapCount: gapCount,
                    discardedMediaPaths: finalDiscarded
                )
            }
        }

        // 5. No overlap found -> discontinuous scroll jump. Insert explicit gap marker.
        gapCount += 1
        if defaultGapDirection == .down {
            if entries.last?.isGapMarker != true {
                entries.append(.gap())
            }
            entries.append(contentsOf: filtered)
            return FrameMergeReport(
                direction: .gapDown,
                addedCount: filtered.count,
                upgradedCount: 0,
                totalMessages: messageCount,
                gapCount: gapCount
            )
        } else {
            if entries.first?.isGapMarker != true {
                entries.insert(.gap(), at: 0)
            }
            entries.insert(contentsOf: filtered, at: 0)
            return FrameMergeReport(
                direction: .gapUp,
                addedCount: filtered.count,
                upgradedCount: 0,
                totalMessages: messageCount,
                gapCount: gapCount
            )
        }
    }

    public func buildDraft(source: ChatSource, fallbackTitle: String = "微信会话") -> ChatSessionDraft {
        let finalTitle = sessionTitle.isEmpty ? fallbackTitle : sessionTitle
        var activeTimeLabel: String? = nil
        var messages: [ChatMessage] = []
        var occMap: [String: Int] = [:]

        for entry in entries {
            if entry.isGapMarker {
                // Never bleed an old pre-gap timestamp onto unstamped messages after a discontinuous gap!
                activeTimeLabel = nil
                messages.append(
                    ChatMessage(
                        id: "gap_\(messages.count)",
                        sender: "系统",
                        side: .system,
                        text: entry.bubble.text,
                        timeLabel: nil,
                        isGapMarker: true
                    )
                )
                continue
            }
            if let label = entry.bubble.timeLabel, !label.isEmpty {
                activeTimeLabel = label
            }
            let b = entry.bubble
            let sender: String
            switch b.side {
            case .selfUser:
                sender = "我"
            case .peer:
                if let label = b.senderLabel, !label.isEmpty {
                    sender = label
                } else if isGroup {
                    sender = "群成员"
                } else if Self.genericFallbackSessionTitles.contains(TextSanitizer.singleLine(finalTitle)) {
                    sender = "对方"
                } else {
                    sender = finalTitle
                }
            case .system:
                sender = "系统"
            }
            let dedupKey = "\(b.side.rawValue)|\(sender.lowercased())|\(entry.norm)"
            let occ = occMap[dedupKey, default: 0]
            occMap[dedupKey] = occ + 1
            let stableID = "ocr_" + TextSanitizer.sha256Prefix("\(finalTitle)|\(dedupKey)|#\(occ)", length: 16)
            messages.append(
                ChatMessage(
                    id: stableID,
                    sender: sender,
                    side: b.side,
                    text: b.text,
                    timestampMs: nil,
                    timeLabel: b.timeLabel ?? activeTimeLabel,
                    quoteText: nil,
                    sharedURL: b.sharedURL ?? TextSanitizer.extractFirstURL(from: b.text),
                    isGapMarker: false
                )
            )
        }

        return ChatSessionDraft(
            title: finalTitle,
            isGroup: isGroup,
            source: source,
            messages: messages,
            exportedAt: Date(),
            gapCount: gapCount
        )
    }

    // MARK: - Overlap & Anchor Matching

    private struct OverlapScore: Comparable {
        let strongAnchors: Int
        let matchedChars: Int
        let count: Int

        static func < (lhs: OverlapScore, rhs: OverlapScore) -> Bool {
            if lhs.strongAnchors != rhs.strongAnchors { return lhs.strongAnchors < rhs.strongAnchors }
            if lhs.matchedChars != rhs.matchedChars { return lhs.matchedChars < rhs.matchedChars }
            return lhs.count < rhs.count
        }
    }

    private func overlapQuality(
        frame: [Entry],
        frameStart: Int,
        timeline: [Entry],
        timelineStart: Int,
        count: Int
    ) -> OverlapScore {
        guard count > 0 else { return OverlapScore(strongAnchors: 0, matchedChars: 0, count: 0) }
        var strong = 0
        var chars = 0
        for i in 0..<count {
            let f = frame[frameStart + i]
            let t = timeline[timelineStart + i]
            // Relaxed clipped-image pairs rely on an accompanying strict neighbor and must not
            // inflate strong-anchor/character scores over genuine strict overlaps.
            if !entriesMatch(f, t) && isRelaxedClippedImagePair(f, t) {
                continue
            }
            let len = min(f.norm.count, t.norm.count)
            chars += len
            if len >= 6 { strong += 1 }
        }
        return OverlapScore(strongAnchors: strong, matchedChars: chars, count: count)
    }

    private func isRelaxedClippedImagePair(_ a: Entry, _ b: Entry) -> Bool {
        guard !a.isGapMarker && !b.isGapMarker else { return false }
        guard a.bubble.kind == .image && b.bubble.kind == .image else { return false }
        guard a.bubble.side == b.bubble.side else { return false }
        return a.bubble.isTopClipped || a.bubble.isBottomClipped || b.bubble.isTopClipped || b.bubble.isBottomClipped
    }

    private func overlapSliceMatches(
        frame: [Entry],
        frameStart: Int,
        timeline: [Entry],
        timelineStart: Int,
        count k: Int
    ) -> Bool {
        if k == 1 {
            return isStrongSingleAnchor(frame[frameStart], timeline[timelineStart], frameCount: frame.count)
        }
        var hasRelaxed = false
        var strictCount = 0
        var hasStrongStrict = false
        for i in 0..<k {
            let f = frame[frameStart + i]
            let t = timeline[timelineStart + i]
            if entriesMatch(f, t) {
                strictCount += 1
                if !hasStrongStrict {
                    if isStrongSingleAnchor(f, t, frameCount: max(3, frame.count))
                        || min(f.norm.count, t.norm.count) >= 6
                    {
                        hasStrongStrict = true
                    }
                }
            } else if isRelaxedClippedImagePair(f, t) {
                hasRelaxed = true
            } else {
                return false
            }
        }
        if hasRelaxed {
            return strictCount >= 2 || hasStrongStrict
        }
        return true
    }

    private func findContainedIndex(frame: [Entry]) -> Int? {
        guard frame.count <= entries.count else { return nil }
        let limit = entries.count - frame.count
        for start in 0...limit {
            var allMatch = true
            for offset in 0..<frame.count {
                if !entriesMatch(entries[start + offset], frame[offset]) {
                    allMatch = false
                    break
                }
            }
            if allMatch { return start }
        }
        return nil
    }

    /// Upward scroll: suffix of `frame` matches prefix of `timeline`.
    private func bestSuffixPrefixOverlap(frame: [Entry], timeline: [Entry]) -> Int {
        let maxK = min(frame.count, timeline.count)
        guard maxK > 0 else { return 0 }
        for k in stride(from: maxK, through: 1, by: -1) {
            if overlapSliceMatches(
                frame: frame,
                frameStart: frame.count - k,
                timeline: timeline,
                timelineStart: 0,
                count: k
            ) {
                return k
            }
        }
        return 0
    }

    /// Downward scroll: prefix of `frame` matches suffix of `timeline`.
    private func bestPrefixSuffixOverlap(frame: [Entry], timeline: [Entry]) -> Int {
        let maxK = min(frame.count, timeline.count)
        guard maxK > 0 else { return 0 }
        for k in stride(from: maxK, through: 1, by: -1) {
            if overlapSliceMatches(
                frame: frame,
                frameStart: 0,
                timeline: timeline,
                timelineStart: timeline.count - k,
                count: k
            ) {
                return k
            }
        }
        return 0
    }

    private func findClippedUpwardAnchor(frame: [Entry]) -> (timelineStart: Int, frameStart: Int, matchCount: Int)? {
        guard !entries.isEmpty, frame.count >= 2 else { return nil }
        let hasTimelineTopClip = entries[0].bubble.isTopClipped
        let hasFrameBottomClip = frame.last?.bubble.isBottomClipped == true
        guard hasTimelineTopClip || hasFrameBottomClip else { return nil }

        func matchAtLeastTwo(timelineSkip: Int, frameEndTrim: Int) -> (Int, Int, Int)? {
            let usableTimeline = entries.count - timelineSkip
            let usableFrame = frame.count - frameEndTrim
            let maxK = min(usableTimeline, usableFrame)
            guard maxK >= 2 else { return nil }
            for k in stride(from: maxK, through: 2, by: -1) {
                let fStart = usableFrame - k
                if overlapSliceMatches(
                    frame: frame,
                    frameStart: fStart,
                    timeline: entries,
                    timelineStart: timelineSkip,
                    count: k
                ) {
                    return (timelineSkip, fStart, k)
                }
            }
            return nil
        }

        if hasFrameBottomClip, let match = matchAtLeastTwo(timelineSkip: 0, frameEndTrim: 1) {
            return match
        }
        if hasTimelineTopClip && hasFrameBottomClip, let match = matchAtLeastTwo(timelineSkip: 1, frameEndTrim: 1) {
            return match
        }
        if hasTimelineTopClip, let match = matchAtLeastTwo(timelineSkip: 1, frameEndTrim: 0) {
            return match
        }

        // Allow k == 1 ONLY when trimming a single trailing bottom-clipped boundary bubble (`frameEndTrim == 1`,
        // `timelineSkip == 0`) whose preceding bubble strongly anchors against `entries[0]`.
        if hasFrameBottomClip {
            let usableFrame = frame.count - 1
            if usableFrame >= 1,
               isStrongSingleAnchor(frame[usableFrame - 1], entries[0], frameCount: max(3, frame.count))
            {
                return (0, usableFrame - 1, 1)
            }
        }
        return nil
    }

    private func findClippedDownwardAnchor(frame: [Entry]) -> (timelineStart: Int, frameStart: Int, matchCount: Int)? {
        guard !entries.isEmpty, frame.count >= 2 else { return nil }
        let hasTimelineBottomClip = entries[entries.count - 1].bubble.isBottomClipped
        let hasFrameTopClip = frame[0].bubble.isTopClipped
        guard hasTimelineBottomClip || hasFrameTopClip else { return nil }

        func matchAtLeastTwo(timelineEndTrim: Int, frameStartSkip: Int) -> (Int, Int, Int)? {
            let usableTimeline = entries.count - timelineEndTrim
            let usableFrame = frame.count - frameStartSkip
            let maxK = min(usableTimeline, usableFrame)
            guard maxK >= 2 else { return nil }
            for k in stride(from: maxK, through: 2, by: -1) {
                let tStart = usableTimeline - k
                if overlapSliceMatches(
                    frame: frame,
                    frameStart: frameStartSkip,
                    timeline: entries,
                    timelineStart: tStart,
                    count: k
                ) {
                    return (tStart, frameStartSkip, k)
                }
            }
            return nil
        }

        if hasFrameTopClip, let match = matchAtLeastTwo(timelineEndTrim: 0, frameStartSkip: 1) {
            return match
        }
        if hasTimelineBottomClip && hasFrameTopClip, let match = matchAtLeastTwo(timelineEndTrim: 1, frameStartSkip: 1) {
            return match
        }
        if hasTimelineBottomClip, let match = matchAtLeastTwo(timelineEndTrim: 1, frameStartSkip: 0) {
            return match
        }

        // Symmetric k == 1 anchor ONLY when trimming a single leading top-clipped boundary bubble
        // (`frameStartSkip == 1`, `timelineEndTrim == 0`) and `frame[1]` strongly anchors against `entries.last!`.
        if hasFrameTopClip {
            let usableFrame = frame.count - 1
            if usableFrame >= 1,
               let lastEntry = entries.last,
               isStrongSingleAnchor(frame[1], lastEntry, frameCount: max(3, frame.count))
            {
                return (entries.count - 1, 1, 1)
            }
        }
        return nil
    }

    private func findPartialBoundaryAnchor(frame: [Entry]) -> (timelineIdx: Int, frameIdx: Int, count: Int)? {
        // Handle case where a frame covers the entire current timeline plus extensions on one/both sides.
        guard entries.count <= frame.count else { return nil }
        let limit = frame.count - entries.count
        for fStart in 0...limit {
            var ok = true
            for offset in 0..<entries.count {
                if !entriesMatch(entries[offset], frame[fStart + offset]) {
                    ok = false
                    break
                }
            }
            if ok {
                return (0, fStart, entries.count)
            }
        }
        return nil
    }

    private func isStrongSingleAnchor(_ a: Entry, _ b: Entry, frameCount: Int) -> Bool {
        guard entriesMatch(a, b) else { return false }
        if a.bubble.kind == .image && b.bubble.kind == .image {
            if let pa = a.bubble.mediaPath, let pb = b.bubble.mediaPath, !pa.isEmpty, pa == pb {
                return true
            }
            if let ha = a.bubble.mediaHash, let hb = b.bubble.mediaHash, PerceptualHash.matches(ha, hb) {
                return true
            }
            return false
        }
        if frameCount <= 2 { return true }
        let minLen = min(a.norm.count, b.norm.count)
        let maxLen = max(a.norm.count, b.norm.count)
        if minLen >= 8 { return true }
        // Clipped edge bubble whose visible fragment is at least 5 chars and matches a longer full bubble
        if (a.bubble.isTopClipped || a.bubble.isBottomClipped || b.bubble.isTopClipped || b.bubble.isBottomClipped),
           minLen >= 5, maxLen >= 8 {
            return true
        }
        return false
    }

    private func baseNormWithoutSharedURL(_ entry: Entry) -> String {
        guard let url = entry.bubble.sharedURL, !url.isEmpty else { return entry.norm }
        let stripped = entry.bubble.text.replacingOccurrences(of: url, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let norm = TextSanitizer.normalizeForDedup(stripped)
        return norm.isEmpty ? entry.norm : norm
    }

    private func entriesMatch(_ a: Entry, _ b: Entry) -> Bool {
        if a.isGapMarker || b.isGapMarker { return false }
        if a.bubble.side != b.bubble.side { return false }

        // Never merge two messages from distinct known group members (only allow upgrading generic placeholders).
        if a.bubble.side == .peer {
            let genericSenders: Set<String> = ["群成员", "对方", "未知", ""]
            let sa = (a.bubble.senderLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let sb = (b.bubble.senderLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !genericSenders.contains(sa), !genericSenders.contains(sb),
               sa.caseInsensitiveCompare(sb) != .orderedSame
            {
                return false
            }
        }

        // Never merge two link cards whose known shared URLs explicitly disagree.
        if let ua = a.bubble.sharedURL?.trimmingCharacters(in: .whitespacesAndNewlines), !ua.isEmpty,
           let ub = b.bubble.sharedURL?.trimmingCharacters(in: .whitespacesAndNewlines), !ub.isEmpty,
           ua != ub
        {
            return false
        }

        // Strict perceptual / path matching for image bubbles: NEVER fuzzy-match two distinct
        // image attachment paths via Dice bigram similarity (they share the same `@~/.../attachments/` prefix!).
        if a.bubble.kind == .image || b.bubble.kind == .image {
            guard a.bubble.kind == .image && b.bubble.kind == .image else { return false }
            if let pa = a.bubble.mediaPath, let pb = b.bubble.mediaPath, !pa.isEmpty, pa == pb {
                return true
            }
            if let ha = a.bubble.mediaHash, let hb = b.bubble.mediaHash, PerceptualHash.matches(ha, hb) {
                return true
            }
            return a.norm == b.norm
        }

        if a.norm == b.norm { return true }

        // Link card whose URL was enriched in one frame matches the unenriched card in an adjacent scroll frame.
        if a.bubble.sharedURL != nil || b.bubble.sharedURL != nil {
            let na = baseNormWithoutSharedURL(a)
            let nb = baseNormWithoutSharedURL(b)
            if na == nb { return true }
            if min(na.count, nb.count) >= 10 && diceBigramSimilarity(na, nb) >= 0.84 {
                return true
            }
        }

        // Edge-clipped bubble match (top-clipped keeps tail; bottom-clipped keeps head)
        let shorter = a.norm.count <= b.norm.count ? a : b
        let longer = a.norm.count <= b.norm.count ? b : a
        if shorter.norm.count >= 4 {
            if shorter.bubble.isTopClipped && longer.norm.hasSuffix(shorter.norm) {
                return true
            }
            if shorter.bubble.isBottomClipped && longer.norm.hasPrefix(shorter.norm) {
                return true
            }
            if (shorter.bubble.isTopClipped || shorter.bubble.isBottomClipped) && longer.norm.contains(shorter.norm) {
                return true
            }
        }

        // Tolerate tiny Vision OCR 1-2 character jitter on longer bubbles (>= 10 normalized chars)
        if min(a.norm.count, b.norm.count) >= 10 {
            let sim = diceBigramSimilarity(a.norm, b.norm)
            if sim >= 0.86 {
                return true
            }
        }

        // Sliding-window line overlap for >1-viewport-tall bubbles split across consecutive scroll frames
        if slidingLineOverlap(upper: a, lower: b) != nil || slidingLineOverlap(upper: b, lower: a) != nil {
            return true
        }
        return false
    }

    /// Detects a sliding-window line-level overlap when a single tall bubble (> 1 viewport) is scrolled
    /// partially across two frames: suffix of `upper` matches prefix of `lower`.
    private func slidingLineOverlap(upper: Entry, lower: Entry) -> Int? {
        guard !upper.isGapMarker && !lower.isGapMarker else { return nil }
        guard upper.bubble.side == lower.bubble.side else { return nil }
        // Physically, for two scrolled slices of one >1-viewport bubble to extend past each other,
        // `upper` must be missing lines below AND `lower` must be missing lines above.
        guard upper.bubble.isBottomClipped && lower.bubble.isTopClipped else { return nil }

        let uLines = upper.bubble.text.split(separator: "\n").map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let lLines = lower.bubble.text.split(separator: "\n").map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !uLines.isEmpty, !lLines.isEmpty, max(uLines.count, lLines.count) >= 2 else { return nil }

        let uNorms = uLines.map(TextSanitizer.normalizeForDedup)
        let lNorms = lLines.map(TextSanitizer.normalizeForDedup)

        func digitsOnly(_ s: String) -> String {
            String(s.unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) })
        }

        func linesMatch(_ a: String, _ b: String) -> Bool {
            guard !a.isEmpty && !b.isEmpty else { return false }
            if a == b { return true }
            // Never fuzzy-match two lines whose digits differ (e.g. numbered items "第4行" vs "第7行" or timestamps).
            if min(a.count, b.count) >= 10 && digitsOnly(a) == digitsOnly(b) {
                return diceBigramSimilarity(a, b) >= 0.86
            }
            return false
        }

        let maxK = min(uLines.count, lLines.count)
        for k in stride(from: maxK, through: 1, by: -1) {
            var ok = true
            var matchedChars = 0
            for i in 0..<k {
                let ua = uNorms[uLines.count - k + i]
                let lb = lNorms[i]
                if !linesMatch(ua, lb) {
                    ok = false
                    break
                }
                matchedChars += min(ua.count, lb.count)
            }
            if ok {
                if (k >= 2 && matchedChars >= 14) || (k == 1 && matchedChars >= 20) {
                    return k
                }
            }
        }
        return nil
    }

    private func imageMediaPaths(in slice: ArraySlice<Entry>) -> [String] {
        slice.compactMap { entry in
            guard entry.bubble.kind == .image,
                  let path = entry.bubble.mediaPath,
                  !path.isEmpty
            else { return nil }
            return path
        }
    }

    private func finalizeDiscardedMediaPaths(_ rawPaths: [String]) -> [String] {
        guard !rawPaths.isEmpty else { return [] }
        let activePaths = Set(entries.compactMap { entry -> String? in
            guard entry.bubble.kind == .image,
                  let path = entry.bubble.mediaPath,
                  !path.isEmpty
            else { return nil }
            return path
        })
        var seen: Set<String> = []
        var result: [String] = []
        for path in rawPaths where !path.isEmpty && !activePaths.contains(path) {
            if seen.insert(path).inserted {
                result.append(path)
            }
        }
        return result
    }

    private func upgradeSlice(
        entriesStart: Int,
        frame: [Entry],
        frameStart: Int,
        count: Int
    ) -> (upgraded: Int, discardedMediaPaths: [String]) {
        var upgraded = 0
        var discardedMediaPaths: [String] = []
        for i in 0..<count {
            let eIdx = entriesStart + i
            let candidate = frame[frameStart + i]
            let existing = entries[eIdx]
            let existingClipped = existing.bubble.isTopClipped || existing.bubble.isBottomClipped
            let candidateClipped = candidate.bubble.isTopClipped || candidate.bubble.isBottomClipped

            var merged = existing
            var changed = false

            // Image bubbles: prefer Plan B full-resolution original over Plan A screen crop,
            // and unclipped crop over clipped edge crop.
            if existing.bubble.kind == .image && candidate.bubble.kind == .image {
                let existingHasPath = !(existing.bubble.mediaPath ?? "").isEmpty
                let candidateHasPath = !(candidate.bubble.mediaPath ?? "").isEmpty
                let candidateBeatsExisting = (candidate.bubble.isOriginalMedia && !existing.bubble.isOriginalMedia)
                    || (existing.bubble.isOriginalMedia == candidate.bubble.isOriginalMedia && existingClipped && !candidateClipped)
                    || (existing.bubble.isOriginalMedia == candidate.bubble.isOriginalMedia
                        && existingClipped == candidateClipped
                        && !existingHasPath
                        && candidateHasPath)
                if candidateBeatsExisting {
                    let oldPath = existing.bubble.mediaPath
                    let newPath = candidate.bubble.mediaPath ?? existing.bubble.mediaPath
                    merged.bubble.text = candidate.bubble.text
                    merged.bubble.mediaPath = newPath
                    merged.bubble.mediaHash = candidate.bubble.mediaHash ?? existing.bubble.mediaHash
                    merged.bubble.isOriginalMedia = candidate.bubble.isOriginalMedia
                    merged.bubble.isTopClipped = candidate.bubble.isTopClipped
                    merged.bubble.isBottomClipped = candidate.bubble.isBottomClipped
                    merged.norm = candidate.norm
                    changed = true
                    if let oldPath, !oldPath.isEmpty, oldPath != newPath {
                        discardedMediaPaths.append(oldPath)
                    }
                } else {
                    if merged.bubble.mediaHash == nil,
                       (!candidateClipped || existingClipped),
                       let h = candidate.bubble.mediaHash
                    {
                        merged.bubble.mediaHash = h
                        changed = true
                    }
                    if let candPath = candidate.bubble.mediaPath,
                       !candPath.isEmpty,
                       candPath != merged.bubble.mediaPath
                    {
                        discardedMediaPaths.append(candPath)
                    }
                }
            } else if existingClipped && !candidateClipped && candidate.norm.count >= existing.norm.count {
                merged.bubble.text = candidate.bubble.text
                merged.bubble.isTopClipped = candidate.bubble.isTopClipped
                merged.bubble.isBottomClipped = candidate.bubble.isBottomClipped
                merged.norm = candidate.norm
                changed = true
            } else if existingClipped && candidateClipped && !existing.norm.contains(candidate.norm) {
                let kPrepend = slidingLineOverlap(upper: candidate, lower: existing)
                let kAppend = slidingLineOverlap(upper: existing, lower: candidate)
                let pickPrepend: Bool = {
                    switch (kPrepend, kAppend) {
                    case let (.some(p), .some(a)): return p >= a
                    case (.some, .none): return true
                    default: return false
                    }
                }()
                if pickPrepend, let k = kPrepend {
                    let uLines = candidate.bubble.text.split(separator: "\n").map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                    let lLines = existing.bubble.text.split(separator: "\n").map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                    if k < uLines.count {
                        let stitched = (Array(uLines.dropLast(k)) + lLines).joined(separator: "\n")
                        merged.bubble.text = stitched
                        merged.bubble.isTopClipped = candidate.bubble.isTopClipped
                        merged.norm = TextSanitizer.normalizeForDedup(stitched)
                        changed = true
                    }
                } else if let k = kAppend {
                    let uLines = existing.bubble.text.split(separator: "\n").map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                    let lLines = candidate.bubble.text.split(separator: "\n").map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                    if k < lLines.count {
                        let stitched = (uLines + Array(lLines.dropFirst(k))).joined(separator: "\n")
                        merged.bubble.text = stitched
                        merged.bubble.isBottomClipped = candidate.bubble.isBottomClipped
                        merged.norm = TextSanitizer.normalizeForDedup(stitched)
                        changed = true
                    }
                }
            }

            if !changed && existing.bubble.kind != .image {
                let samePerEndClipping = existing.bubble.isTopClipped == candidate.bubble.isTopClipped
                    && existing.bubble.isBottomClipped == candidate.bubble.isBottomClipped
                if samePerEndClipping && candidate.bubble.text.count > existing.bubble.text.count + 1 {
                    merged.bubble.text = candidate.bubble.text
                    merged.bubble.isTopClipped = candidate.bubble.isTopClipped
                    merged.bubble.isBottomClipped = candidate.bubble.isBottomClipped
                    merged.norm = candidate.norm
                    changed = true
                } else if existingClipped
                    && candidate.norm.count > existing.norm.count
                    && candidate.norm.contains(existing.norm)
                {
                    // Strict superset upgrade: only drop clip flags that either slice has proven unclipped.
                    merged.bubble.text = candidate.bubble.text
                    merged.bubble.isTopClipped = existing.bubble.isTopClipped && candidate.bubble.isTopClipped
                    merged.bubble.isBottomClipped = existing.bubble.isBottomClipped && candidate.bubble.isBottomClipped
                    merged.norm = candidate.norm
                    changed = true
                }
            }
            if merged.bubble.sharedURL == nil, let url = candidate.bubble.sharedURL, !url.isEmpty {
                merged.bubble.sharedURL = url
                if !merged.bubble.text.contains(url) {
                    merged.bubble.text = merged.bubble.text.trimmingCharacters(in: .whitespacesAndNewlines) + "\n" + url
                    merged.norm = TextSanitizer.normalizeForDedup(merged.bubble.text)
                }
                changed = true
            }
            if merged.bubble.senderLabel == nil, let label = candidate.bubble.senderLabel {
                merged.bubble.senderLabel = label
                changed = true
            }
            if merged.bubble.timeLabel == nil, let time = candidate.bubble.timeLabel {
                merged.bubble.timeLabel = time
                changed = true
            }
            if changed {
                entries[eIdx] = merged
                upgraded += 1
            }
        }
        return (upgraded, discardedMediaPaths)
    }

    private func diceBigramSimilarity(_ a: String, _ b: String) -> Double {
        let ca = Array(a)
        let cb = Array(b)
        guard ca.count >= 2 && cb.count >= 2 else { return a == b ? 1.0 : 0.0 }
        var bagA: [String: Int] = [:]
        for i in 0..<(ca.count - 1) {
            let gram = String([ca[i], ca[i + 1]])
            bagA[gram, default: 0] += 1
        }
        var overlap = 0
        for i in 0..<(cb.count - 1) {
            let gram = String([cb[i], cb[i + 1]])
            if let rem = bagA[gram], rem > 0 {
                overlap += 1
                bagA[gram] = rem - 1
            }
        }
        return (2.0 * Double(overlap)) / Double((ca.count - 1) + (cb.count - 1))
    }
}
