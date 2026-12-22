import Foundation
import WeChatForAgentCore

/// Classification of a row discovered in WeChat's left session sidebar.
public enum SidebarSessionKind: String, Codable, CaseIterable, Sendable {
    case chat = "chat"
    case fileTransfer = "file_transfer"
    case systemAccount = "system_account"

    public var displayName: String {
        switch self {
        case .chat: return "聊天会话"
        case .fileTransfer: return "文件传输助手"
        case .systemAccount: return "系统/服务号"
        }
    }
}

/// Lifecycle state of a single session inside a full-export job checkpoint.
public enum VaultSessionStatus: String, Codable, CaseIterable, Sendable {
    case pending = "pending"
    case inProgress = "in_progress"
    case completed = "completed"
    case paused = "paused"
    case skipped = "skipped"
    case failed = "failed"

    public var displayName: String {
        switch self {
        case .pending: return "待导出"
        case .inProgress: return "导出中"
        case .completed: return "已完成"
        case .paused: return "已暂停"
        case .skipped: return "已跳过"
        case .failed: return "失败"
        }
    }
}

/// Overall state of the full-vault export orchestrator.
public enum VaultRunState: String, Codable, Equatable, Sendable {
    case idle = "idle"
    case scanning = "scanning"
    case running = "running"
    case paused = "paused"
    case completed = "completed"
    case cancelled = "cancelled"
    case error = "error"

    public var displayName: String {
        switch self {
        case .idle: return "就绪"
        case .scanning: return "正在扫描会话列表"
        case .running: return "正在全量导出"
        case .paused: return "已暂停（已保存断点）"
        case .completed: return "全量导出已完成"
        case .cancelled: return "已停止（已保存进度）"
        case .error: return "发生错误"
        }
    }
}

/// Persistent preferences for WeChat Vault.
public struct VaultSettings: Codable, Equatable, Sendable {
    public var exportDirectoryPath: String
    /// Plan A: automatically crop visible chat image bubbles into `attachments/`.
    public var enablePlanAImageCrop: Bool
    /// Plan B: right-click extract full-resolution original images & real link-card URLs (default ON).
    public var enablePlanBEnrichment: Bool
    /// Generous per-session Plan B action budget so long full-history chats keep enriching media.
    public var maxPlanBActionsPerSession: Int
    /// Automatically skip non-conversation system rows (微信支付 / 服务通知 / 订阅号 / 微信运动 等).
    public var skipSystemAccounts: Bool
    /// Keep 文件传输助手 included even when `skipSystemAccounts` is enabled.
    public var includeFileTransferHelper: Bool
    /// When a chat already reached top in an earlier run, stop early once new messages overlap archived history.
    public var incrementalEarlyStop: Bool
    /// Hold macOS display sleep assertion during unattended full exports.
    public var preventDisplaySleep: Bool
    /// Show a tiny non-activating progress pill in the top-right screen corner while WeChat is frontmost.
    public var showFloatingHUD: Bool
    /// Flush Markdown + JSONL + checkpoint to disk every N upward scroll steps.
    public var checkpointFlushEverySteps: Int
    /// Optional local PII redaction (phone, email, ID card, bank card, API keys).
    public var redaction: RedactionOptions
    /// User-excluded chat titles (never exported).
    public var excludedTitles: [String]
    /// Opaque SHA-256 session keys for excluded chats (protects redacted titles too).
    public var excludedSessionKeys: [String]

    public init(
        exportDirectoryPath: String = AppSettings.defaultExportDirectoryPath(),
        enablePlanAImageCrop: Bool = true,
        enablePlanBEnrichment: Bool = true,
        maxPlanBActionsPerSession: Int = 2000,
        skipSystemAccounts: Bool = true,
        includeFileTransferHelper: Bool = true,
        incrementalEarlyStop: Bool = true,
        preventDisplaySleep: Bool = true,
        showFloatingHUD: Bool = true,
        checkpointFlushEverySteps: Int = 20,
        redaction: RedactionOptions = .disabled,
        excludedTitles: [String] = [],
        excludedSessionKeys: [String] = []
    ) {
        self.exportDirectoryPath = exportDirectoryPath
        self.enablePlanAImageCrop = enablePlanAImageCrop
        self.enablePlanBEnrichment = enablePlanBEnrichment
        self.maxPlanBActionsPerSession = max(16, maxPlanBActionsPerSession)
        self.skipSystemAccounts = skipSystemAccounts
        self.includeFileTransferHelper = includeFileTransferHelper
        self.incrementalEarlyStop = incrementalEarlyStop
        self.preventDisplaySleep = preventDisplaySleep
        self.showFloatingHUD = showFloatingHUD
        self.checkpointFlushEverySteps = max(5, checkpointFlushEverySteps)
        self.redaction = redaction
        self.excludedTitles = excludedTitles
        self.excludedSessionKeys = excludedSessionKeys
    }

    private enum CodingKeys: String, CodingKey {
        case exportDirectoryPath
        case enablePlanAImageCrop
        case enablePlanBEnrichment
        case maxPlanBActionsPerSession
        case skipSystemAccounts
        case includeFileTransferHelper
        case incrementalEarlyStop
        case preventDisplaySleep
        case showFloatingHUD
        case checkpointFlushEverySteps
        case redaction
        case excludedTitles
        case excludedSessionKeys
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.exportDirectoryPath = try c.decodeIfPresent(String.self, forKey: .exportDirectoryPath)
            ?? AppSettings.defaultExportDirectoryPath()
        self.enablePlanAImageCrop = try c.decodeIfPresent(Bool.self, forKey: .enablePlanAImageCrop) ?? true
        self.enablePlanBEnrichment = try c.decodeIfPresent(Bool.self, forKey: .enablePlanBEnrichment) ?? true
        self.maxPlanBActionsPerSession = max(16, try c.decodeIfPresent(Int.self, forKey: .maxPlanBActionsPerSession) ?? 2000)
        self.skipSystemAccounts = try c.decodeIfPresent(Bool.self, forKey: .skipSystemAccounts) ?? true
        self.includeFileTransferHelper = try c.decodeIfPresent(Bool.self, forKey: .includeFileTransferHelper) ?? true
        self.incrementalEarlyStop = try c.decodeIfPresent(Bool.self, forKey: .incrementalEarlyStop) ?? true
        self.preventDisplaySleep = try c.decodeIfPresent(Bool.self, forKey: .preventDisplaySleep) ?? true
        self.showFloatingHUD = try c.decodeIfPresent(Bool.self, forKey: .showFloatingHUD) ?? true
        self.checkpointFlushEverySteps = max(5, try c.decodeIfPresent(Int.self, forKey: .checkpointFlushEverySteps) ?? 20)
        self.redaction = try c.decodeIfPresent(RedactionOptions.self, forKey: .redaction) ?? .disabled
        self.excludedTitles = try c.decodeIfPresent([String].self, forKey: .excludedTitles) ?? []
        self.excludedSessionKeys = try c.decodeIfPresent([String].self, forKey: .excludedSessionKeys) ?? []
    }

    public var exportDirectoryURL: URL {
        URL(fileURLWithPath: (exportDirectoryPath as NSString).expandingTildeInPath, isDirectory: true)
    }

    public var displayExportPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if exportDirectoryPath == home { return "~" }
        if exportDirectoryPath.hasPrefix(home + "/") {
            return "~" + exportDirectoryPath.dropFirst(home.count)
        }
        return exportDirectoryPath
    }

    public func isSessionExcluded(title rawTitle: String, sessionKey: String? = nil) -> Bool {
        if let sk = sessionKey, !sk.isEmpty, excludedSessionKeys.contains(sk) {
            return true
        }
        let trimmed = TextSanitizer.singleLine(rawTitle)
        guard !trimmed.isEmpty else { return false }
        let computedKey = MarkdownExporter.computeSessionKey(forRawTitle: trimmed)
        if !computedKey.isEmpty, excludedSessionKeys.contains(computedKey) {
            return true
        }
        let norm = TextSanitizer.normalizeTitle(trimmed).lowercased()
        let slug = TextSanitizer.safeFileSlug(for: trimmed).lowercased()
        guard !norm.isEmpty else { return false }
        return excludedTitles.contains { entry in
            let entryNorm = TextSanitizer.normalizeTitle(entry).lowercased()
            let entrySlug = TextSanitizer.safeFileSlug(for: entry).lowercased()
            return (!entryNorm.isEmpty && entryNorm == norm) || (!entrySlug.isEmpty && entrySlug == slug)
        }
    }

    /// Converts to `AppSettings` so `ArchiveCoordinator` and `UnifiedWeChatRepository`
    /// interoperate cleanly with `~/RawContext/WeChat/`.
    public func toAppSettings() -> AppSettings {
        AppSettings(
            exportDirectoryPath: exportDirectoryPath,
            defaultRedaction: redaction,
            selfNames: [],
            ambientEnabled: false,
            ambientOCREnabled: false,
            ambientNotifEnabled: false,
            captureScopeMode: .allExceptExcluded,
            watchedTitles: [],
            excludedTitles: excludedTitles,
            excludedSessionKeys: excludedSessionKeys,
            quickCopyScope: .all,
            clipboardOutputMode: .compactText,
            playCompletionSound: true,
            mergeExistingSession: true,
            rawMemorySyncEnabled: false,
            companionDockEnabled: false,
            clipboardAutoWatchEnabled: false,
            clipboardAutoArchiveEnabled: false,
            rawMemoryHubEnabled: false,
            rawMemoryIncludeLocalOnly: false,
            externalSourceDirs: [],
            defaultDeliveryAction: .clipboardOnly,
            captureImagesInOCR: enablePlanAImageCrop,
            enrichLinksAndOriginalMedia: enablePlanBEnrichment
        )
    }
}

/// A single visible chat row detected inside WeChat's left session sidebar.
public struct DiscoveredSidebarRow: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var sessionKey: String
    public var lastTimeLabel: String?
    public var previewSnippet: String?
    public var kind: SidebarSessionKind
    public var avatarHash: UInt64?
    public var isPureEmojiOrUntexted: Bool
    /// Normalized Quartz top-left `[0...1]` Y center inside the full WeChat window (for clicking).
    public var normalizedCenterY: Double
    /// Normalized Quartz top-left `[0...1]` X center inside the sidebar column (for clicking).
    public var normalizedCenterX: Double

    public init(
        id: String,
        title: String,
        sessionKey: String,
        lastTimeLabel: String? = nil,
        previewSnippet: String? = nil,
        kind: SidebarSessionKind,
        avatarHash: UInt64? = nil,
        isPureEmojiOrUntexted: Bool = false,
        normalizedCenterX: Double = 0.16,
        normalizedCenterY: Double = 0.20
    ) {
        self.id = id
        self.title = title
        self.sessionKey = sessionKey
        self.lastTimeLabel = lastTimeLabel
        self.previewSnippet = previewSnippet
        self.kind = kind
        self.avatarHash = avatarHash
        self.isPureEmojiOrUntexted = isPureEmojiOrUntexted
        self.normalizedCenterX = normalizedCenterX
        self.normalizedCenterY = normalizedCenterY
    }
}

/// Per-session resumable progress record stored in `vault/checkpoint.json`.
public struct VaultSessionProgress: Identifiable, Codable, Equatable, Sendable {
    public var id: String { sessionKey }
    public var sessionKey: String
    public var title: String
    public var isGroup: Bool
    public var kind: SidebarSessionKind
    public var avatarHash: UInt64?
    public var lastSidebarTimeLabel: String?
    public var status: VaultSessionStatus
    public var selectedForExport: Bool
    public var reachedTop: Bool
    public var incrementalCaughtUp: Bool
    public var messageCount: Int
    public var newlyAddedCount: Int
    public var imageCount: Int
    public var enrichedLinkCount: Int
    public var upgradedOriginalImageCount: Int
    public var scrolledSteps: Int
    public var gapCount: Int
    public var earliestTimeLabel: String?
    public var latestTimeLabel: String?
    public var markdownRelativePath: String?
    public var jsonlRelativePath: String?
    public var markdownSHA256: String?
    public var jsonlSHA256: String?
    public var redacted: Bool
    public var lastError: String?
    public var updatedAt: Date

    public init(
        sessionKey: String,
        title: String,
        isGroup: Bool = false,
        kind: SidebarSessionKind = .chat,
        avatarHash: UInt64? = nil,
        lastSidebarTimeLabel: String? = nil,
        status: VaultSessionStatus = .pending,
        selectedForExport: Bool = true,
        reachedTop: Bool = false,
        incrementalCaughtUp: Bool = false,
        messageCount: Int = 0,
        newlyAddedCount: Int = 0,
        imageCount: Int = 0,
        enrichedLinkCount: Int = 0,
        upgradedOriginalImageCount: Int = 0,
        scrolledSteps: Int = 0,
        gapCount: Int = 0,
        earliestTimeLabel: String? = nil,
        latestTimeLabel: String? = nil,
        markdownRelativePath: String? = nil,
        jsonlRelativePath: String? = nil,
        markdownSHA256: String? = nil,
        jsonlSHA256: String? = nil,
        redacted: Bool = false,
        lastError: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.sessionKey = sessionKey
        self.title = title
        self.isGroup = isGroup
        self.kind = kind
        self.avatarHash = avatarHash
        self.lastSidebarTimeLabel = lastSidebarTimeLabel
        self.status = status
        self.selectedForExport = selectedForExport
        self.reachedTop = reachedTop
        self.incrementalCaughtUp = incrementalCaughtUp
        self.messageCount = messageCount
        self.newlyAddedCount = newlyAddedCount
        self.imageCount = imageCount
        self.enrichedLinkCount = enrichedLinkCount
        self.upgradedOriginalImageCount = upgradedOriginalImageCount
        self.scrolledSteps = scrolledSteps
        self.gapCount = gapCount
        self.earliestTimeLabel = earliestTimeLabel
        self.latestTimeLabel = latestTimeLabel
        self.markdownRelativePath = markdownRelativePath
        self.jsonlRelativePath = jsonlRelativePath
        self.markdownSHA256 = markdownSHA256
        self.jsonlSHA256 = jsonlSHA256
        self.redacted = redacted
        self.lastError = lastError
        self.updatedAt = updatedAt
    }
}

/// Top-level persistent job checkpoint saved at `<rootDir>/vault/checkpoint.json`.
public struct VaultCheckpoint: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var jobID: String
    public var createdAt: Date
    public var updatedAt: Date
    public var rootDirectoryPath: String
    public var runState: VaultRunState
    public var incrementalMode: Bool
    public var planBEnabled: Bool
    public var sessions: [VaultSessionProgress]
    public var visitedSessionKeysInCurrentRun: [String]
    public var lastPauseReason: String?

    public init(
        schemaVersion: Int = 1,
        jobID: String = UUID().uuidString,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        rootDirectoryPath: String = AppSettings.defaultExportDirectoryPath(),
        runState: VaultRunState = .idle,
        incrementalMode: Bool = true,
        planBEnabled: Bool = true,
        sessions: [VaultSessionProgress] = [],
        visitedSessionKeysInCurrentRun: [String] = [],
        lastPauseReason: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.jobID = jobID
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.rootDirectoryPath = rootDirectoryPath
        self.runState = runState
        self.incrementalMode = incrementalMode
        self.planBEnabled = planBEnabled
        self.sessions = sessions
        self.visitedSessionKeysInCurrentRun = visitedSessionKeysInCurrentRun
        self.lastPauseReason = lastPauseReason
    }

    public var eligibleSessionCount: Int {
        sessions.filter { $0.selectedForExport && $0.status != .skipped }.count
    }

    public var completedSessionCount: Int {
        sessions.filter { $0.status == .completed }.count
    }

    public var remainingSessionCount: Int {
        sessions.filter { $0.selectedForExport && ($0.status == .pending || $0.status == .paused || $0.status == .inProgress) }.count
    }

    public var totalMessages: Int {
        sessions.reduce(0) { $0 + $1.messageCount }
    }

    public var totalImages: Int {
        sessions.reduce(0) { $0 + $1.imageCount }
    }

    public var totalEnrichedLinks: Int {
        sessions.reduce(0) { $0 + $1.enrichedLinkCount }
    }

    public var totalUpgradedOriginals: Int {
        sessions.reduce(0) { $0 + $1.upgradedOriginalImageCount }
    }
}

/// One verified archive record inside `<rootDir>/vault/MANIFEST.json`.
public struct VaultManifestEntry: Identifiable, Codable, Equatable, Sendable {
    public var id: String { sessionKey }
    public var sessionKey: String
    public var title: String
    public var isGroup: Bool
    public var messageCount: Int
    public var imageCount: Int
    public var enrichedLinkCount: Int
    public var upgradedOriginalImageCount: Int
    public var markdownRelativePath: String
    public var markdownSHA256: String
    public var jsonlRelativePath: String?
    public var jsonlSHA256: String?
    public var reachedTop: Bool
    public var redacted: Bool
    public var earliestTimeLabel: String?
    public var latestTimeLabel: String?
    public var updatedAt: Date

    public init(
        sessionKey: String,
        title: String,
        isGroup: Bool,
        messageCount: Int,
        imageCount: Int = 0,
        enrichedLinkCount: Int = 0,
        upgradedOriginalImageCount: Int = 0,
        markdownRelativePath: String,
        markdownSHA256: String,
        jsonlRelativePath: String? = nil,
        jsonlSHA256: String? = nil,
        reachedTop: Bool = false,
        redacted: Bool = false,
        earliestTimeLabel: String? = nil,
        latestTimeLabel: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.sessionKey = sessionKey
        self.title = title
        self.isGroup = isGroup
        self.messageCount = messageCount
        self.imageCount = imageCount
        self.enrichedLinkCount = enrichedLinkCount
        self.upgradedOriginalImageCount = upgradedOriginalImageCount
        self.markdownRelativePath = markdownRelativePath
        self.markdownSHA256 = markdownSHA256
        self.jsonlRelativePath = jsonlRelativePath
        self.jsonlSHA256 = jsonlSHA256
        self.reachedTop = reachedTop
        self.redacted = redacted
        self.earliestTimeLabel = earliestTimeLabel
        self.latestTimeLabel = latestTimeLabel
        self.updatedAt = updatedAt
    }
}

/// Complete compliance & integrity manifest stored at `<rootDir>/vault/MANIFEST.json`.
public struct VaultManifest: Codable, Equatable, Sendable {
    public static let defaultComplianceStatement =
        "100% local macOS official API capture (ScreenCaptureKit + Apple Vision + Accessibility). Zero database decryption, zero memory key extraction, zero WeChat injection/re-signing, zero network upload, zero raw window screenshots written to disk."

    public var schemaVersion: Int
    public var appVersion: String
    public var generatedAt: Date
    public var complianceStatement: String
    public var rootDirectoryPath: String
    public var totalSessions: Int
    public var reachedTopSessions: Int
    public var totalMessages: Int
    public var totalImages: Int
    public var totalEnrichedLinks: Int
    public var totalUpgradedOriginals: Int
    public var entries: [VaultManifestEntry]

    public init(
        schemaVersion: Int = 1,
        appVersion: String = "0.1.0",
        generatedAt: Date = Date(),
        complianceStatement: String = VaultManifest.defaultComplianceStatement,
        rootDirectoryPath: String,
        entries: [VaultManifestEntry]
    ) {
        self.schemaVersion = schemaVersion
        self.appVersion = appVersion
        self.generatedAt = generatedAt
        self.complianceStatement = complianceStatement
        self.rootDirectoryPath = rootDirectoryPath
        self.entries = entries
        self.totalSessions = entries.count
        self.reachedTopSessions = entries.filter(\.reachedTop).count
        self.totalMessages = entries.reduce(0) { $0 + $1.messageCount }
        self.totalImages = entries.reduce(0) { $0 + $1.imageCount }
        self.totalEnrichedLinks = entries.reduce(0) { $0 + $1.enrichedLinkCount }
        self.totalUpgradedOriginals = entries.reduce(0) { $0 + $1.upgradedOriginalImageCount }
    }
}

/// Individual integrity / compliance finding reported by `VaultIntegrityAuditor`.
public struct VaultIntegrityIssue: Identifiable, Codable, Equatable, Sendable {
    public enum Severity: String, Codable, Sendable {
        case error
        case warning
    }

    public var id: String
    public var severity: Severity
    public var code: String
    public var relativePath: String
    public var message: String

    public init(severity: Severity, code: String, relativePath: String, message: String) {
        self.id = "\(code):\(relativePath)"
        self.severity = severity
        self.code = code
        self.relativePath = relativePath
        self.message = message
    }
}

/// Complete audit summary produced by `VaultIntegrityAuditor`.
public struct VaultIntegrityReport: Codable, Equatable, Sendable {
    public var checkedAt: Date
    public var rootDirectoryPath: String
    public var manifestPresent: Bool
    public var checkedMarkdownFiles: Int
    public var checkedJSONLFiles: Int
    public var checkedAttachments: Int
    public var issues: [VaultIntegrityIssue]

    public var isHealthy: Bool {
        !issues.contains { $0.severity == .error }
    }

    public var errorCount: Int {
        issues.filter { $0.severity == .error }.count
    }

    public var warningCount: Int {
        issues.filter { $0.severity == .warning }.count
    }

    public init(
        checkedAt: Date = Date(),
        rootDirectoryPath: String,
        manifestPresent: Bool,
        checkedMarkdownFiles: Int,
        checkedJSONLFiles: Int,
        checkedAttachments: Int,
        issues: [VaultIntegrityIssue]
    ) {
        self.checkedAt = checkedAt
        self.rootDirectoryPath = rootDirectoryPath
        self.manifestPresent = manifestPresent
        self.checkedMarkdownFiles = checkedMarkdownFiles
        self.checkedJSONLFiles = checkedJSONLFiles
        self.checkedAttachments = checkedAttachments
        self.issues = issues
    }
}
