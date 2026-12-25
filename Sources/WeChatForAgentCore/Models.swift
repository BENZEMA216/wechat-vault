import CoreGraphics
import Foundation

public enum ChatSource: String, Codable, CaseIterable, Sendable {
    case ambientOCR = "ambient_ocr"
    case ambientNotif = "ambient_notif"
    case ocrScroll = "ocr_scroll"
    case ocrAutoScroll = "ocr_auto_scroll"
    case clipboardPaste = "clipboard_paste"
    case fileImport = "file_import"

    public var displayName: String {
        switch self {
        case .ambientOCR: return "浏览收录"
        case .ambientNotif: return "通知收录"
        case .ocrScroll: return "抓屏"
        case .ocrAutoScroll: return "自动滚屏"
        case .clipboardPaste: return "剪贴板"
        case .fileImport: return "文件导入"
        }
    }

    public var badgeSymbol: String {
        switch self {
        case .ambientOCR: return "eye"
        case .ambientNotif: return "bell.badge"
        case .ocrScroll: return "viewfinder"
        case .ocrAutoScroll: return "arrow.up.and.down.text.horizontal"
        case .clipboardPaste: return "doc.on.clipboard"
        case .fileImport: return "tray.and.arrow.down"
        }
    }
}

public enum BubbleSide: String, Codable, Sendable {
    case selfUser = "self"
    case peer = "peer"
    case system = "system"
}

public struct ChatMessage: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var sender: String
    public var side: BubbleSide
    public var text: String
    public var timestampMs: Int64?
    public var timeLabel: String?
    public var quoteText: String?
    public var sharedURL: String?
    public var isGapMarker: Bool
    public var replyToId: String?
    public var recalled: Bool

    public init(
        id: String? = nil,
        sender: String,
        side: BubbleSide,
        text: String,
        timestampMs: Int64? = nil,
        timeLabel: String? = nil,
        quoteText: String? = nil,
        sharedURL: String? = nil,
        isGapMarker: Bool = false,
        replyToId: String? = nil,
        recalled: Bool = false
    ) {
        self.sender = sender
        self.side = side
        self.text = text
        self.timestampMs = timestampMs
        self.timeLabel = timeLabel
        self.quoteText = quoteText
        self.sharedURL = sharedURL
        self.isGapMarker = isGapMarker
        self.replyToId = replyToId
        self.recalled = recalled
        if let id, !id.isEmpty {
            self.id = id
        } else {
            let norm = TextSanitizer.normalizeForDedup(text)
            let rawKey = "\(side.rawValue)|\(sender.lowercased())|\(timeLabel ?? "")|\(norm)"
            self.id = "msg_" + TextSanitizer.sha256Prefix(rawKey, length: 16)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, sender, side, text, timestampMs, timeLabel, quoteText, sharedURL, isGapMarker, replyToId, recalled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.sender = try c.decode(String.self, forKey: .sender)
        self.side = try c.decode(BubbleSide.self, forKey: .side)
        self.text = try c.decode(String.self, forKey: .text)
        self.timestampMs = try c.decodeIfPresent(Int64.self, forKey: .timestampMs)
        self.timeLabel = try c.decodeIfPresent(String.self, forKey: .timeLabel)
        self.quoteText = try c.decodeIfPresent(String.self, forKey: .quoteText)
        self.sharedURL = try c.decodeIfPresent(String.self, forKey: .sharedURL)
        self.isGapMarker = try c.decodeIfPresent(Bool.self, forKey: .isGapMarker) ?? false
        self.replyToId = try c.decodeIfPresent(String.self, forKey: .replyToId)
        self.recalled = try c.decodeIfPresent(Bool.self, forKey: .recalled) ?? false
    }
}

public enum CapturedBubbleKind: String, Codable, Equatable, Sendable {
    case text
    case linkCard
    case image
}

/// Shared entropy-gated perceptual dHash matcher so low-entropy solid/diagram hashes never collide.
public enum PerceptualHash: Sendable {
    public static func hasUsableEntropy(_ hash: UInt64) -> Bool {
        let ones = hash.nonzeroBitCount
        return ones >= 6 && ones <= 58
    }

    public static func matches(_ a: UInt64, _ b: UInt64, maxHamming: Int = 6) -> Bool {
        guard hasUsableEntropy(a), hasUsableEntropy(b) else { return false }
        return (a ^ b).nonzeroBitCount <= maxHamming
    }
}

public struct CapturedBubble: Equatable, Sendable {
    public var side: BubbleSide
    public var senderLabel: String?
    public var text: String
    public var timeLabel: String?
    public var isGreen: Bool
    public var isTopClipped: Bool
    public var isBottomClipped: Bool
    public var kind: CapturedBubbleKind
    public var sharedURL: String?
    public var mediaPath: String?
    public var mediaHash: UInt64?
    public var isOriginalMedia: Bool
    /// Normalized Quartz top-left `[0...1]` rect inside the WeChat window (used at capture time for Plan B enrichment).
    public var windowNormalizedRect: CGRect?

    public init(
        side: BubbleSide,
        senderLabel: String? = nil,
        text: String,
        timeLabel: String? = nil,
        isGreen: Bool = false,
        isTopClipped: Bool = false,
        isBottomClipped: Bool = false,
        kind: CapturedBubbleKind = .text,
        sharedURL: String? = nil,
        mediaPath: String? = nil,
        mediaHash: UInt64? = nil,
        isOriginalMedia: Bool = false,
        windowNormalizedRect: CGRect? = nil
    ) {
        self.side = side
        self.senderLabel = senderLabel
        self.text = text
        self.timeLabel = timeLabel
        self.isGreen = isGreen
        self.isTopClipped = isTopClipped
        self.isBottomClipped = isBottomClipped
        self.kind = kind
        self.sharedURL = sharedURL
        self.mediaPath = mediaPath
        self.mediaHash = mediaHash
        self.isOriginalMedia = isOriginalMedia
        self.windowNormalizedRect = windowNormalizedRect
    }
}

public struct ChatSessionDraft: Equatable, Sendable {
    public var title: String
    public var isGroup: Bool
    public var source: ChatSource
    public var messages: [ChatMessage]
    public var exportedAt: Date
    public var gapCount: Int
    public var sourceDetail: String?
    /// Optional stable opaque session key preserved when editing/re-saving an existing redacted archive.
    public var sessionKey: String?

    public init(
        title: String,
        isGroup: Bool,
        source: ChatSource,
        messages: [ChatMessage],
        exportedAt: Date = Date(),
        gapCount: Int = 0,
        sourceDetail: String? = nil,
        sessionKey: String? = nil
    ) {
        self.title = title
        self.isGroup = isGroup
        self.source = source
        self.messages = messages
        self.exportedAt = exportedAt
        self.gapCount = gapCount
        self.sourceDetail = sourceDetail
        self.sessionKey = sessionKey
    }

    public var nonGapMessageCount: Int {
        messages.filter { !$0.isGapMarker }.count
    }
}

public struct RedactionOptions: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var redactPhone: Bool
    public var redactEmail: Bool
    public var redactIDCard: Bool
    public var redactBankCard: Bool
    public var redactAPIKeys: Bool

    public init(
        enabled: Bool = false,
        redactPhone: Bool = true,
        redactEmail: Bool = true,
        redactIDCard: Bool = true,
        redactBankCard: Bool = true,
        redactAPIKeys: Bool = true
    ) {
        self.enabled = enabled
        self.redactPhone = redactPhone
        self.redactEmail = redactEmail
        self.redactIDCard = redactIDCard
        self.redactBankCard = redactBankCard
        self.redactAPIKeys = redactAPIKeys
    }

    public static let allEnabled = RedactionOptions(enabled: true)
    public static let disabled = RedactionOptions(enabled: false)

    /// Sorted list of redaction category keys enforced by this policy (`[]` when `enabled == false`).
    public var activeCategoryKeys: [String] {
        guard enabled else { return [] }
        var keys: [String] = []
        if redactAPIKeys { keys.append("api_key") }
        if redactBankCard { keys.append("bank") }
        if redactEmail { keys.append("email") }
        if redactIDCard { keys.append("id_card") }
        if redactPhone { keys.append("phone") }
        return keys
    }
}

public enum DataSourceOrigin: String, Codable, CaseIterable, Sendable {
    case localArchive = "local_archive"
    case rawMemoryHub = "raw_memory_hub"
    case externalFolder = "external_folder"

    public var displayName: String {
        switch self {
        case .localArchive: return "本地归档"
        case .rawMemoryHub: return "Raw Memory"
        case .externalFolder: return "外部目录"
        }
    }
}

public enum DeliveryAction: String, Codable, CaseIterable, Identifiable, Sendable {
    case clipboardOnly = "clipboard_only"
    case codexFileRef = "codex_file_ref"
    case codexDeepLink = "codex_deep_link"

    public var id: String { rawValue }

    public var displayLabel: String {
        switch self {
        case .clipboardOnly: return "仅复制到剪贴板（不切窗口）"
        case .codexFileRef: return "复制 @路径给 Codex"
        case .codexDeepLink: return "直接发送到 Codex（Deep Link）"
        }
    }
}

public struct RedactionStats: Codable, Equatable, Sendable {
    public var phones: Int = 0
    public var emails: Int = 0
    public var idCards: Int = 0
    public var bankCards: Int = 0
    public var apiKeys: Int = 0

    public var total: Int {
        phones + emails + idCards + bankCards + apiKeys
    }

    public init(phones: Int = 0, emails: Int = 0, idCards: Int = 0, bankCards: Int = 0, apiKeys: Int = 0) {
        self.phones = phones
        self.emails = emails
        self.idCards = idCards
        self.bankCards = bankCards
        self.apiKeys = apiKeys
    }
}

public struct ExportedChatSummary: Identifiable, Codable, Equatable, Sendable {
    public var id: String {
        if let externalKey, !externalKey.isEmpty {
            return "\(origin.rawValue):\(externalKey)"
        }
        return fileURL.path
    }
    public var title: String
    public var fileURL: URL
    public var relativePath: String
    public var messageCount: Int
    public var source: ChatSource
    public var isGroup: Bool
    public var redacted: Bool
    public var exportedAt: Date
    public var dateRange: String?
    public var latestPreview: String?
    public var origin: DataSourceOrigin
    public var externalKey: String?
    /// Sorted redaction category keys applied when this archive was written (nil on legacy files).
    public var redactedCategories: [String]?
    /// Stable opaque session hash computed from the canonical raw chat title so distinct chats
    /// whose redacted titles collide (e.g. `[EMAIL_1]`) never merge into one file.
    public var sessionKey: String?

    public init(
        title: String,
        fileURL: URL,
        relativePath: String,
        messageCount: Int,
        source: ChatSource,
        isGroup: Bool,
        redacted: Bool,
        exportedAt: Date,
        dateRange: String?,
        latestPreview: String? = nil,
        origin: DataSourceOrigin = .localArchive,
        externalKey: String? = nil,
        redactedCategories: [String]? = nil,
        sessionKey: String? = nil
    ) {
        self.title = title
        self.fileURL = fileURL
        self.relativePath = relativePath
        self.messageCount = messageCount
        self.source = source
        self.isGroup = isGroup
        self.redacted = redacted
        self.exportedAt = exportedAt
        self.dateRange = dateRange
        self.latestPreview = latestPreview
        self.origin = origin
        self.externalKey = externalKey
        self.redactedCategories = redactedCategories
        self.sessionKey = sessionKey
    }

    /// Fail-closed check: returns `true` ONLY when this archived file provably satisfies every
    /// category currently enabled in `options` (never trusting a legacy boolean `redacted: true`
    /// after the user tightens redaction categories).
    public func satisfiesRedaction(_ options: RedactionOptions) -> Bool {
        guard options.enabled else { return true }
        let required = options.activeCategoryKeys
        if required.isEmpty { return true }
        guard let recorded = redactedCategories else { return false }
        let covered = Set(recorded)
        return required.allSatisfy { covered.contains($0) }
    }
}

public struct ExportResult: Equatable, Sendable {
    public var summary: ExportedChatSummary
    public var markdown: String
    public var exportedDraft: ChatSessionDraft
    /// Complete merged & placeholder-aligned draft on disk (equals `exportedDraft` when not merged).
    public var mergedDraft: ChatSessionDraft?
    public var newlyAddedMessages: [ChatMessage]
    public var addedCount: Int
    public var mergedWithExisting: Bool
    public var redactionStats: RedactionStats

    public init(
        summary: ExportedChatSummary,
        markdown: String,
        exportedDraft: ChatSessionDraft,
        mergedDraft: ChatSessionDraft? = nil,
        newlyAddedMessages: [ChatMessage] = [],
        addedCount: Int,
        mergedWithExisting: Bool,
        redactionStats: RedactionStats
    ) {
        self.summary = summary
        self.markdown = markdown
        self.exportedDraft = exportedDraft
        self.mergedDraft = mergedDraft
        self.newlyAddedMessages = newlyAddedMessages
        self.addedCount = addedCount
        self.mergedWithExisting = mergedWithExisting
        self.redactionStats = redactionStats
    }
}

public enum ClipboardOutputMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case compactText = "compact_text"
    case codexFileRef = "codex_file_ref"

    public var id: String { rawValue }

    public var displayLabel: String {
        switch self {
        case .compactText: return "直接复制正文"
        case .codexFileRef: return "复制 @路径"
        }
    }
}

public enum CaptureScopeMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case allExceptExcluded = "all_except_excluded"
    case whitelistOnly = "whitelist_only"

    public var id: String { rawValue }

    public var displayLabel: String {
        switch self {
        case .allExceptExcluded: return "自动收录所有聊过的会话（可屏蔽私密聊天）"
        case .whitelistOnly: return "仅收录指定会话（白名单模式）"
        }
    }
}

public enum CopyMessageScope: String, Codable, CaseIterable, Identifiable, Sendable {
    case last30 = "last_30"
    case last50 = "last_50"
    case last100 = "last_100"
    case today = "today"
    case last7Days = "last_7d"
    case all = "all"

    public var id: String { rawValue }

    public var displayLabel: String {
        switch self {
        case .last30: return "最近 30 条"
        case .last50: return "最近 50 条"
        case .last100: return "最近 100 条"
        case .today: return "今日"
        case .last7Days: return "近 7 天"
        case .all: return "全部"
        }
    }

    public var shortLabel: String {
        switch self {
        case .last30: return "30 条"
        case .last50: return "50 条"
        case .last100: return "100 条"
        case .today: return "今日"
        case .last7Days: return "7 天"
        case .all: return "全部"
        }
    }

    /// Compact label without spaces for narrow segmented controls.
    public var compactLabel: String {
        switch self {
        case .last30: return "30条"
        case .last50: return "50条"
        case .last100: return "100条"
        case .today: return "今日"
        case .last7Days: return "7天"
        case .all: return "全部"
        }
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var exportDirectoryPath: String
    public var defaultRedaction: RedactionOptions
    public var selfNames: [String]
    public var ambientEnabled: Bool
    public var ambientOCREnabled: Bool
    public var ambientNotifEnabled: Bool
    public var captureScopeMode: CaptureScopeMode
    public var watchedTitles: [String]
    public var excludedTitles: [String]
    /// Opaque `session_key` hashes (SHA-256 of canonical raw chat titles) for excluded chats so
    /// excluding a redacted archive (`[EMAIL_1]`) permanently blocks the underlying raw chat too.
    public var excludedSessionKeys: [String]
    public var quickCopyScope: CopyMessageScope
    public var clipboardOutputMode: ClipboardOutputMode
    public var playCompletionSound: Bool
    public var mergeExistingSession: Bool
    public var rawMemorySyncEnabled: Bool
    public var rawMemoryEndpoint: String
    public var companionDockEnabled: Bool
    public var clipboardAutoWatchEnabled: Bool
    public var clipboardAutoArchiveEnabled: Bool
    public var rawMemoryHubEnabled: Bool
    public var rawMemoryHubPath: String
    public var rawMemoryIncludeLocalOnly: Bool
    public var externalSourceDirs: [String]
    public var defaultDeliveryAction: DeliveryAction
    /// Plan A: crop & attach visible chat image/screenshot bubbles during explicit session copy.
    public var captureImagesInOCR: Bool
    /// Plan B: use Accessibility right-click copy during explicit session copy to extract true card URLs & original images.
    public var enrichLinksAndOriginalMedia: Bool

    public init(
        exportDirectoryPath: String = AppSettings.defaultExportDirectoryPath(),
        defaultRedaction: RedactionOptions = .disabled,
        selfNames: [String] = [],
        ambientEnabled: Bool = true,
        ambientOCREnabled: Bool = true,
        ambientNotifEnabled: Bool = true,
        captureScopeMode: CaptureScopeMode = .allExceptExcluded,
        watchedTitles: [String] = [],
        excludedTitles: [String] = [],
        excludedSessionKeys: [String] = [],
        quickCopyScope: CopyMessageScope = .last30,
        clipboardOutputMode: ClipboardOutputMode = .compactText,
        playCompletionSound: Bool = true,
        mergeExistingSession: Bool = true,
        rawMemorySyncEnabled: Bool = false,
        rawMemoryEndpoint: String = "http://127.0.0.1:8765",
        companionDockEnabled: Bool = true,
        clipboardAutoWatchEnabled: Bool = true,
        clipboardAutoArchiveEnabled: Bool = true,
        rawMemoryHubEnabled: Bool = true,
        rawMemoryHubPath: String = AppSettings.defaultRawMemoryHubPath(),
        rawMemoryIncludeLocalOnly: Bool = false,
        externalSourceDirs: [String] = [],
        defaultDeliveryAction: DeliveryAction = .clipboardOnly,
        captureImagesInOCR: Bool = true,
        enrichLinksAndOriginalMedia: Bool = true
    ) {
        self.exportDirectoryPath = exportDirectoryPath
        self.defaultRedaction = defaultRedaction
        self.selfNames = selfNames
        self.ambientEnabled = ambientEnabled
        self.ambientOCREnabled = ambientOCREnabled
        self.ambientNotifEnabled = ambientNotifEnabled
        self.captureScopeMode = captureScopeMode
        self.watchedTitles = watchedTitles
        self.excludedTitles = excludedTitles
        self.excludedSessionKeys = excludedSessionKeys
        self.quickCopyScope = quickCopyScope
        self.clipboardOutputMode = clipboardOutputMode
        self.playCompletionSound = playCompletionSound
        self.mergeExistingSession = mergeExistingSession
        self.rawMemorySyncEnabled = rawMemorySyncEnabled
        self.rawMemoryEndpoint = rawMemoryEndpoint
        self.companionDockEnabled = companionDockEnabled
        self.clipboardAutoWatchEnabled = clipboardAutoWatchEnabled
        self.clipboardAutoArchiveEnabled = clipboardAutoArchiveEnabled
        self.rawMemoryHubEnabled = rawMemoryHubEnabled
        self.rawMemoryHubPath = rawMemoryHubPath
        self.rawMemoryIncludeLocalOnly = rawMemoryIncludeLocalOnly
        self.externalSourceDirs = externalSourceDirs
        self.defaultDeliveryAction = defaultDeliveryAction
        self.captureImagesInOCR = captureImagesInOCR
        self.enrichLinksAndOriginalMedia = enrichLinksAndOriginalMedia
    }

    private enum CodingKeys: String, CodingKey {
        case exportDirectoryPath, defaultRedaction, selfNames
        case ambientEnabled, ambientOCREnabled, ambientNotifEnabled
        case captureScopeMode, watchedTitles, excludedTitles, excludedSessionKeys, quickCopyScope
        case clipboardOutputMode, playCompletionSound, mergeExistingSession
        case rawMemorySyncEnabled, rawMemoryEndpoint
        case companionDockEnabled, clipboardAutoWatchEnabled, clipboardAutoArchiveEnabled
        case rawMemoryHubEnabled, rawMemoryHubPath, rawMemoryIncludeLocalOnly
        case externalSourceDirs, defaultDeliveryAction
        case captureImagesInOCR, enrichLinksAndOriginalMedia
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.exportDirectoryPath = try c.decodeIfPresent(String.self, forKey: .exportDirectoryPath) ?? AppSettings.defaultExportDirectoryPath()
        self.defaultRedaction = try c.decodeIfPresent(RedactionOptions.self, forKey: .defaultRedaction) ?? .disabled
        self.selfNames = try c.decodeIfPresent([String].self, forKey: .selfNames) ?? []
        self.ambientEnabled = try c.decodeIfPresent(Bool.self, forKey: .ambientEnabled) ?? true
        self.ambientOCREnabled = try c.decodeIfPresent(Bool.self, forKey: .ambientOCREnabled) ?? true
        self.ambientNotifEnabled = try c.decodeIfPresent(Bool.self, forKey: .ambientNotifEnabled) ?? true
        self.captureScopeMode = try c.decodeIfPresent(CaptureScopeMode.self, forKey: .captureScopeMode) ?? .allExceptExcluded
        self.watchedTitles = try c.decodeIfPresent([String].self, forKey: .watchedTitles) ?? []
        self.excludedTitles = try c.decodeIfPresent([String].self, forKey: .excludedTitles) ?? []
        self.excludedSessionKeys = try c.decodeIfPresent([String].self, forKey: .excludedSessionKeys) ?? []
        self.quickCopyScope = try c.decodeIfPresent(CopyMessageScope.self, forKey: .quickCopyScope) ?? .last30
        self.clipboardOutputMode = try c.decodeIfPresent(ClipboardOutputMode.self, forKey: .clipboardOutputMode) ?? .compactText
        self.playCompletionSound = try c.decodeIfPresent(Bool.self, forKey: .playCompletionSound) ?? true
        self.mergeExistingSession = try c.decodeIfPresent(Bool.self, forKey: .mergeExistingSession) ?? true
        self.rawMemorySyncEnabled = try c.decodeIfPresent(Bool.self, forKey: .rawMemorySyncEnabled) ?? false
        self.rawMemoryEndpoint = try c.decodeIfPresent(String.self, forKey: .rawMemoryEndpoint) ?? "http://127.0.0.1:8765"
        self.companionDockEnabled = try c.decodeIfPresent(Bool.self, forKey: .companionDockEnabled) ?? true
        self.clipboardAutoWatchEnabled = try c.decodeIfPresent(Bool.self, forKey: .clipboardAutoWatchEnabled) ?? true
        self.clipboardAutoArchiveEnabled = try c.decodeIfPresent(Bool.self, forKey: .clipboardAutoArchiveEnabled) ?? true
        self.rawMemoryHubEnabled = try c.decodeIfPresent(Bool.self, forKey: .rawMemoryHubEnabled) ?? true
        self.rawMemoryHubPath = try c.decodeIfPresent(String.self, forKey: .rawMemoryHubPath) ?? AppSettings.defaultRawMemoryHubPath()
        self.rawMemoryIncludeLocalOnly = try c.decodeIfPresent(Bool.self, forKey: .rawMemoryIncludeLocalOnly) ?? false
        self.externalSourceDirs = try c.decodeIfPresent([String].self, forKey: .externalSourceDirs) ?? []
        self.defaultDeliveryAction = try c.decodeIfPresent(DeliveryAction.self, forKey: .defaultDeliveryAction) ?? .clipboardOnly
        self.captureImagesInOCR = try c.decodeIfPresent(Bool.self, forKey: .captureImagesInOCR) ?? true
        self.enrichLinksAndOriginalMedia = try c.decodeIfPresent(Bool.self, forKey: .enrichLinksAndOriginalMedia) ?? true
    }

    /// Unified exclusion check matching raw title, sanitized slug, OR opaque `session_key`
    /// (preventing redacted `[EMAIL_1]` archives from resurrecting under their raw title).
    public func isSessionExcluded(title rawTitle: String, sessionKey: String? = nil) -> Bool {
        let computedKey = MarkdownExporter.computeSessionKey(forRawTitle: rawTitle)
        if let sk = sessionKey, !sk.isEmpty, excludedSessionKeys.contains(sk) {
            return true
        }
        if !computedKey.isEmpty, excludedSessionKeys.contains(computedKey) {
            return true
        }
        let norm = TextSanitizer.normalizeTitle(rawTitle).lowercased()
        let slug = TextSanitizer.safeFileSlug(for: rawTitle).lowercased()
        guard !norm.isEmpty else { return false }
        return excludedTitles.contains { entry in
            let entryNorm = TextSanitizer.normalizeTitle(entry).lowercased()
            let entrySlug = TextSanitizer.safeFileSlug(for: entry).lowercased()
            return (!entryNorm.isEmpty && entryNorm == norm) || (!entrySlug.isEmpty && entrySlug == slug)
        }
    }

    /// Evaluates whether a WeChat session title is eligible for passive ambient collection.
    public func allowsAmbientCapture(forTitle rawTitle: String) -> Bool {
        guard ambientEnabled else { return false }
        let norm = TextSanitizer.normalizeTitle(rawTitle).lowercased()
        let slug = TextSanitizer.safeFileSlug(for: rawTitle).lowercased()
        guard !norm.isEmpty else { return false }
        if isSessionExcluded(title: rawTitle) { return false }

        switch captureScopeMode {
        case .allExceptExcluded:
            return true
        case .whitelistOnly:
            return watchedTitles.contains { entry in
                let entryNorm = TextSanitizer.normalizeTitle(entry).lowercased()
                let entrySlug = TextSanitizer.safeFileSlug(for: entry).lowercased()
                return entryNorm == norm || entrySlug == slug
            }
        }
    }

    public static func defaultExportDirectoryPath(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        homeDirectory
            .appendingPathComponent("RawContext", isDirectory: true)
            .appendingPathComponent("WeChat", isDirectory: true)
            .path
    }

    public static func defaultRawMemoryHubPath(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        homeDirectory
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("share", isDirectory: true)
            .appendingPathComponent("context-hub-v2", isDirectory: true)
            .appendingPathComponent("hub.sqlite3")
            .path
    }

    public var exportDirectoryURL: URL {
        URL(fileURLWithPath: (exportDirectoryPath as NSString).expandingTildeInPath, isDirectory: true)
    }

    public var rawMemoryHubURL: URL {
        URL(fileURLWithPath: (rawMemoryHubPath as NSString).expandingTildeInPath)
    }

    public var displayExportPath: String {
        Self.abbreviateHomePath(exportDirectoryPath)
    }

    public var displayRawMemoryHubPath: String {
        Self.abbreviateHomePath(rawMemoryHubPath)
    }

    private static func abbreviateHomePath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home {
            return "~"
        }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
