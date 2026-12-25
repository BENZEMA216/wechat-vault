import Foundation

public struct ChatSearchHit: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var chatTitle: String
    public var origin: DataSourceOrigin
    public var fileURL: URL?
    public var sessionKey: String?
    public var match: ChatMessage
    public var contextBefore: [ChatMessage]
    public var contextAfter: [ChatMessage]

    public init(
        id: String? = nil,
        chatTitle: String,
        origin: DataSourceOrigin,
        fileURL: URL? = nil,
        sessionKey: String? = nil,
        match: ChatMessage,
        contextBefore: [ChatMessage] = [],
        contextAfter: [ChatMessage] = []
    ) {
        let keyPart = (sessionKey?.isEmpty == false) ? sessionKey! : TextSanitizer.safeFileSlug(for: chatTitle)
        self.id = id ?? "\(origin.rawValue):\(keyPart):\(match.id)"
        self.chatTitle = chatTitle
        self.origin = origin
        self.fileURL = fileURL
        self.sessionKey = sessionKey
        self.match = match
        self.contextBefore = contextBefore
        self.contextAfter = contextAfter
    }
}

public struct RepositoryStatus: Codable, Equatable, Sendable {
    public var localArchivePath: String
    public var localArchiveChatCount: Int
    public var localArchiveMessageCount: Int
    public var rawMemoryHubEnabled: Bool
    public var rawMemoryHubAvailable: Bool
    public var rawMemoryHubPath: String
    public var rawMemoryIncludeLocalOnly: Bool
    public var rawMemoryAccessibleMessageCount: Int
    public var rawMemorySessionCount: Int
    public var rawMemoryShareableCount: Int
    public var rawMemoryLocalOnlyCount: Int
    public var externalSourceDirs: [String]
    public var externalChatCount: Int
    public var unifiedChatCount: Int

    public init(
        localArchivePath: String,
        localArchiveChatCount: Int,
        localArchiveMessageCount: Int,
        rawMemoryHubEnabled: Bool,
        rawMemoryHubAvailable: Bool,
        rawMemoryHubPath: String,
        rawMemoryIncludeLocalOnly: Bool,
        rawMemoryAccessibleMessageCount: Int,
        rawMemorySessionCount: Int,
        rawMemoryShareableCount: Int,
        rawMemoryLocalOnlyCount: Int,
        externalSourceDirs: [String],
        externalChatCount: Int,
        unifiedChatCount: Int
    ) {
        self.localArchivePath = localArchivePath
        self.localArchiveChatCount = localArchiveChatCount
        self.localArchiveMessageCount = localArchiveMessageCount
        self.rawMemoryHubEnabled = rawMemoryHubEnabled
        self.rawMemoryHubAvailable = rawMemoryHubAvailable
        self.rawMemoryHubPath = rawMemoryHubPath
        self.rawMemoryIncludeLocalOnly = rawMemoryIncludeLocalOnly
        self.rawMemoryAccessibleMessageCount = rawMemoryAccessibleMessageCount
        self.rawMemorySessionCount = rawMemorySessionCount
        self.rawMemoryShareableCount = rawMemoryShareableCount
        self.rawMemoryLocalOnlyCount = rawMemoryLocalOnlyCount
        self.externalSourceDirs = externalSourceDirs
        self.externalChatCount = externalChatCount
        self.unifiedChatCount = unifiedChatCount
    }
}

/// Unified read/query facade across local Markdown archives, read-only Raw Memory Hub SQLite,
/// and optional external WeChat export folders.
public final class UnifiedWeChatRepository: Sendable {
    private static let dateLock = NSLock()
    private static let labelParsers: [DateFormatter] = [
        "yyyy-MM-dd HH:mm:ss",
        "yyyy/MM/dd HH:mm:ss",
        "yyyy-MM-dd HH:mm",
        "yyyy/MM/dd HH:mm",
    ].map { fmt in
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = fmt
        return f
    }

    private static let dayPrefixFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    public init() {}

    // MARK: - Sessions

    public func listSessions(
        settings: AppSettings,
        query: String? = nil,
        limit: Int? = nil
    ) -> [ExportedChatSummary] {
        let localSessions = MarkdownExporter().listExportedChats(in: settings.exportDirectoryURL)

        let hubSessions: [ExportedChatSummary]
        if settings.rawMemoryHubEnabled {
            let reader = RawMemoryHubReader(databasePath: settings.rawMemoryHubPath)
            hubSessions = reader.listSessions(
                includeLocalOnly: settings.rawMemoryIncludeLocalOnly,
                query: nil,
                limit: 1000
            )
        } else {
            hubSessions = []
        }

        let externalSessions: [ExportedChatSummary]
        if !settings.externalSourceDirs.isEmpty {
            let scanner = ExternalSourceScanner()
            externalSessions = scanner.listSessions(
                in: settings.externalSourceDirs,
                selfNames: settings.selfNames
            )
        } else {
            externalSessions = []
        }

        let merged = mergeSummaries(local: localSessions, hub: hubSessions, external: externalSessions)

        let trimmedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let filtered: [ExportedChatSummary]
        if trimmedQuery.isEmpty {
            filtered = merged
        } else {
            filtered = merged.filter { item in
                item.title.lowercased().contains(trimmedQuery)
                    || (item.latestPreview?.lowercased().contains(trimmedQuery) ?? false)
                    || item.source.displayName.lowercased().contains(trimmedQuery)
                    || item.origin.displayName.lowercased().contains(trimmedQuery)
            }
        }

        if let limit, limit > 0 {
            return Array(filtered.prefix(limit))
        }
        return filtered
    }

    /// Exact session lookup (NEVER substring-matches unrelated chats like `"项目"` -> `"项目组"`).
    /// Checks opaque `sessionKey` FIRST so looking up a raw title finds its exact redacted archive
    /// without ever crossing into a distinct sibling redacted archive (e.g. two `[EMAIL_1]` files).
    public func findSessionExact(matchingTitle title: String, settings: AppSettings) -> ExportedChatSummary? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let all = listSessions(settings: settings)
        let computedSessionKey = MarkdownExporter.computeSessionKey(forRawTitle: trimmed)
        if let bySessionKey = all.first(where: { $0.sessionKey == computedSessionKey }) {
            return bySessionKey
        }
        let lower = trimmed.lowercased()
        let targetKey = Self.sessionMergeKey(for: trimmed)
        let targetNormLower = targetKey.lowercased()

        if let exact = all.first(where: { $0.title == trimmed }) {
            return exact
        }
        if let keyMatch = all.first(where: { Self.sessionMergeKey(for: $0.title) == targetKey }) {
            return keyMatch
        }
        if let exactCI = all.first(where: { $0.title.lowercased() == lower }) {
            return exactCI
        }
        return all.first(where: { Self.sessionMergeKey(for: $0.title).lowercased() == targetNormLower })
    }

    public func findSession(matchingTitle title: String, settings: AppSettings) -> ExportedChatSummary? {
        if let exact = findSessionExact(matchingTitle: title, settings: settings) {
            return exact
        }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        let all = listSessions(settings: settings)
        return all.first(where: { $0.title.lowercased().contains(lower) })
    }

    // MARK: - Messages

    public func loadMessages(
        for summary: ExportedChatSummary,
        settings: AppSettings,
        scope: CopyMessageScope = .last30,
        sinceDays: Int? = nil,
        limit: Int? = nil
    ) -> [ChatMessage] {
        let targetSummaryKey = Self.sessionMergeKey(for: summary)
        let targetKey = Self.sessionMergeKey(for: summary.title)
        let isRedactedPlaceholderTitle = summary.title.contains("[") && summary.title.contains("_")
        let exporter = MarkdownExporter()
        var batches: [[ChatMessage]] = []
        var loadedLocalFiles: Set<String> = []

        // 1. Local archive matches (match by opaque sessionKey when present, NEVER following symlinks or mixing redacted archives!)
        let localSummaries = exporter.listExportedChats(in: settings.exportDirectoryURL)
        for local in localSummaries where Self.sessionMergeKey(for: local) == targetSummaryKey {
            guard MarkdownExporter.isSafeChatArchiveFile(local.fileURL, in: settings.exportDirectoryURL) else { continue }
            if let draft = exporter.loadDraft(fromArchivedFile: local.fileURL) {
                loadedLocalFiles.insert(local.fileURL.standardizedFileURL.path)
                batches.append(draft.messages.filter { !$0.isGapMarker })
            }
        }
        if summary.origin == .localArchive {
            let stdPath = summary.fileURL.standardizedFileURL.path
            if MarkdownExporter.isSafeChatArchiveFile(summary.fileURL, in: settings.exportDirectoryURL),
               !loadedLocalFiles.contains(stdPath),
               let draft = exporter.loadDraft(fromArchivedFile: summary.fileURL) {
                loadedLocalFiles.insert(stdPath)
                batches.append(draft.messages.filter { !$0.isGapMarker })
            }
        }

        // 2. Raw Memory Hub matches (skip cross-matching by placeholder title like `[EMAIL_1]`)
        if settings.rawMemoryHubEnabled && !isRedactedPlaceholderTitle {
            let reader = RawMemoryHubReader(databasePath: settings.rawMemoryHubPath)
            if reader.isAvailable() {
                let hubTitle = (summary.origin == .rawMemoryHub ? (summary.externalKey ?? summary.title) : summary.title)
                let hubMsgs = reader.loadMessages(
                    sessionTitle: hubTitle,
                    includeLocalOnly: settings.rawMemoryIncludeLocalOnly,
                    scope: .all,
                    sinceDays: sinceDays,
                    limit: nil
                )
                if !hubMsgs.isEmpty {
                    batches.append(hubMsgs)
                }
            }
        }

        // 3. External folder matches (skip cross-matching by placeholder title like `[EMAIL_1]`)
        var loadedExternalFiles: Set<String> = []
        if !settings.externalSourceDirs.isEmpty && !isRedactedPlaceholderTitle {
            let scanner = ExternalSourceScanner()
            let externalSummaries = scanner.listSessions(
                in: settings.externalSourceDirs,
                selfNames: settings.selfNames
            )
            for ext in externalSummaries where Self.sessionMergeKey(for: ext.title) == targetKey {
                let stdPath = ext.fileURL.standardizedFileURL.path
                if loadedExternalFiles.insert(stdPath).inserted {
                    let msgs = scanner.loadMessages(for: ext, selfNames: settings.selfNames)
                    if !msgs.isEmpty {
                        batches.append(msgs)
                    }
                }
            }
        }
        if summary.origin == .externalFolder {
            let resolvedPath = summary.fileURL.standardizedFileURL.resolvingSymlinksInPath().path
            let isStillMounted = settings.externalSourceDirs.contains { rawDir in
                let expanded = NSString(string: rawDir).expandingTildeInPath
                let resolvedDir = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
                return resolvedPath == resolvedDir || resolvedPath.hasPrefix(resolvedDir + "/")
            }
            let stdPath = summary.fileURL.standardizedFileURL.path
            if isStillMounted && loadedExternalFiles.insert(stdPath).inserted {
                let scanner = ExternalSourceScanner()
                let msgs = scanner.loadMessages(for: summary, selfNames: settings.selfNames)
                if !msgs.isEmpty {
                    batches.append(msgs)
                }
            }
        }

        var merged = Self.mergeAndDeduplicateMessages(batches: batches)

        // Apply sinceDays filter (fail closed: never leak undated rows into a bounded date window)
        if let sinceDays, sinceDays > 0 {
            let cutoffDate = Date().addingTimeInterval(-Double(sinceDays) * 86_400.0)
            let cutoffMs = Int64(cutoffDate.timeIntervalSince1970 * 1000.0)
            merged = merged.filter { msg in
                if let ts = Self.effectiveTimestampMs(for: msg) {
                    return ts >= cutoffMs
                }
                return false
            }
        }

        // Apply scope filter
        if scope == .today && sinceDays == nil {
            let now = Date()
            let todayPrefix = Self.formatDayPrefix(now)
            let startOfTodayMs = Int64(Calendar.current.startOfDay(for: now).timeIntervalSince1970 * 1000.0)
            merged = merged.filter { msg in
                if let ts = Self.effectiveTimestampMs(for: msg) {
                    return ts >= startOfTodayMs
                }
                if let t = msg.timeLabel {
                    return t.hasPrefix(todayPrefix) || t.hasPrefix("今天")
                }
                return false
            }
        } else if scope == .last7Days && sinceDays == nil {
            let now = Date()
            let cutoffDate = now.addingTimeInterval(-7.0 * 86_400.0)
            let cutoffMs = Int64(cutoffDate.timeIntervalSince1970 * 1000.0)
            let cutoffPrefix = Self.formatDayPrefix(cutoffDate)
            merged = merged.filter { msg in
                if let ts = Self.effectiveTimestampMs(for: msg) {
                    return ts >= cutoffMs
                }
                if let t = msg.timeLabel {
                    if t.hasPrefix("今天") || t.hasPrefix("昨天") || t.hasPrefix("前天") { return true }
                    if t.count >= 10 {
                        let dayPart = String(t.prefix(10))
                        if dayPart.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
                            return dayPart >= cutoffPrefix
                        }
                    }
                }
                return false
            }
        }

        // Apply explicit limit or scope cap
        if let limit, limit > 0 {
            return Array(merged.suffix(limit))
        }
        switch scope {
        case .last30:
            return Array(merged.suffix(30))
        case .last50:
            return Array(merged.suffix(50))
        case .last100:
            return Array(merged.suffix(100))
        case .today, .last7Days, .all:
            return merged
        }
    }

    // MARK: - Search

    public func search(
        query: String,
        chatFilter: String? = nil,
        sinceDays: Int? = nil,
        contextWindow: Int = 3,
        limit: Int = 20,
        settings: AppSettings
    ) -> [ChatSearchHit] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty, limit > 0 else { return [] }
        let safeWindow = max(0, contextWindow)
        let trimmedChatFilter = chatFilter?.trimmingCharacters(in: .whitespacesAndNewlines)

        let cutoffDate: Date? = (sinceDays.map { $0 > 0 ? Date().addingTimeInterval(-Double($0) * 86_400.0) : nil } ?? nil)
        let cutoffMs: Int64? = cutoffDate.map { Int64($0.timeIntervalSince1970 * 1000.0) }

        var allHits: [ChatSearchHit] = []

        // 1. Search Local Archive
        let exporter = MarkdownExporter()
        let localChats = exporter.listExportedChats(in: settings.exportDirectoryURL)
        for chat in localChats {
            if let filter = trimmedChatFilter, !filter.isEmpty,
               !Self.chatMatchesFilter(chat.title, sessionKey: chat.sessionKey, filter: filter)
            {
                continue
            }
            guard let rawText = try? String(contentsOf: chat.fileURL, encoding: .utf8),
                  rawText.localizedCaseInsensitiveContains(trimmedQuery) else {
                continue
            }
            guard let draft = exporter.loadDraft(fromArchivedFile: chat.fileURL) else { continue }
            let messages = draft.messages.filter { !$0.isGapMarker }
            allHits.append(contentsOf: Self.searchWithinMessages(
                messages: messages,
                chatTitle: chat.title,
                origin: .localArchive,
                fileURL: chat.fileURL,
                sessionKey: chat.sessionKey,
                query: trimmedQuery,
                cutoffMs: cutoffMs,
                cutoffDate: cutoffDate,
                sessionExportedAt: chat.exportedAt,
                contextWindow: safeWindow
            ))
        }

        // 2. Search Raw Memory Hub (fast SQLite LIKE query)
        if settings.rawMemoryHubEnabled {
            let reader = RawMemoryHubReader(databasePath: settings.rawMemoryHubPath)
            if reader.isAvailable() {
                let hubHits = reader.search(
                    query: trimmedQuery,
                    chatFilter: trimmedChatFilter,
                    includeLocalOnly: settings.rawMemoryIncludeLocalOnly,
                    sinceDays: sinceDays,
                    contextWindow: safeWindow,
                    limit: max(limit * 3, 60)
                )
                allHits.append(contentsOf: hubHits)
            }
        }

        // 3. Search External Source Folders
        if !settings.externalSourceDirs.isEmpty {
            let scanner = ExternalSourceScanner()
            let externalChats = scanner.listSessions(in: settings.externalSourceDirs, selfNames: settings.selfNames)
            for chat in externalChats {
                if let filter = trimmedChatFilter, !filter.isEmpty, !Self.chatMatchesFilter(chat.title, filter: filter) {
                    continue
                }
                let messages = scanner.loadMessages(for: chat, selfNames: settings.selfNames)
                allHits.append(contentsOf: Self.searchWithinMessages(
                    messages: messages,
                    chatTitle: chat.title,
                    origin: .externalFolder,
                    fileURL: chat.fileURL,
                    query: trimmedQuery,
                    cutoffMs: cutoffMs,
                    cutoffDate: cutoffDate,
                    sessionExportedAt: chat.exportedAt,
                    contextWindow: safeWindow
                ))
            }
        }

        // Deduplicate cross-source hits cleanly while preserving multiple genuine occurrences within the SAME file!
        var seenOccurrenceCountByFileAndKey: [String: Int] = [:]
        var dedupedByKey: [String: ChatSearchHit] = [:]
        var dedupOrder: [String] = []
        for hit in allHits {
            let baseKey = Self.hitDedupKey(hit)
            let sourceID = "\(hit.origin.rawValue)|\(hit.fileURL?.standardizedFileURL.path ?? hit.chatTitle)"
            let occLookup = "\(sourceID)|\(baseKey)"
            let occIndex = seenOccurrenceCountByFileAndKey[occLookup, default: 0]
            seenOccurrenceCountByFileAndKey[occLookup] = occIndex + 1
            let key = "\(baseKey)#\(occIndex)"
            if let existing = dedupedByKey[key] {
                if Self.shouldPreferHit(hit, over: existing) {
                    dedupedByKey[key] = hit
                }
            } else {
                dedupedByKey[key] = hit
                dedupOrder.append(key)
            }
        }

        let uniqueHits = dedupOrder.compactMap { dedupedByKey[$0] }
        let sorted = uniqueHits.sorted { lhs, rhs in
            let lTs = Self.effectiveTimestampMs(for: lhs.match) ?? 0
            let rTs = Self.effectiveTimestampMs(for: rhs.match) ?? 0
            if lTs != rTs { return lTs > rTs }
            if lhs.chatTitle != rhs.chatTitle { return lhs.chatTitle < rhs.chatTitle }
            return lhs.id < rhs.id
        }
        return Array(sorted.prefix(limit))
    }

    // MARK: - Status

    public func status(settings: AppSettings) -> RepositoryStatus {
        let localSessions = MarkdownExporter().listExportedChats(in: settings.exportDirectoryURL)
        let localMessageCount = localSessions.reduce(0) { $0 + $1.messageCount }

        let hubStats: RawMemoryHubStats
        let hubSessionTitles: [String]
        if settings.rawMemoryHubEnabled {
            let reader = RawMemoryHubReader(databasePath: settings.rawMemoryHubPath)
            let result = reader.statsAndSessionTitles(includeLocalOnly: settings.rawMemoryIncludeLocalOnly)
            hubStats = result.stats
            hubSessionTitles = result.sessionTitles
        } else {
            hubStats = RawMemoryHubStats(available: false, databasePath: settings.rawMemoryHubURL.path)
            hubSessionTitles = []
        }

        let externalSessions: [ExportedChatSummary]
        if !settings.externalSourceDirs.isEmpty {
            externalSessions = ExternalSourceScanner().listSessions(
                in: settings.externalSourceDirs,
                selfNames: settings.selfNames
            )
        } else {
            externalSessions = []
        }

        var unifiedKeys = Set<String>()
        for s in localSessions {
            unifiedKeys.insert(Self.sessionMergeKey(for: s))
        }
        for title in hubSessionTitles {
            unifiedKeys.insert(Self.sessionMergeKey(for: title))
        }
        for s in externalSessions {
            unifiedKeys.insert(Self.sessionMergeKey(for: s))
        }

        return RepositoryStatus(
            localArchivePath: settings.exportDirectoryURL.path,
            localArchiveChatCount: localSessions.count,
            localArchiveMessageCount: localMessageCount,
            rawMemoryHubEnabled: settings.rawMemoryHubEnabled,
            rawMemoryHubAvailable: hubStats.available,
            rawMemoryHubPath: settings.rawMemoryHubURL.path,
            rawMemoryIncludeLocalOnly: settings.rawMemoryIncludeLocalOnly,
            rawMemoryAccessibleMessageCount: hubStats.totalMessages,
            rawMemorySessionCount: hubStats.sessionCount,
            rawMemoryShareableCount: hubStats.shareableCount,
            rawMemoryLocalOnlyCount: hubStats.localOnlyCount,
            externalSourceDirs: settings.externalSourceDirs,
            externalChatCount: externalSessions.count,
            unifiedChatCount: unifiedKeys.count
        )
    }

    // MARK: - Private Merging & Search Helpers

    private func mergeSummaries(
        local: [ExportedChatSummary],
        hub: [ExportedChatSummary],
        external: [ExportedChatSummary]
    ) -> [ExportedChatSummary] {
        var groups: [String: [ExportedChatSummary]] = [:]
        for item in local + hub + external {
            let key = Self.sessionMergeKey(for: item)
            groups[key, default: []].append(item)
        }

        var merged: [ExportedChatSummary] = []
        for (_, items) in groups {
            guard !items.isEmpty else { continue }
            if items.count == 1 {
                merged.append(items[0])
                continue
            }

            // Pick primary representation: localArchive > rawMemoryHub > externalFolder
            let sortedByPriority = items.sorted { lhs, rhs in
                let lp = Self.originPriority(lhs.origin)
                let rp = Self.originPriority(rhs.origin)
                if lp != rp { return lp < rp }
                return lhs.exportedAt > rhs.exportedAt
            }
            var primary = sortedByPriority[0]

            // Combine freshest timestamp, preview, count, group flag
            let freshest = items.max(by: { $0.exportedAt < $1.exportedAt }) ?? primary
            primary.exportedAt = freshest.exportedAt
            if let freshPreview = freshest.latestPreview, !freshPreview.isEmpty {
                primary.latestPreview = freshPreview
            } else if primary.latestPreview == nil {
                primary.latestPreview = items.compactMap(\.latestPreview).first
            }
            primary.messageCount = items.map(\.messageCount).max() ?? primary.messageCount
            primary.isGroup = items.contains(where: \.isGroup)
            primary.redacted = primary.redacted || items.allSatisfy(\.redacted)
            if primary.dateRange == nil {
                primary.dateRange = freshest.dateRange ?? items.compactMap(\.dateRange).first
            }
            merged.append(primary)
        }

        return merged.sorted { lhs, rhs in
            if lhs.exportedAt != rhs.exportedAt { return lhs.exportedAt > rhs.exportedAt }
            return lhs.title < rhs.title
        }
    }

    private static func originPriority(_ origin: DataSourceOrigin) -> Int {
        switch origin {
        case .localArchive: return 0
        case .rawMemoryHub: return 1
        case .externalFolder: return 2
        }
    }

    private static func sessionMergeKey(for summary: ExportedChatSummary) -> String {
        if let sk = summary.sessionKey, !sk.isEmpty {
            return "skey:\(sk)"
        }
        // Legacy redacted archive without `session_key`: keep isolated by file path so distinct
        // redacted contacts (`[EMAIL_1]`) NEVER merge together.
        if summary.title.contains("[") && summary.title.contains("_") {
            return "file:\(summary.fileURL.standardizedFileURL.path)"
        }
        return sessionMergeKey(for: summary.title)
    }

    private static func sessionMergeKey(for title: String) -> String {
        let norm = TextSanitizer.normalizeTitle(title)
        let canon = norm.isEmpty ? TextSanitizer.singleLine(title) : norm
        return "skey:\(MarkdownExporter.computeSessionKey(forRawTitle: canon))"
    }

    private static func chatMatchesFilter(_ chatTitle: String, sessionKey: String? = nil, filter: String) -> Bool {
        if let sk = sessionKey, !sk.isEmpty,
           sk == MarkdownExporter.computeSessionKey(forRawTitle: filter)
        {
            return true
        }
        let lowerFilter = filter.lowercased()
        if chatTitle.lowercased().contains(lowerFilter) { return true }
        let normTitle = TextSanitizer.normalizeTitle(chatTitle).lowercased()
        let normFilter = TextSanitizer.normalizeTitle(filter).lowercased()
        if !normFilter.isEmpty && normTitle.contains(normFilter) { return true }
        return sessionMergeKey(for: chatTitle).lowercased() == sessionMergeKey(for: filter).lowercased()
    }

    private static func searchWithinMessages(
        messages: [ChatMessage],
        chatTitle: String,
        origin: DataSourceOrigin,
        fileURL: URL?,
        sessionKey: String? = nil,
        query: String,
        cutoffMs: Int64?,
        cutoffDate: Date?,
        sessionExportedAt: Date,
        contextWindow: Int
    ) -> [ChatSearchHit] {
        var hits: [ChatSearchHit] = []
        for (idx, msg) in messages.enumerated() {
            guard msg.text.localizedCaseInsensitiveContains(query)
                || msg.sender.localizedCaseInsensitiveContains(query) else {
                continue
            }
            if let cutoffMs {
                if let ts = effectiveTimestampMs(for: msg) {
                    if ts < cutoffMs { continue }
                } else {
                    // Fail closed: undated messages must not leak into `--since` date windows.
                    continue
                }
            }

            let beforeStart = max(0, idx - contextWindow)
            let before = (contextWindow > 0 && beforeStart < idx) ? Array(messages[beforeStart..<idx]) : []
            let afterEnd = min(messages.count, idx + 1 + contextWindow)
            let after = (contextWindow > 0 && idx + 1 < afterEnd) ? Array(messages[(idx + 1)..<afterEnd]) : []

            hits.append(
                ChatSearchHit(
                    chatTitle: chatTitle,
                    origin: origin,
                    fileURL: fileURL,
                    sessionKey: sessionKey,
                    match: msg,
                    contextBefore: before,
                    contextAfter: after
                )
            )
        }
        return hits
    }

    private static func hitDedupKey(_ hit: ChatSearchHit) -> String {
        let chatKey: String
        if let sk = hit.sessionKey, !sk.isEmpty {
            chatKey = "skey:\(sk)"
        } else if hit.chatTitle.contains("[") && hit.chatTitle.contains("_"), let url = hit.fileURL {
            chatKey = "file:\(url.standardizedFileURL.path)"
        } else {
            chatKey = sessionMergeKey(for: hit.chatTitle)
        }
        let normBody = TextSanitizer.normalizeForDedup(hit.match.text)
        let genericSenders: Set<String> = ["群成员", "对方", "未知", ""]
        let senderKey = (hit.match.side == .selfUser || genericSenders.contains(hit.match.sender))
            ? ""
            : hit.match.sender.lowercased()
        let bucket: String
        if let ts = effectiveTimestampMs(for: hit.match) {
            bucket = String(ts / 60_000) // minute bucket
        } else {
            bucket = hit.match.timeLabel ?? ""
        }
        return "\(chatKey)|\(hit.match.side.rawValue)|\(senderKey)|\(bucket)|\(normBody)"
    }

    private static func shouldPreferHit(_ candidate: ChatSearchHit, over existing: ChatSearchHit) -> Bool {
        let candCtx = candidate.contextBefore.count + candidate.contextAfter.count
        let existCtx = existing.contextBefore.count + existing.contextAfter.count
        if candCtx != existCtx { return candCtx > existCtx }
        return originPriority(candidate.origin) < originPriority(existing.origin)
    }

    private struct IndexedMessage {
        var message: ChatMessage
        var sortTs: Int64?
        var batchIndex: Int
        var indexInBatch: Int
    }

    private static func mergeAndDeduplicateMessages(batches: [[ChatMessage]]) -> [ChatMessage] {
        var indexed: [IndexedMessage] = []
        for (bIdx, batch) in batches.enumerated() {
            let cleanBatch = batch.filter { !$0.isGapMarker }
            let firstKnownIdx = cleanBatch.firstIndex { effectiveTimestampMs(for: $0) != nil }
            let firstKnownTs = firstKnownIdx.flatMap { effectiveTimestampMs(for: cleanBatch[$0]) }
            var lastKnownTs: Int64? = nil
            var offsetSinceKnown: Int64 = 0
            for (mIdx, msg) in cleanBatch.enumerated() {
                let directTs = effectiveTimestampMs(for: msg)
                let sortTs: Int64?
                if let directTs {
                    lastKnownTs = directTs
                    offsetSinceKnown = 0
                    sortTs = directTs
                } else if let prev = lastKnownTs {
                    offsetSinceKnown += 1
                    sortTs = prev + offsetSinceKnown
                } else if let firstIdx = firstKnownIdx, let firstTs = firstKnownTs, mIdx < firstIdx {
                    // Keep leading unstamped messages strictly BEFORE the first stamped message in their batch!
                    sortTs = firstTs - Int64(firstIdx - mIdx)
                } else {
                    sortTs = nil
                }
                indexed.append(IndexedMessage(message: msg, sortTs: sortTs, batchIndex: bIdx, indexInBatch: mIdx))
            }
        }

        indexed.sort { lhs, rhs in
            switch (lhs.sortTs, rhs.sortTs) {
            case let (l?, r?):
                if l != r { return l < r }
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            case (.none, .none):
                break
            }
            if lhs.batchIndex != rhs.batchIndex { return lhs.batchIndex < rhs.batchIndex }
            return lhs.indexInBatch < rhs.indexInBatch
        }

        var result: [ChatMessage] = []
        var resultNorms: [String] = []
        var resultTs: [Int64?] = []
        var resultBatches: [Set<Int>] = []

        for item in indexed {
            let candNorm = TextSanitizer.normalizeForDedup(item.message.text)
            let candTs = effectiveTimestampMs(for: item.message)

            // Cross-source dedup ONLY (never collapse genuine repeated replies within the same source batch!)
            let searchStart = max(0, result.count - 30)
            var matchedIndex: Int? = nil
            if !candNorm.isEmpty {
                for i in stride(from: result.count - 1, through: searchStart, by: -1) {
                    if resultBatches[i].contains(item.batchIndex) {
                        continue
                    }
                    if messagesAreCrossSourceDuplicate(
                        a: result[i], normA: resultNorms[i], tsA: resultTs[i],
                        b: item.message, normB: candNorm, tsB: candTs
                    ) {
                        matchedIndex = i
                        break
                    }
                }
            }

            if let idx = matchedIndex {
                result[idx] = mergeDuplicateMessage(existing: result[idx], incoming: item.message)
                resultNorms[idx] = TextSanitizer.normalizeForDedup(result[idx].text)
                resultTs[idx] = effectiveTimestampMs(for: result[idx])
                resultBatches[idx].insert(item.batchIndex)
            } else {
                result.append(item.message)
                resultNorms.append(candNorm)
                resultTs.append(candTs)
                resultBatches.append([item.batchIndex])
            }
        }

        return result
    }

    private static func messagesAreCrossSourceDuplicate(
        a: ChatMessage,
        normA: String,
        tsA: Int64?,
        b: ChatMessage,
        normB: String,
        tsB: Int64?
    ) -> Bool {
        guard a.side == b.side else { return false }
        guard normA == normB else { return false }

        let genericSenders: Set<String> = ["群成员", "对方", "未知", ""]
        let senderCompat = a.side == .selfUser
            || a.sender.caseInsensitiveCompare(b.sender) == .orderedSame
            || genericSenders.contains(a.sender)
            || genericSenders.contains(b.sender)
        guard senderCompat else { return false }

        if let ta = tsA, let tb = tsB {
            return abs(ta - tb) <= 120_000 // within 2 minutes
        }
        if let la = a.timeLabel, let lb = b.timeLabel, !la.isEmpty, !lb.isEmpty {
            return la == lb
        }
        return true
    }

    private static func mergeDuplicateMessage(existing: ChatMessage, incoming: ChatMessage) -> ChatMessage {
        var out = existing
        let genericSenders: Set<String> = ["群成员", "对方", "未知", ""]
        if genericSenders.contains(out.sender) && !genericSenders.contains(incoming.sender) {
            out.sender = incoming.sender
        }
        if out.timestampMs == nil, let ts = incoming.timestampMs {
            out.timestampMs = ts
        }
        if (out.timeLabel == nil || out.timeLabel?.isEmpty == true), let label = incoming.timeLabel, !label.isEmpty {
            out.timeLabel = label
        }
        if incoming.text.count > out.text.count {
            out.text = incoming.text
        }
        if out.quoteText == nil, let q = incoming.quoteText {
            out.quoteText = q
        }
        if out.sharedURL == nil, let u = incoming.sharedURL {
            out.sharedURL = u
        }
        if out.replyToId == nil, let r = incoming.replyToId {
            out.replyToId = r
        }
        if incoming.recalled {
            out.recalled = true
        }
        return out
    }

    public static func effectiveTimestampMs(for message: ChatMessage) -> Int64? {
        if let ts = message.timestampMs, ts > 0 {
            return ts
        }
        guard let label = message.timeLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty else {
            return nil
        }
        return dateLock.withLock {
            for f in labelParsers {
                if let d = f.date(from: label) {
                    return Int64(d.timeIntervalSince1970 * 1000.0)
                }
            }
            return nil
        }
    }

    private static func formatDayPrefix(_ date: Date) -> String {
        dateLock.withLock { dayPrefixFormatter.string(from: date) }
    }
}
