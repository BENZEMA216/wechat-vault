import Foundation
import SQLite3

public struct RawMemoryHubStats: Codable, Equatable, Sendable {
    public var available: Bool
    public var databasePath: String
    public var totalMessages: Int
    public var sessionCount: Int
    public var shareableCount: Int
    public var localOnlyCount: Int
    public var latestTimestampMs: Int64?

    public init(
        available: Bool = false,
        databasePath: String = "",
        totalMessages: Int = 0,
        sessionCount: Int = 0,
        shareableCount: Int = 0,
        localOnlyCount: Int = 0,
        latestTimestampMs: Int64? = nil
    ) {
        self.available = available
        self.databasePath = databasePath
        self.totalMessages = totalMessages
        self.sessionCount = sessionCount
        self.shareableCount = shareableCount
        self.localOnlyCount = localOnlyCount
        self.latestTimestampMs = latestTimestampMs
    }
}

/// Strictly read-only SQLite reader for Raw Memory's `hub.sqlite3` (`raw_events` table).
/// Never creates, writes, or modifies the database file, and enforces fail-closed privacy tiers.
public final class RawMemoryHubReader: Sendable {
    public let databasePath: String

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let formatterLock = NSLock()
    private static let localTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    private static let baseFilterSQL =
        "source = 'wechat' AND deleted = 0 AND kind IN ('message', 'visible_message', 'notification_message')"

    private static let sessionNameExprSQL = """
        COALESCE(
            NULLIF(TRIM(CASE WHEN json_valid(event_json) THEN json_extract(event_json, '$.context.session_name') END), ''),
            NULLIF(TRIM(title), ''),
            '未命名微信会话'
        )
        """

    public init(databasePath: String = AppSettings.defaultRawMemoryHubPath()) {
        self.databasePath = (databasePath as NSString).expandingTildeInPath
    }

    // MARK: - Public API

    public func isAvailable() -> Bool {
        withReadOnlyDB { db in
            let sql = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'raw_events' LIMIT 1;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                return false
            }
            defer { sqlite3_finalize(stmt) }
            return sqlite3_step(stmt) == SQLITE_ROW
        } ?? false
    }

    public func stats(includeLocalOnly: Bool) -> RawMemoryHubStats {
        statsAndSessionTitles(includeLocalOnly: includeLocalOnly).stats
    }

    /// Lightweight two-step aggregation returning both hub stats and accessible canonical session titles:
    /// Step 1 counts tiers without touching `event_json`, and Step 2 extracts session names ONLY on accessible tiers
    /// so fail-closed default mode skips `json_extract` on excluded `local_only` rows.
    public func statsAndSessionTitles(includeLocalOnly: Bool) -> (stats: RawMemoryHubStats, sessionTitles: [String]) {
        let maybeResult: (RawMemoryHubStats, [String])? = withReadOnlyDB({ db -> (RawMemoryHubStats, [String])? in
            guard hasRawEventsTable(db) else { return nil }

            let tierSQL = """
                SELECT privacy_tier, COUNT(*) AS cnt, MAX(t_start) AS max_ts
                FROM raw_events
                WHERE \(Self.baseFilterSQL)
                GROUP BY privacy_tier;
                """
            guard let tierStmt = prepare(db, sql: tierSQL) else { return nil }
            defer { sqlite3_finalize(tierStmt) }

            var shareableCount = 0
            var localOnlyCount = 0
            var accessibleCount = 0
            var latestTs: Int64? = nil

            while sqlite3_step(tierStmt) == SQLITE_ROW {
                let tier = columnText(tierStmt, index: 0) ?? ""
                let cnt = Int(sqlite3_column_int64(tierStmt, 1))
                let maxTs: Int64? = (sqlite3_column_type(tierStmt, 2) != SQLITE_NULL) ? sqlite3_column_int64(tierStmt, 2) : nil

                let isShareableOrRedacted = (tier == "shareable" || tier == "redacted")
                let isLocalOnly = (tier == "local_only")

                if isShareableOrRedacted {
                    shareableCount += cnt
                } else if isLocalOnly {
                    localOnlyCount += cnt
                }

                if isShareableOrRedacted || (includeLocalOnly && isLocalOnly) {
                    accessibleCount += cnt
                    if let maxTs {
                        latestTs = latestTs.map { max($0, maxTs) } ?? maxTs
                    }
                }
            }

            var titleByKey: [String: String] = [:]
            if accessibleCount > 0 {
                let sessSQL = """
                    SELECT DISTINCT \(Self.sessionNameExprSQL) AS sess_name
                    FROM raw_events
                    WHERE \(Self.baseFilterSQL) AND \(Self.privacyClauseSQL(includeLocalOnly: includeLocalOnly));
                    """
                if let sessStmt = prepare(db, sql: sessSQL) {
                    defer { sqlite3_finalize(sessStmt) }
                    while sqlite3_step(sessStmt) == SQLITE_ROW {
                        let rawName = columnText(sessStmt, index: 0) ?? "未命名微信会话"
                        let key = Self.canonicalSessionKey(rawName)
                        if titleByKey[key] == nil {
                            titleByKey[key] = Self.canonicalSessionTitle(rawName)
                        }
                    }
                }
            }

            let titles = Array(titleByKey.values)
            let stats = RawMemoryHubStats(
                available: true,
                databasePath: databasePath,
                totalMessages: accessibleCount,
                sessionCount: titles.count,
                shareableCount: shareableCount,
                localOnlyCount: localOnlyCount,
                latestTimestampMs: latestTs
            )
            return (stats, titles)
        }) ?? nil

        return maybeResult ?? (RawMemoryHubStats(available: false, databasePath: databasePath), [])
    }

    public func listSessions(
        includeLocalOnly: Bool,
        query: String? = nil,
        limit: Int = 100
    ) -> [ExportedChatSummary] {
        guard limit > 0 else { return [] }
        return withReadOnlyDB { db in
            guard hasRawEventsTable(db) else { return [] }
            let privacySQL = Self.privacyClauseSQL(includeLocalOnly: includeLocalOnly)
            let sql = """
                WITH filtered AS (
                    SELECT
                        id,
                        \(Self.sessionNameExprSQL) AS sess_name,
                        t_start,
                        actor,
                        body_text,
                        kind,
                        privacy_tier,
                        event_json
                    FROM raw_events
                    WHERE \(Self.baseFilterSQL) AND \(privacySQL)
                ),
                ranked AS (
                    SELECT
                        sess_name,
                        actor,
                        body_text,
                        event_json,
                        ROW_NUMBER() OVER (PARTITION BY sess_name ORDER BY t_start DESC, id DESC) AS rn
                    FROM filtered
                ),
                agg AS (
                    SELECT
                        sess_name,
                        COUNT(*) AS msg_count,
                        MIN(t_start) AS min_ts,
                        MAX(t_start) AS max_ts,
                        MAX(CASE WHEN json_valid(event_json) AND json_extract(event_json, '$.context.is_group') IN (1, '1', 'true', 'TRUE') THEN 1 ELSE 0 END) AS is_group,
                        MAX(CASE WHEN privacy_tier = 'redacted' THEN 1 ELSE 0 END) AS has_redacted,
                        MAX(CASE WHEN kind = 'notification_message' THEN 1 ELSE 0 END) AS has_notif,
                        MAX(CASE WHEN kind != 'notification_message' THEN 1 ELSE 0 END) AS has_non_notif
                    FROM filtered
                    GROUP BY sess_name
                )
                SELECT
                    agg.sess_name,
                    agg.msg_count,
                    agg.min_ts,
                    agg.max_ts,
                    agg.is_group,
                    agg.has_redacted,
                    agg.has_notif,
                    agg.has_non_notif,
                    ranked.actor,
                    ranked.body_text,
                    ranked.event_json
                FROM agg
                LEFT JOIN ranked ON agg.sess_name = ranked.sess_name AND ranked.rn = 1
                ORDER BY agg.max_ts DESC;
                """

            guard let stmt = prepare(db, sql: sql) else { return [] }
            defer { sqlite3_finalize(stmt) }

            struct MergedBucket {
                var title: String
                var messageCount: Int
                var minTs: Int64
                var maxTs: Int64
                var isGroup: Bool
                var hasRedacted: Bool
                var hasNotif: Bool
                var hasNonNotif: Bool
                var latestPreview: String?
            }

            var buckets: [String: MergedBucket] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                let rawName = columnText(stmt, index: 0) ?? "未命名微信会话"
                let count = Int(sqlite3_column_int64(stmt, 1))
                let minTs = sqlite3_column_int64(stmt, 2)
                let maxTs = sqlite3_column_int64(stmt, 3)
                let isGroup = sqlite3_column_int64(stmt, 4) != 0
                let hasRedacted = sqlite3_column_int64(stmt, 5) != 0
                let hasNotif = sqlite3_column_int64(stmt, 6) != 0
                let hasNonNotif = sqlite3_column_int64(stmt, 7) != 0
                let latestActor = columnText(stmt, index: 8) ?? ""
                let latestBody = columnText(stmt, index: 9) ?? ""
                let latestEventJSON = columnText(stmt, index: 10)

                let displayName = Self.canonicalSessionTitle(rawName)
                let key = Self.canonicalSessionKey(rawName)
                let preview = Self.buildPreview(actor: latestActor, body: latestBody, eventJSON: latestEventJSON)

                if var existing = buckets[key] {
                    existing.messageCount += count
                    existing.minTs = min(existing.minTs, minTs)
                    if maxTs >= existing.maxTs {
                        existing.maxTs = maxTs
                        if let preview { existing.latestPreview = preview }
                    }
                    existing.isGroup = existing.isGroup || isGroup
                    existing.hasRedacted = existing.hasRedacted || hasRedacted
                    existing.hasNotif = existing.hasNotif || hasNotif
                    existing.hasNonNotif = existing.hasNonNotif || hasNonNotif
                    buckets[key] = existing
                } else {
                    buckets[key] = MergedBucket(
                        title: displayName,
                        messageCount: count,
                        minTs: minTs,
                        maxTs: maxTs,
                        isGroup: isGroup,
                        hasRedacted: hasRedacted,
                        hasNotif: hasNotif,
                        hasNonNotif: hasNonNotif,
                        latestPreview: preview
                    )
                }
            }

            let trimmedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let dbURL = URL(fileURLWithPath: databasePath)

            let sorted = buckets.values
                .sorted { lhs, rhs in
                    if lhs.maxTs != rhs.maxTs { return lhs.maxTs > rhs.maxTs }
                    return lhs.title < rhs.title
                }
                .filter { bucket in
                    guard !trimmedQuery.isEmpty else { return true }
                    if bucket.title.lowercased().contains(trimmedQuery) { return true }
                    if let preview = bucket.latestPreview?.lowercased(), preview.contains(trimmedQuery) { return true }
                    return false
                }
                .prefix(limit)

            return sorted.map { bucket in
                let minLabel = Self.formatTimestampMs(bucket.minTs)
                let maxLabel = Self.formatTimestampMs(bucket.maxTs)
                let dateRange = (minLabel == maxLabel) ? maxLabel : "\(minLabel) ~ \(maxLabel)"
                let source: ChatSource = (bucket.hasNotif && !bucket.hasNonNotif) ? .ambientNotif : .ambientOCR
                let slug = TextSanitizer.safeFileSlug(for: bucket.title)
                return ExportedChatSummary(
                    title: bucket.title,
                    fileURL: dbURL,
                    relativePath: "raw-memory://\(slug)",
                    messageCount: bucket.messageCount,
                    source: source,
                    isGroup: bucket.isGroup,
                    redacted: bucket.hasRedacted,
                    exportedAt: Date(timeIntervalSince1970: Double(bucket.maxTs) / 1000.0),
                    dateRange: dateRange,
                    latestPreview: bucket.latestPreview,
                    origin: .rawMemoryHub,
                    externalKey: bucket.title
                )
            }
        } ?? []
    }

    public func loadMessages(
        sessionTitle: String,
        includeLocalOnly: Bool,
        scope: CopyMessageScope = .last30,
        sinceDays: Int? = nil,
        limit: Int? = nil
    ) -> [ChatMessage] {
        let trimmedTarget = sessionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTarget.isEmpty else { return [] }

        return withReadOnlyDB { db in
            guard hasRawEventsTable(db) else { return [] }
            let matchingRawNames = resolveRawSessionNames(
                db: db,
                matchingTitle: trimmedTarget,
                includeLocalOnly: includeLocalOnly,
                substringFallback: false
            )
            guard !matchingRawNames.isEmpty else { return [] }

            let privacySQL = Self.privacyClauseSQL(includeLocalOnly: includeLocalOnly)
            let placeholders = Array(repeating: "?", count: matchingRawNames.count).joined(separator: ", ")

            var cutoffMs: Int64? = nil
            if let sinceDays, sinceDays > 0 {
                let cutoffDate = Date().addingTimeInterval(-Double(sinceDays) * 86_400.0)
                cutoffMs = Int64(cutoffDate.timeIntervalSince1970 * 1000.0)
            } else if scope == .today {
                let startOfDay = Calendar.current.startOfDay(for: Date())
                cutoffMs = Int64(startOfDay.timeIntervalSince1970 * 1000.0)
            } else if scope == .last7Days {
                let cutoffDate = Date().addingTimeInterval(-7.0 * 86_400.0)
                cutoffMs = Int64(cutoffDate.timeIntervalSince1970 * 1000.0)
            }

            let effectiveLimit: Int
            if let limit, limit > 0 {
                effectiveLimit = limit
            } else {
                switch scope {
                case .last30: effectiveLimit = 30
                case .last50: effectiveLimit = 50
                case .last100: effectiveLimit = 100
                case .today, .last7Days, .all: effectiveLimit = 10_000
                }
            }

            var sql = """
                SELECT id, t_start, actor, body_text, event_json
                FROM raw_events
                WHERE \(Self.baseFilterSQL)
                  AND \(privacySQL)
                  AND \(Self.sessionNameExprSQL) IN (\(placeholders))
                """
            if cutoffMs != nil {
                sql += " AND t_start >= ?"
            }
            sql += " ORDER BY t_start DESC, id DESC LIMIT ?;"

            guard let stmt = prepare(db, sql: sql) else { return [] }
            defer { sqlite3_finalize(stmt) }

            var bindIdx: Int32 = 1
            for rawName in matchingRawNames {
                bindText(stmt, index: bindIdx, value: rawName)
                bindIdx += 1
            }
            if let cutoffMs {
                sqlite3_bind_int64(stmt, bindIdx, cutoffMs)
                bindIdx += 1
            }
            sqlite3_bind_int64(stmt, bindIdx, Int64(effectiveLimit))

            var descending: [ChatMessage] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let msg = parseMessageRow(stmt: stmt, idCol: 0, tsCol: 1, actorCol: 2, bodyCol: 3, eventJSONCol: 4) {
                    descending.append(msg)
                }
            }
            return descending.reversed()
        } ?? []
    }

    public func search(
        query: String,
        chatFilter: String? = nil,
        includeLocalOnly: Bool,
        sinceDays: Int? = nil,
        contextWindow: Int = 3,
        limit: Int = 20
    ) -> [ChatSearchHit] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty, limit > 0 else { return [] }
        let safeWindow = max(0, contextWindow)

        return withReadOnlyDB { db in
            guard hasRawEventsTable(db) else { return [] }
            let privacySQL = Self.privacyClauseSQL(includeLocalOnly: includeLocalOnly)

            var allowedChatRawNames: [String]? = nil
            if let chatFilter {
                let trimmedChat = chatFilter.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedChat.isEmpty {
                    let matched = resolveRawSessionNames(
                        db: db,
                        matchingTitle: trimmedChat,
                        includeLocalOnly: includeLocalOnly,
                        substringFallback: true
                    )
                    if matched.isEmpty { return [] }
                    allowedChatRawNames = matched
                }
            }

            let likePattern = "%\(Self.escapeLikePattern(trimmedQuery))%"
            var cutoffMs: Int64? = nil
            if let sinceDays, sinceDays > 0 {
                cutoffMs = Int64(Date().addingTimeInterval(-Double(sinceDays) * 86_400.0).timeIntervalSince1970 * 1000.0)
            }

            var sql = """
                SELECT id, \(Self.sessionNameExprSQL) AS sess_name, t_start, actor, body_text, event_json
                FROM raw_events
                WHERE \(Self.baseFilterSQL)
                  AND \(privacySQL)
                  AND (body_text LIKE ? ESCAPE '\\' OR actor LIKE ? ESCAPE '\\')
                """
            if let allowedChatRawNames {
                let placeholders = Array(repeating: "?", count: allowedChatRawNames.count).joined(separator: ", ")
                sql += " AND \(Self.sessionNameExprSQL) IN (\(placeholders))"
            }
            if cutoffMs != nil {
                sql += " AND t_start >= ?"
            }
            sql += " ORDER BY t_start DESC, id DESC LIMIT ?;"

            guard let stmt = prepare(db, sql: sql) else { return [] }
            defer { sqlite3_finalize(stmt) }

            var bindIdx: Int32 = 1
            bindText(stmt, index: bindIdx, value: likePattern)
            bindIdx += 1
            bindText(stmt, index: bindIdx, value: likePattern)
            bindIdx += 1
            if let allowedChatRawNames {
                for rawName in allowedChatRawNames {
                    bindText(stmt, index: bindIdx, value: rawName)
                    bindIdx += 1
                }
            }
            if let cutoffMs {
                sqlite3_bind_int64(stmt, bindIdx, cutoffMs)
                bindIdx += 1
            }
            sqlite3_bind_int64(stmt, bindIdx, Int64(limit))

            struct RawMatch {
                var id: String
                var rawSessionName: String
                var timestampMs: Int64
                var message: ChatMessage
            }

            var matches: [RawMatch] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let rowID = columnText(stmt, index: 0),
                      let rawSession = columnText(stmt, index: 1),
                      let msg = parseMessageRow(stmt: stmt, idCol: 0, tsCol: 2, actorCol: 3, bodyCol: 4, eventJSONCol: 5)
                else { continue }
                let ts = sqlite3_column_int64(stmt, 2)
                matches.append(RawMatch(id: rowID, rawSessionName: rawSession, timestampMs: ts, message: msg))
            }

            guard !matches.isEmpty else { return [] }

            // Group all known raw session names by canonical key once so context lookups include normalized variants
            let allRawNames = fetchDistinctSessionNames(db: db, includeLocalOnly: includeLocalOnly)
            var variantsByKey: [String: [String]] = [:]
            for raw in allRawNames {
                variantsByKey[Self.canonicalSessionKey(raw), default: []].append(raw)
            }

            let dbURL = URL(fileURLWithPath: databasePath)
            var hits: [ChatSearchHit] = []
            for m in matches {
                let normTitle = Self.canonicalSessionTitle(m.rawSessionName)
                let key = Self.canonicalSessionKey(m.rawSessionName)
                let sessionVariants = variantsByKey[key] ?? [m.rawSessionName]

                let before: [ChatMessage]
                let after: [ChatMessage]
                if safeWindow > 0 {
                    before = fetchContextNeighbors(
                        db: db,
                        sessionVariants: sessionVariants,
                        includeLocalOnly: includeLocalOnly,
                        anchorTimestampMs: m.timestampMs,
                        anchorID: m.id,
                        direction: .before,
                        window: safeWindow
                    )
                    after = fetchContextNeighbors(
                        db: db,
                        sessionVariants: sessionVariants,
                        includeLocalOnly: includeLocalOnly,
                        anchorTimestampMs: m.timestampMs,
                        anchorID: m.id,
                        direction: .after,
                        window: safeWindow
                    )
                } else {
                    before = []
                    after = []
                }

                hits.append(
                    ChatSearchHit(
                        chatTitle: normTitle,
                        origin: .rawMemoryHub,
                        fileURL: dbURL,
                        match: m.message,
                        contextBefore: before,
                        contextAfter: after
                    )
                )
            }
            return hits
        } ?? []
    }

    // MARK: - Private SQLite Helpers

    private enum ContextDirection {
        case before
        case after
    }

    private func fetchContextNeighbors(
        db: OpaquePointer,
        sessionVariants: [String],
        includeLocalOnly: Bool,
        anchorTimestampMs: Int64,
        anchorID: String,
        direction: ContextDirection,
        window: Int
    ) -> [ChatMessage] {
        guard window > 0, !sessionVariants.isEmpty else { return [] }
        let privacySQL = Self.privacyClauseSQL(includeLocalOnly: includeLocalOnly)
        let placeholders = Array(repeating: "?", count: sessionVariants.count).joined(separator: ", ")

        let comparator: String
        let orderClause: String
        switch direction {
        case .before:
            comparator = "(t_start < ? OR (t_start = ? AND id < ?))"
            orderClause = "ORDER BY t_start DESC, id DESC"
        case .after:
            comparator = "(t_start > ? OR (t_start = ? AND id > ?))"
            orderClause = "ORDER BY t_start ASC, id ASC"
        }

        let sql = """
            SELECT id, t_start, actor, body_text, event_json
            FROM raw_events
            WHERE \(Self.baseFilterSQL)
              AND \(privacySQL)
              AND \(Self.sessionNameExprSQL) IN (\(placeholders))
              AND \(comparator)
            \(orderClause)
            LIMIT ?;
            """
        guard let stmt = prepare(db, sql: sql) else { return [] }
        defer { sqlite3_finalize(stmt) }

        var bindIdx: Int32 = 1
        for rawName in sessionVariants {
            bindText(stmt, index: bindIdx, value: rawName)
            bindIdx += 1
        }
        sqlite3_bind_int64(stmt, bindIdx, anchorTimestampMs)
        bindIdx += 1
        sqlite3_bind_int64(stmt, bindIdx, anchorTimestampMs)
        bindIdx += 1
        bindText(stmt, index: bindIdx, value: anchorID)
        bindIdx += 1
        sqlite3_bind_int64(stmt, bindIdx, Int64(window))

        var rows: [ChatMessage] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let msg = parseMessageRow(stmt: stmt, idCol: 0, tsCol: 1, actorCol: 2, bodyCol: 3, eventJSONCol: 4) {
                rows.append(msg)
            }
        }
        return direction == .before ? rows.reversed() : rows
    }

    private func withReadOnlyDB<T>(_ body: (OpaquePointer) -> T) -> T? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: databasePath, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(databasePath, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }

        sqlite3_busy_timeout(db, 2000)
        _ = sqlite3_exec(db, "PRAGMA query_only = ON;", nil, nil, nil)
        return body(db)
    }

    private func hasRawEventsTable(_ db: OpaquePointer) -> Bool {
        let sql = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'raw_events' LIMIT 1;"
        guard let stmt = prepare(db, sql: sql) else { return false }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private func fetchDistinctSessionNames(db: OpaquePointer, includeLocalOnly: Bool) -> [String] {
        let privacySQL = Self.privacyClauseSQL(includeLocalOnly: includeLocalOnly)
        let sql = """
            SELECT DISTINCT \(Self.sessionNameExprSQL) AS sess_name
            FROM raw_events
            WHERE \(Self.baseFilterSQL) AND \(privacySQL);
            """
        guard let stmt = prepare(db, sql: sql) else { return [] }
        defer { sqlite3_finalize(stmt) }
        var names: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let name = columnText(stmt, index: 0), !name.isEmpty {
                names.append(name)
            }
        }
        return names
    }

    private func resolveRawSessionNames(
        db: OpaquePointer,
        matchingTitle target: String,
        includeLocalOnly: Bool,
        substringFallback: Bool
    ) -> [String] {
        let allRaw = fetchDistinctSessionNames(db: db, includeLocalOnly: includeLocalOnly)
        let targetLower = target.lowercased()
        let targetKey = Self.canonicalSessionKey(target)
        let targetSlug = TextSanitizer.safeFileSlug(for: target).lowercased()

        let exactOrNorm = allRaw.filter { raw in
            raw.lowercased() == targetLower
                || Self.canonicalSessionKey(raw) == targetKey
                || TextSanitizer.safeFileSlug(for: raw).lowercased() == targetSlug
        }
        if !exactOrNorm.isEmpty || !substringFallback {
            return exactOrNorm
        }
        return allRaw.filter { raw in
            raw.lowercased().contains(targetLower)
                || Self.canonicalSessionTitle(raw).lowercased().contains(targetLower)
        }
    }

    private func prepare(_ db: OpaquePointer, sql: String) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            return nil
        }
        return stmt
    }

    private func bindText(_ stmt: OpaquePointer, index: Int32, value: String) {
        _ = value.withCString { cstr in
            sqlite3_bind_text(stmt, index, cstr, -1, Self.sqliteTransient)
        }
    }

    private func columnText(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, index) else {
            return nil
        }
        return String(cString: ptr)
    }

    private func parseMessageRow(
        stmt: OpaquePointer,
        idCol: Int32,
        tsCol: Int32,
        actorCol: Int32,
        bodyCol: Int32,
        eventJSONCol: Int32
    ) -> ChatMessage? {
        let rowID = columnText(stmt, index: idCol)
        let tsMs = sqlite3_column_int64(stmt, tsCol)
        let rawActor = (columnText(stmt, index: actorCol) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawBody = (columnText(stmt, index: bodyCol) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let eventJSON = columnText(stmt, index: eventJSONCol)

        let parsedMeta = Self.parseEventJSONMeta(eventJSON)
        let body = rawBody.isEmpty ? (parsedMeta.contentText ?? "") : rawBody
        guard !body.isEmpty else { return nil }

        let isSelf = parsedMeta.isSelf
            || rawActor.lowercased() == "self"
            || rawActor == "我"
        let sender = isSelf ? "我" : (rawActor.isEmpty ? "对方" : rawActor)
        let side: BubbleSide = isSelf ? .selfUser : .peer
        let timeLabel = Self.formatTimestampMs(tsMs)
        let sharedURL = parsedMeta.url ?? TextSanitizer.extractFirstURL(from: body)

        return ChatMessage(
            id: rowID,
            sender: sender,
            side: side,
            text: body,
            timestampMs: tsMs,
            timeLabel: timeLabel,
            sharedURL: sharedURL
        )
    }

    private struct EventJSONMeta {
        var isSelf: Bool = false
        var contentText: String? = nil
        var url: String? = nil
    }

    private static func parseEventJSONMeta(_ rawJSON: String?) -> EventJSONMeta {
        guard let rawJSON, !rawJSON.isEmpty,
              let data = rawJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return EventJSONMeta()
        }
        var meta = EventJSONMeta()
        if let context = dict["context"] as? [String: Any] {
            if let b = context["is_self"] as? Bool {
                meta.isSelf = b
            } else if let n = context["is_self"] as? Int {
                meta.isSelf = (n != 0)
            } else if let s = context["is_self"] as? String {
                meta.isSelf = ["1", "true", "yes"].contains(s.lowercased())
            }
        }
        if let content = dict["content"] as? [String: Any] {
            if let text = content["text"] as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { meta.contentText = trimmed }
            }
            if let url = content["url"] as? String {
                let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { meta.url = trimmed }
            }
        }
        return meta
    }

    private static func privacyClauseSQL(includeLocalOnly: Bool) -> String {
        if includeLocalOnly {
            return "privacy_tier IN ('shareable', 'redacted', 'local_only')"
        }
        return "privacy_tier IN ('shareable', 'redacted')"
    }

    private static func canonicalSessionTitle(_ raw: String) -> String {
        let norm = TextSanitizer.normalizeTitle(raw)
        if !norm.isEmpty { return norm }
        let single = TextSanitizer.singleLine(raw)
        return single.isEmpty ? "未命名微信会话" : single
    }

    private static func canonicalSessionKey(_ raw: String) -> String {
        canonicalSessionTitle(raw).lowercased()
    }

    private static func escapeLikePattern(_ query: String) -> String {
        query
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    private static func buildPreview(actor: String, body: String, eventJSON: String?) -> String? {
        let meta = parseEventJSONMeta(eventJSON)
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveBody = text.isEmpty ? (meta.contentText ?? "") : text
        guard !effectiveBody.isEmpty else { return nil }
        let isSelf = meta.isSelf || actor.lowercased() == "self" || actor == "我"
        let sender = isSelf ? "我" : (actor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "对方" : actor.trimmingCharacters(in: .whitespacesAndNewlines))
        let oneLine = TextSanitizer.singleLine(effectiveBody)
        return "\(sender): \(String(oneLine.prefix(48)))"
    }

    public static func formatTimestampMs(_ ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(ms) / 1000.0)
        return formatterLock.withLock { localTimeFormatter.string(from: date) }
    }
}
