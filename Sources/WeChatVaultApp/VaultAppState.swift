import AppKit
import Combine
import Darwin
import Foundation
import WeChatCaptureEngine
import WeChatForAgentCore
import WeChatVaultCore

public enum VaultNavTab: String, CaseIterable, Identifiable, Sendable {
    case exportCenter = "export_center"
    case localArchive = "local_archive"
    case complianceStorage = "compliance_storage"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .exportCenter: return "全量导出"
        case .localArchive: return "本地归档"
        case .complianceStorage: return "合规与存储"
        }
    }

    public var symbolName: String {
        switch self {
        case .exportCenter: return "arrow.down.doc.fill"
        case .localArchive: return "archivebox.fill"
        case .complianceStorage: return "checkmark.shield.fill"
        }
    }
}

@MainActor
public final class VaultAppState: ObservableObject {
    @Published public var selectedTab: VaultNavTab = .exportCenter
    @Published public var settings: VaultSettings
    @Published public private(set) var hasCorruptSettingsSentinel: Bool = false
    @Published public private(set) var hasScreenRecording: Bool = false
    @Published public private(set) var hasAccessibility: Bool = false
    @Published public private(set) var isWeChatRunning: Bool = false
    @Published public private(set) var hasWeChatWindow: Bool = false

    @Published public private(set) var archivedChats: [ExportedChatSummary] = []
    @Published public var selectedArchiveID: String? = nil
    @Published public private(set) var selectedArchiveMessages: [ChatMessage] = []
    @Published public var archiveSearchQuery: String = ""

    @Published public private(set) var manifest: VaultManifest? = nil
    @Published public private(set) var integrityReport: VaultIntegrityReport? = nil
    @Published public private(set) var isAuditing: Bool = false

    @Published public private(set) var toastText: String? = nil
    @Published public private(set) var toastIsWarning: Bool = false

    public let coordinator = ArchiveCoordinator()
    public let checkpointStore = VaultCheckpointStore()
    public let settingsStore = VaultSettingsStore()
    public let repository = UnifiedWeChatRepository()
    public private(set) var exporter: FullVaultExporter!
    public let hudController = FloatingProgressHUDController()
    public let permissionGuideController = VaultPermissionGuideController()

    private var cancellables: Set<AnyCancellable> = []
    private var statusPollTimer: Timer?
    private var toastDismissTask: Task<Void, Never>?

    public init() {
        let loaded = settingsStore.load()
        self.settings = loaded
        self.hasCorruptSettingsSentinel = settingsStore.hasCorruptLockSentinel

        // Live in-memory settings provider on @MainActor — zero blocking disk I/O and zero UI/exporter drift!
        self.exporter = FullVaultExporter(
            coordinator: coordinator,
            checkpointStore: checkpointStore,
            settingsProvider: { [weak self] in
                self?.settings ?? VaultSettingsStore.failClosedFallback()
            }
        )

        self.exporter.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
                self?.syncHUD()
            }
            .store(in: &cancellables)

        self.exporter.onVaultDataUpdated = { [weak self] in
            Task { @MainActor in
                await self?.refreshArchiveAndManifest()
            }
        }

        // Handle manual `打开方式 > WeChat Vault` link card clicks fail-closed on sensitive clipboards.
        RichMediaLinkReceiver.shared.onManualLinkReceived = { [weak self] urlString in
            let pb = NSPasteboard.general
            if WeChatClipboardWatcher.containsSensitiveContent(in: pb) {
                self?.showToast("剪贴板当前包含受保护/密码管理器内容，已拒绝覆盖（链接：\(urlString.prefix(40))…）", warning: true)
                return
            }
            pb.clearContents()
            if pb.setString(urlString, forType: .string) {
                self?.showToast("已捕获微信卡片真实链接并复制到剪贴板")
            } else {
                self?.showToast("写入剪贴板失败", warning: true)
            }
        }

        refreshEnvironmentStatus()
        startStatusPolling()

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.exporter.loadSavedCheckpoint()
            await self.refreshArchiveAndManifest()
        }
    }

    // MARK: - Settings Persistence (Save-Before-Commit)

    @discardableResult
    public func updateSettings(_ mutate: (inout VaultSettings) -> Void) -> Bool {
        var next = settings
        mutate(&next)
        let directoryChanged = (next.exportDirectoryPath != settings.exportDirectoryPath)
        do {
            try settingsStore.save(next)
            settings = next
            hasCorruptSettingsSentinel = settingsStore.hasCorruptLockSentinel
        } catch {
            showToast("保存设置失败，变更未生效：\(error.localizedDescription)", warning: true)
            return false
        }
        exporter.syncExclusionsAndPolicies(with: next)
        syncHUD()
        if directoryChanged {
            selectedArchiveID = nil
            selectedArchiveMessages = []
            Task { @MainActor in
                await exporter.loadSavedCheckpoint()
                await refreshArchiveAndManifest()
            }
        }
        return true
    }

    public func confirmRecoverFromCorruptSettings() {
        let safeDefaults = VaultSettings()
        do {
            try settingsStore.save(safeDefaults)
            settings = safeDefaults
            hasCorruptSettingsSentinel = settingsStore.hasCorruptLockSentinel
            showToast("已确认并恢复安全配置（损坏原件已保留为 .corrupt 备份）")
        } catch {
            showToast("恢复配置失败：\(error.localizedDescription)", warning: true)
        }
    }

    public func chooseExportDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择微信聊天记录本地合规归档目录"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = settings.exportDirectoryURL
        if panel.runModal() == .OK, let url = panel.url {
            var st = stat()
            if lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK {
                showToast("拒绝选择符号链接目录作为本地归档库", warning: true)
                return
            }
            if updateSettings({ $0.exportDirectoryPath = url.path }) {
                showToast("已切换本地归档目录为 \(settings.displayExportPath)")
            }
        }
    }

    public func openExportDirectoryInFinder() {
        let dir = settings.exportDirectoryURL
        var st = stat()
        if lstat(dir.path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                showToast("归档路径是符号链接或非法类型，已拒绝打开", warning: true)
                return
            }
            let dfd = Darwin.open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            if dfd >= 0 {
                _ = fchmod(dfd, 0o700)
                Darwin.close(dfd)
            }
        } else {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        NSWorkspace.shared.activateFileViewerSelecting([dir])
    }

    // MARK: - Environment & Permission Polling

    public func refreshEnvironmentStatus() {
        hasScreenRecording = CaptureBoundary.hasScreenCapturePermission()
        hasAccessibility = CaptureBoundary.hasAccessibilityPermission()
        isWeChatRunning = CaptureBoundary.isWeChatRunning()
        hasWeChatWindow = CaptureBoundary.findWeChatChatWindow(requireFrontmost: false) != nil
        hasCorruptSettingsSentinel = settingsStore.hasCorruptLockSentinel
    }

    private func startStatusPolling() {
        statusPollTimer?.invalidate()
        statusPollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshEnvironmentStatus()
            }
        }
    }

    public func openPermissionGuide(for pane: SystemSettingsPrivacyPane) {
        permissionGuideController.show(for: pane) { [weak self] in
            self?.refreshEnvironmentStatus()
        }
    }

    public func openWeChat() {
        if !CaptureBoundary.activateWeChat() {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: CaptureBoundary.chatBundleID) {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            } else {
                showToast("未在本机找到微信应用（/Applications/WeChat.app）", warning: true)
            }
        }
    }

    // MARK: - Export Actions

    private func preflightBeforeCapture() -> Bool {
        refreshEnvironmentStatus()
        if hasCorruptSettingsSentinel {
            showToast("检测到旧配置文件损坏（已启用 fail-closed 保护），请先确认恢复安全配置后再导出", warning: true)
            return false
        }
        if !hasScreenRecording {
            openPermissionGuide(for: .screenCapture)
            showToast("请先开启「屏幕录制」权限", warning: true)
            return false
        }
        if !hasAccessibility {
            openPermissionGuide(for: .accessibility)
            showToast("请先开启「辅助功能」权限", warning: true)
            return false
        }
        do {
            try settingsStore.save(settings)
        } catch {
            showToast("无法持久化当前配置，已取消本次导出以保护隐私边界：\(error.localizedDescription)", warning: true)
            return false
        }
        return true
    }

    public func startOrResumeFullExport(forceFullRescan: Bool = false) {
        guard preflightBeforeCapture() else { return }
        exporter.startOrResumeFullExport(forceFullRescan: forceFullRescan)
    }

    public func scanSidebarOnly() {
        guard preflightBeforeCapture() else { return }
        exporter.scanSidebarSessionsOnly()
    }

    public func exportCurrentOpenChatOnly(forceIgnoreIncremental: Bool = false) {
        guard preflightBeforeCapture() else { return }
        exporter.exportCurrentOpenChatToTop(forceIgnoreIncremental: forceIgnoreIncremental)
    }

    public func pauseExport() {
        exporter.requestPause()
    }

    public func stopExport() {
        exporter.requestStop()
    }

    public func skipCurrentChat() {
        exporter.requestSkipCurrentChat()
    }

    public func resetCheckpoint() {
        exporter.resetCheckpointForFreshScan()
        showToast("已重置断点队列")
    }

    // MARK: - Archive Browser & Integrity Audit

    public func refreshArchiveAndManifest() async {
        let appSettings = settings.toAppSettings()
        let rootDir = settings.exportDirectoryURL
        let repoRef = repository
        let storeRef = checkpointStore

        let chats = await Task.detached(priority: .utility) {
            repoRef.listSessions(settings: appSettings)
        }.value
        archivedChats = chats
        manifest = await storeRef.loadManifest(in: rootDir)

        if let selectedID = selectedArchiveID,
           let match = chats.first(where: { $0.id == selectedID })
        {
            loadMessagesForArchive(match)
        } else if let first = chats.first {
            selectedArchiveID = first.id
            loadMessagesForArchive(first)
        } else {
            selectedArchiveID = nil
            selectedArchiveMessages = []
        }
    }

    public func selectArchive(_ summary: ExportedChatSummary) {
        selectedArchiveID = summary.id
        loadMessagesForArchive(summary)
    }

    /// Loads ALL archived messages (preserving gap markers, never truncating to `.last30`!).
    private func loadMessagesForArchive(_ summary: ExportedChatSummary) {
        let targetID = summary.id
        let fileURL = summary.fileURL
        let rootDir = settings.exportDirectoryURL
        Task { @MainActor [weak self] in
            let msgs: [ChatMessage] = await Task.detached(priority: .userInitiated) {
                guard MarkdownExporter.isSafeChatArchiveFile(fileURL, in: rootDir) else { return [] }
                return MarkdownExporter().loadDraft(fromArchivedFile: fileURL)?.messages ?? []
            }.value
            guard let self, self.selectedArchiveID == targetID else { return }
            self.selectedArchiveMessages = msgs
        }
    }

    public var filteredArchivedChats: [ExportedChatSummary] {
        let q = archiveSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return archivedChats }
        return archivedChats.filter { chat in
            chat.title.lowercased().contains(q)
                || (chat.latestPreview?.lowercased().contains(q) ?? false)
                || (chat.dateRange?.lowercased().contains(q) ?? false)
        }
    }

    public func jsonlURL(for summary: ExportedChatSummary) -> URL {
        let stem = summary.fileURL.deletingPathExtension().lastPathComponent
        return settings.exportDirectoryURL
            .appendingPathComponent("jsonl", isDirectory: true)
            .appendingPathComponent("\(stem).jsonl")
    }

    public func hasJSONLMirror(for summary: ExportedChatSummary) -> Bool {
        JSONLExporter.isSafeJSONLArchiveFile(jsonlURL(for: summary), in: settings.exportDirectoryURL)
    }

    public func manifestEntry(for summary: ExportedChatSummary) -> VaultManifestEntry? {
        let key = summary.sessionKey ?? MarkdownExporter.computeSessionKey(forRawTitle: summary.title)
        return manifest?.entries.first { $0.sessionKey == key || $0.markdownRelativePath == summary.relativePath }
    }

    public func revealMarkdownInFinder(_ summary: ExportedChatSummary) {
        guard MarkdownExporter.isSafeChatArchiveFile(summary.fileURL, in: settings.exportDirectoryURL) else {
            showToast("拒绝打开不安全路径或符号链接文件", warning: true)
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([summary.fileURL])
    }

    public func revealJSONLInFinder(_ summary: ExportedChatSummary) {
        let url = jsonlURL(for: summary)
        if JSONLExporter.isSafeJSONLArchiveFile(url, in: settings.exportDirectoryURL) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            showToast("该归档尚无安全 JSONL 镜像，可在「合规与存储」点击一键补齐", warning: true)
        }
    }

    public func copyArchiveForAgent(_ summary: ExportedChatSummary) {
        let pb = NSPasteboard.general
        if WeChatClipboardWatcher.containsSensitiveContent(in: pb) {
            showToast("剪贴板包含受保护内容，已取消覆盖", warning: true)
            return
        }
        let exporterTool = MarkdownExporter()
        let snippet = exporterTool.codexPromptSnippet(for: summary)
        pb.clearContents()
        if pb.setString(snippet, forType: .string) {
            showToast("已复制「\(summary.title)」@路径引用，可直接粘贴给 Codex / Claude Code")
        } else {
            showToast("写入剪贴板失败", warning: true)
        }
    }

    public func deleteAndExcludeArchive(_ summary: ExportedChatSummary) {
        guard !exporter.isBusy else {
            showToast("正在导出中，请先暂停导出后再删除归档", warning: true)
            return
        }
        let rootDir = settings.exportDirectoryURL
        let key = summary.sessionKey ?? MarkdownExporter.computeSessionKey(forRawTitle: summary.title)
        let jURL = jsonlURL(for: summary)

        let saved = updateSettings { s in
            if !key.isEmpty && !s.excludedSessionKeys.contains(key) {
                s.excludedSessionKeys.append(key)
            }
            if !summary.redacted && !summary.title.isEmpty && !s.excludedTitles.contains(summary.title) {
                s.excludedTitles.append(summary.title)
            }
        }
        guard saved else { return }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.coordinator.deleteChat(
                    title: summary.title,
                    fileURL: summary.fileURL,
                    in: rootDir,
                    sessionKey: summary.sessionKey,
                    moveToTrash: true
                )
                try JSONLExporter.deleteJSONLArchive(fileURL: jURL, in: rootDir, moveToTrash: true)
                _ = try await self.checkpointStore.rebuildManifest(in: rootDir, checkpoint: self.exporter.checkpoint)
                if self.selectedArchiveID == summary.id {
                    self.selectedArchiveID = nil
                    self.selectedArchiveMessages = []
                }
                await self.refreshArchiveAndManifest()
                self.showToast("已安全移入废纸篓并加入屏蔽名单：「\(summary.title)」")
            } catch {
                await self.refreshArchiveAndManifest()
                self.showToast("删除归档失败：\(error.localizedDescription)", warning: true)
            }
        }
    }

    public func removeExcludedTitle(_ title: String) {
        updateSettings { s in
            s.excludedTitles.removeAll { $0 == title }
            let k = MarkdownExporter.computeSessionKey(forRawTitle: title)
            s.excludedSessionKeys.removeAll { $0 == k }
        }
    }

    public func removeExcludedSessionKey(_ key: String) {
        updateSettings { s in
            s.excludedSessionKeys.removeAll { $0 == key }
        }
    }

    public func clearAllExclusions() {
        if updateSettings({ s in
            s.excludedTitles.removeAll()
            s.excludedSessionKeys.removeAll()
        }) {
            showToast("已清空全部屏蔽会话")
        }
    }

    public func runIntegrityAudit() {
        guard !isAuditing else { return }
        isAuditing = true
        let rootDir = settings.exportDirectoryURL
        Task { @MainActor [weak self] in
            let report = await Task.detached(priority: .userInitiated) {
                VaultIntegrityAuditor.audit(rootDir: rootDir)
            }.value
            guard let self else { return }
            self.integrityReport = report
            self.isAuditing = false
            if report.isHealthy && report.warningCount == 0 {
                self.showToast("完整性与权限审计全部通过（\(report.checkedMarkdownFiles) 个 MD · \(report.checkedJSONLFiles) 个 JSONL）")
            } else {
                self.showToast(
                    "审计完成：\(report.errorCount) 项错误、\(report.warningCount) 项提醒",
                    warning: report.errorCount > 0
                )
            }
        }
    }

    public func repairPermissionsAndSyncManifest() {
        guard !isAuditing, !exporter.isBusy else { return }
        isAuditing = true
        let rootDir = settings.exportDirectoryURL
        let cp = exporter.checkpoint
        let storeRef = checkpointStore
        Task { @MainActor [weak self] in
            let fixed = await Task.detached(priority: .userInitiated) {
                VaultIntegrityAuditor.tightenPermissions(in: rootDir)
            }.value
            var rebuildError: Error? = nil
            var newManifest: VaultManifest? = nil
            do {
                newManifest = try await storeRef.backfillJSONLAndRebuildManifest(in: rootDir, checkpoint: cp)
            } catch {
                rebuildError = error
            }
            let postReport = await Task.detached(priority: .userInitiated) {
                VaultIntegrityAuditor.audit(rootDir: rootDir)
            }.value
            guard let self else { return }
            if let newManifest { self.manifest = newManifest }
            self.integrityReport = postReport
            self.isAuditing = false
            await self.refreshArchiveAndManifest()
            if let rebuildError {
                self.showToast("重建清单失败（可能存在符号链接异常）：\(rebuildError.localizedDescription)", warning: true)
            } else {
                self.showToast("已完成：修复 \(fixed) 项权限，生成 \(newManifest?.totalSessions ?? 0) 条清单校验记录")
            }
        }
    }

    // MARK: - HUD & Toast

    private func syncHUD() {
        if exporter.isBusy && settings.showFloatingHUD {
            hudController.update(
                telemetry: exporter.telemetry,
                runState: exporter.runState,
                onPause: { [weak self] in self?.pauseExport() }
            )
        } else {
            hudController.hide()
        }
    }

    public func showToast(_ text: String, warning: Bool = false) {
        toastText = text
        toastIsWarning = warning
        toastDismissTask?.cancel()
        toastDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            self?.toastText = nil
        }
    }
}
