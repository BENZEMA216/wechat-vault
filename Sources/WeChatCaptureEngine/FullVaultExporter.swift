import AppKit
import Combine
import CoreGraphics
import Foundation
import WeChatForAgentCore
import WeChatVaultCore

/// Real-time telemetry snapshot streamed to the SwiftUI Dashboard and Floating Progress HUD.
public struct VaultLiveTelemetry: Equatable, Sendable {
    public var currentChatTitle: String = ""
    public var currentPhaseText: String = "等待开始"
    public var currentChatStep: Int = 0
    public var currentChatMessages: Int = 0
    public var currentChatImages: Int = 0
    public var currentChatEnrichedLinks: Int = 0
    public var currentChatUpgradedOriginals: Int = 0
    public var completedChats: Int = 0
    public var totalEligibleChats: Int = 0
    public var totalExportedMessages: Int = 0
    public var totalExportedImages: Int = 0
    public var totalEnrichedLinks: Int = 0
    public var totalUpgradedOriginals: Int = 0
    public var startedAt: Date? = nil
    public var lastFlushAt: Date? = nil

    public init() {}
}

/// Complete, resumable, 100%-compliant macOS full-history WeChat exporter.
///
/// Compliance contract:
/// - Official macOS APIs ONLY (`ScreenCaptureKit`, `Apple Vision`, `Accessibility`, `IOKit`).
/// - Zero database decryption, zero memory key extraction, zero WeChat injection/re-signing, zero network I/O.
/// - Instant user-yield on mouse move (`> 65pt`), click, key press, window switch, or screen lock.
/// - Periodic disk checkpoint flushing every `checkpointFlushEverySteps` steps so zero progress is lost.
@MainActor
public final class FullVaultExporter: ObservableObject {
    @Published public private(set) var runState: VaultRunState = .idle
    @Published public private(set) var checkpoint: VaultCheckpoint
    @Published public private(set) var telemetry = VaultLiveTelemetry()
    @Published public private(set) var lastStatusMessage: String = "就绪：打开微信主窗口即可一键全量合规导出"

    private let recognizer = WeChatFrameRecognizer()
    private let sidebarRecognizer = WeChatSidebarRecognizer()
    private let autoScroller = AutoScroller()
    private let sleepPreventer = SleepPreventer()
    private let jsonlExporter = JSONLExporter()
    private let redactor = PrivacyRedactor()
    private let coordinator: ArchiveCoordinator
    private let checkpointStore: VaultCheckpointStore
    private let settingsProvider: () -> VaultSettings

    private var activeTask: Task<Void, Never>?
    private var pauseRequested = false
    private var stopRequested = false
    private var skipCurrentChatRequested = false

    public var onVaultDataUpdated: (() -> Void)?

    public init(
        coordinator: ArchiveCoordinator,
        checkpointStore: VaultCheckpointStore,
        settingsProvider: @escaping () -> VaultSettings
    ) {
        self.coordinator = coordinator
        self.checkpointStore = checkpointStore
        self.settingsProvider = settingsProvider
        self.checkpoint = VaultCheckpoint(rootDirectoryPath: settingsProvider().exportDirectoryPath)
    }

    public var isBusy: Bool {
        activeTask != nil || runState == .scanning || runState == .running
    }

    public func loadSavedCheckpoint() async {
        let rootDir = settingsProvider().exportDirectoryURL
        if let loaded = await checkpointStore.loadCheckpoint(in: rootDir) {
            var normalized = loaded
            // Deduplicate defensively by sessionKey and recover any crashed inProgress states.
            var seen = Set<String>()
            var deduped: [VaultSessionProgress] = []
            for var s in normalized.sessions {
                if s.status == .inProgress { s.status = .paused }
                if seen.insert(s.sessionKey).inserted {
                    deduped.append(s)
                }
            }
            normalized.sessions = deduped
            if normalized.runState == .running || normalized.runState == .scanning {
                normalized.runState = .paused
                normalized.lastPauseReason = normalized.lastPauseReason ?? "上次任务未完成，可从断点继续"
            }
            checkpoint = normalized
            runState = normalized.runState
            syncTelemetryTotalsFromCheckpoint()
        } else {
            checkpoint = VaultCheckpoint(rootDirectoryPath: rootDir.path)
            runState = .idle
            syncTelemetryTotalsFromCheckpoint()
        }
    }

    /// Synchronizes checkpoint session selections/exclusions whenever settings or exclusions change in UI.
    public func syncExclusionsAndPolicies(with settings: VaultSettings) {
        guard !isBusy else { return }
        var changed = false
        for idx in checkpoint.sessions.indices {
            let s = checkpoint.sessions[idx]
            if settings.isSessionExcluded(title: s.title, sessionKey: s.sessionKey) {
                checkpoint.sessions[idx].selectedForExport = false
                checkpoint.sessions[idx].status = .skipped
                checkpoint.sessions[idx].title = "已屏蔽会话"
                changed = true
            } else if s.kind == .systemAccount {
                let allowed = !settings.skipSystemAccounts
                if s.selectedForExport != allowed {
                    checkpoint.sessions[idx].selectedForExport = allowed
                    if allowed && s.status == .skipped {
                        checkpoint.sessions[idx].status = .pending
                    } else if !allowed && s.status == .pending {
                        checkpoint.sessions[idx].status = .skipped
                    }
                    changed = true
                }
            } else if s.kind == .fileTransfer {
                let allowed = settings.includeFileTransferHelper
                if s.selectedForExport != allowed {
                    checkpoint.sessions[idx].selectedForExport = allowed
                    if allowed && s.status == .skipped {
                        checkpoint.sessions[idx].status = .pending
                    } else if !allowed && s.status == .pending {
                        checkpoint.sessions[idx].status = .skipped
                    }
                    changed = true
                }
            }
        }
        if changed {
            persistCheckpointAsync()
            syncTelemetryTotalsFromCheckpoint()
        }
    }

    public func toggleSessionSelection(sessionKey: String) {
        guard !isBusy, let idx = checkpoint.sessions.firstIndex(where: { $0.sessionKey == sessionKey }) else { return }
        checkpoint.sessions[idx].selectedForExport.toggle()
        if checkpoint.sessions[idx].selectedForExport && checkpoint.sessions[idx].status == .skipped {
            checkpoint.sessions[idx].status = .pending
        }
        persistCheckpointAsync()
        syncTelemetryTotalsFromCheckpoint()
    }

    public func setAllChatsSelected(_ selected: Bool) {
        guard !isBusy else { return }
        let s = settingsProvider()
        for idx in checkpoint.sessions.indices {
            if selected {
                let allowed = SidebarSessionClassifier.shouldExport(
                    title: checkpoint.sessions[idx].title,
                    sessionKey: checkpoint.sessions[idx].sessionKey,
                    kind: checkpoint.sessions[idx].kind,
                    settings: s
                )
                checkpoint.sessions[idx].selectedForExport = allowed
                if allowed && checkpoint.sessions[idx].status == .skipped {
                    checkpoint.sessions[idx].status = .pending
                }
            } else {
                checkpoint.sessions[idx].selectedForExport = false
            }
        }
        persistCheckpointAsync()
        syncTelemetryTotalsFromCheckpoint()
    }

    public func resetCheckpointForFreshScan() {
        guard !isBusy else { return }
        let settings = settingsProvider()
        checkpoint = VaultCheckpoint(
            rootDirectoryPath: settings.exportDirectoryURL.path,
            runState: .idle,
            incrementalMode: settings.incrementalEarlyStop,
            planBEnabled: settings.enablePlanBEnrichment
        )
        runState = .idle
        telemetry = VaultLiveTelemetry()
        lastStatusMessage = "已重置断点队列，可重新扫描并全量导出"
        persistCheckpointAsync()
    }

    public func requestPause() {
        guard isBusy else { return }
        pauseRequested = true
        autoScroller.cancel()
        telemetry.currentPhaseText = "正在安全暂停并保存断点…"
    }

    public func requestStop() {
        guard isBusy else { return }
        stopRequested = true
        autoScroller.cancel()
        telemetry.currentPhaseText = "正在停止并写入已导出记录…"
    }

    /// Requests graceful stop and awaits up to `timeoutSeconds` for the active task to finish flushing checkpoint to disk.
    public func stopAndAwaitFlush(timeoutSeconds: Double = 3.0) async {
        guard isBusy else { return }
        requestStop()
        let deadline = Date().addingTimeInterval(max(0.2, timeoutSeconds))
        while activeTask != nil && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    public func requestSkipCurrentChat() {
        guard runState == .running else { return }
        skipCurrentChatRequested = true
        autoScroller.cancel()
        telemetry.currentPhaseText = "正在跳过当前会话…"
    }

    // MARK: - Public Entry Points (Synchronous Re-entrancy Guarded)

    /// Phase A only: scans WeChat's entire left sidebar top-to-bottom to preview all discoverable chats.
    public func scanSidebarSessionsOnly() {
        guard !isBusy else { return }
        runState = .scanning
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.activeTask = nil }
            await self.runScanSidebarFlow()
        }
    }

    /// One-click full-vault export (or resume from saved checkpoint).
    public func startOrResumeFullExport(forceFullRescan: Bool = false) {
        guard !isBusy else { return }
        runState = .running
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.activeTask = nil }
            await self.runFullExportFlow(forceFullRescan: forceFullRescan)
        }
    }

    /// Deep-archives ONLY the single currently open WeChat chat all the way to its top (no sidebar traversal).
    public func exportCurrentOpenChatToTop(forceIgnoreIncremental: Bool = false) {
        guard !isBusy else { return }
        runState = .running
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.activeTask = nil }
            await self.runSingleOpenChatFlow(forceIgnoreIncremental: forceIgnoreIncremental)
        }
    }

    // MARK: - Scan-Only Flow

    private func runScanSidebarFlow() async {
        let settings = settingsProvider()
        guard let win = await prepareWeChatMainWindow(requireSidebar: true) else { return }

        pauseRequested = false
        stopRequested = false
        skipCurrentChatRequested = false
        runState = .scanning
        checkpoint.runState = .scanning
        telemetry = VaultLiveTelemetry()
        telemetry.startedAt = Date()
        telemetry.currentPhaseText = "正在扫描微信左侧全部会话…"
        lastStatusMessage = "正在扫描微信左侧会话列表（动鼠或按键随时停止）"

        if settings.preventDisplaySleep {
            sleepPreventer.begin(reason: "WeChat Vault 正在扫描会话列表")
        }
        autoScroller.resetForSession()
        defer {
            autoScroller.stopMonitoringUserIntervention()
            autoScroller.restoreOriginalCursorIfNeeded()
            sleepPreventer.end()
        }

        let scanOK = await discoverAllSidebarSessions(windowID: win.windowID, settings: settings)
        let aborted = pauseRequested || stopRequested || autoScroller.didUserIntervene || !CaptureBoundary.sessionAvailable()
        runState = aborted ? .paused : .idle
        checkpoint.runState = runState
        checkpoint.lastPauseReason = aborted ? "扫描已中断，已保留已发现会话" : nil
        try? await checkpointStore.saveCheckpoint(checkpoint, in: settings.exportDirectoryURL)
        syncTelemetryTotalsFromCheckpoint()

        let eligible = checkpoint.eligibleSessionCount
        let skippedSys = checkpoint.sessions.filter { $0.kind == .systemAccount && !$0.selectedForExport }.count
        if scanOK {
            lastStatusMessage = "扫描完成：共发现 \(checkpoint.sessions.count) 个条目（\(eligible) 个聊天待导出，自动跳过 \(skippedSys) 个系统号）"
        } else {
            lastStatusMessage = "扫描已停止：当前已发现 \(checkpoint.sessions.count) 个条目"
        }
        telemetry.currentPhaseText = lastStatusMessage
    }

    // MARK: - Full Multi-Session Export Flow

    private func runFullExportFlow(forceFullRescan: Bool) async {
        let settings = settingsProvider()
        guard let initialWin = await prepareWeChatMainWindow(requireSidebar: true) else { return }

        pauseRequested = false
        stopRequested = false
        skipCurrentChatRequested = false
        runState = .running
        checkpoint.runState = .running
        checkpoint.incrementalMode = settings.incrementalEarlyStop && !forceFullRescan
        checkpoint.planBEnabled = settings.enablePlanBEnrichment
        checkpoint.lastPauseReason = nil

        if forceFullRescan {
            checkpoint.visitedSessionKeysInCurrentRun.removeAll()
            for idx in checkpoint.sessions.indices {
                let s = checkpoint.sessions[idx]
                let allowed = SidebarSessionClassifier.shouldExport(
                    title: s.title,
                    sessionKey: s.sessionKey,
                    kind: s.kind,
                    settings: settings
                )
                checkpoint.sessions[idx].selectedForExport = allowed
                checkpoint.sessions[idx].status = allowed ? .pending : .skipped
                checkpoint.sessions[idx].incrementalCaughtUp = false
            }
        } else if checkpoint.remainingSessionCount == 0 && !checkpoint.sessions.isEmpty {
            checkpoint.visitedSessionKeysInCurrentRun.removeAll()
            for idx in checkpoint.sessions.indices where checkpoint.sessions[idx].selectedForExport {
                checkpoint.sessions[idx].status = .pending
                checkpoint.sessions[idx].incrementalCaughtUp = false
            }
        }

        telemetry = VaultLiveTelemetry()
        telemetry.startedAt = Date()
        syncTelemetryTotalsFromCheckpoint()

        if settings.preventDisplaySleep {
            sleepPreventer.begin(reason: "WeChat Vault 正在全量导出全部微信聊天记录")
        }
        autoScroller.resetForSession()
        defer {
            autoScroller.stopMonitoringUserIntervention()
            autoScroller.restoreOriginalCursorIfNeeded()
            sleepPreventer.end()
        }

        let windowID = initialWin.windowID
        let ownerPID = initialWin.ownerPID

        // Step 1: Discover all sessions first when queue is empty or user requested a full rescan.
        if checkpoint.sessions.isEmpty || forceFullRescan {
            telemetry.currentPhaseText = "阶段 1/2：扫描左侧全部会话…"
            lastStatusMessage = "阶段 1/2：正在扫描微信左侧全部会话列表…"
            let scanOK = await discoverAllSidebarSessions(windowID: windowID, settings: settings)
            syncTelemetryTotalsFromCheckpoint()
            try? await checkpointStore.saveCheckpoint(checkpoint, in: settings.exportDirectoryURL)
            if !scanOK || shouldHaltWholeRun() {
                await finalizeRunState(settings: settings, reachedEndOfSidebar: false)
                return
            }
        }

        // Step 2: Walk the sidebar top-to-bottom and export every eligible unvisited chat to its real top.
        telemetry.currentPhaseText = "阶段 2/2：回到会话列表顶部准备逐个导出…"
        guard await scrollSidebarToTop(windowID: windowID) else {
            await finalizeRunState(settings: settings, reachedEndOfSidebar: false)
            return
        }

        var visitedInRun = Set(checkpoint.visitedSessionKeysInCurrentRun)
        var lastSidebarHash = ""
        var bottomUnchangedStreak = 0
        var reachedEndOfSidebar = false
        let maxSidebarWalkPages = 500

        sidebarWalkLoop: for _ in 0..<maxSidebarWalkPages {
            if shouldHaltWholeRun() { break }
            guard CaptureBoundary.findWeChatChatWindow(requireFrontmost: true)?.windowID == windowID else {
                checkpoint.lastPauseReason = "微信主窗口离开前台，已自动暂停并保存断点"
                break
            }
            guard let snap = await captureSidebarSnapshot(windowID: windowID), snap.geometry.hasSidebar else {
                checkpoint.lastPauseReason = "未检测到微信左侧会话列表，已暂停"
                break
            }

            let curWinFrame = CaptureBoundary.findWeChatChatWindow(requireFrontmost: true)?.frame ?? initialWin.frame

            for row in snap.rows {
                if shouldHaltWholeRun() { break sidebarWalkLoop }

                // Re-evaluate exclusion & system-account policy BEFORE clicking into WeChat!
                if !SidebarSessionClassifier.shouldExport(
                    title: row.isPureEmojiOrUntexted ? "" : row.title,
                    sessionKey: row.sessionKey,
                    kind: row.kind,
                    settings: settings
                ) {
                    visitedInRun.insert(row.sessionKey)
                    continue
                }

                let sessionIdx = upsertDiscoveredRow(row, settings: settings)
                guard sessionIdx < checkpoint.sessions.count else { continue }
                let session = checkpoint.sessions[sessionIdx]
                syncTelemetryTotalsFromCheckpoint()

                guard session.selectedForExport,
                      session.status != .skipped,
                      !visitedInRun.contains(row.sessionKey),
                      !visitedInRun.contains(session.sessionKey),
                      (forceFullRescan || session.status != .completed)
                else {
                    continue
                }

                guard CaptureBoundary.findWeChatChatWindow(requireFrontmost: true)?.windowID == windowID else {
                    checkpoint.lastPauseReason = "微信窗口离开前台，已暂停并保存断点"
                    break sidebarWalkLoop
                }
                let liveWinFrame = CaptureBoundary.findWeChatChatWindow(requireFrontmost: true)?.frame ?? curWinFrame
                let clickPt = CGPoint(
                    x: liveWinFrame.minX + liveWinFrame.width * row.normalizedCenterX,
                    y: liveWinFrame.minY + liveWinFrame.height * row.normalizedCenterY
                )

                telemetry.currentChatTitle = session.title
                telemetry.currentChatStep = 0
                telemetry.currentChatMessages = 0
                telemetry.currentPhaseText = "打开会话「\(session.title)」…"
                lastStatusMessage = "正在打开会话：\(session.title)"

                let clicked = await autoScroller.performTaggedLeftClick(at: clickPt)
                guard clicked else { break sidebarWalkLoop }

                try? await Task.sleep(nanoseconds: 320_000_000)
                if shouldHaltWholeRun() { break sidebarWalkLoop }

                skipCurrentChatRequested = false
                checkpoint.sessions[sessionIdx].status = .inProgress
                try? await checkpointStore.saveCheckpoint(checkpoint, in: settings.exportDirectoryURL)

                let (outcome, finalIdx) = await exportCurrentlyOpenedChat(
                    windowID: windowID,
                    ownerPID: ownerPID,
                    sidebarRowHint: row,
                    sessionIndex: sessionIdx,
                    forceIgnoreIncremental: forceFullRescan,
                    settings: settings
                )

                switch outcome {
                case .completed:
                    if let finalIdx, finalIdx < checkpoint.sessions.count {
                        visitedInRun.insert(checkpoint.sessions[finalIdx].sessionKey)
                    }
                    visitedInRun.insert(row.sessionKey)
                    checkpoint.visitedSessionKeysInCurrentRun = Array(visitedInRun).sorted()
                    try? await checkpointStore.saveCheckpoint(checkpoint, in: settings.exportDirectoryURL)
                    syncTelemetryTotalsFromCheckpoint()

                case .skipped:
                    if let finalIdx, finalIdx < checkpoint.sessions.count {
                        checkpoint.sessions[finalIdx].status = .skipped
                        visitedInRun.insert(checkpoint.sessions[finalIdx].sessionKey)
                    }
                    visitedInRun.insert(row.sessionKey)
                    checkpoint.visitedSessionKeysInCurrentRun = Array(visitedInRun).sorted()
                    try? await checkpointStore.saveCheckpoint(checkpoint, in: settings.exportDirectoryURL)
                    syncTelemetryTotalsFromCheckpoint()
                    // Clear ONLY single-chat cancellation — NEVER reset calibrated scroll direction or cursor!
                    let wasManualSkip = skipCurrentChatRequested
                    skipCurrentChatRequested = false
                    if wasManualSkip && !autoScroller.didUserIntervene && !pauseRequested && !stopRequested {
                        autoScroller.clearCancellationForNextChat()
                    }

                case .pausedOrAborted:
                    if let finalIdx, finalIdx < checkpoint.sessions.count,
                       checkpoint.sessions[finalIdx].status == .inProgress
                    {
                        checkpoint.sessions[finalIdx].status = .paused
                    }
                    try? await checkpointStore.saveCheckpoint(checkpoint, in: settings.exportDirectoryURL)
                    break sidebarWalkLoop
                }
            }

            if shouldHaltWholeRun() { break }

            guard let afterPageSnap = await captureSidebarSnapshot(windowID: windowID),
                  afterPageSnap.geometry.hasSidebar,
                  let liveFrame = CaptureBoundary.findWeChatChatWindow(requireFrontmost: true)?.frame
            else {
                break
            }

            let scrollPt = afterPageSnap.geometry.scrollCenterPoint(in: liveFrame)
            let scrolled = await autoScroller.performScrollAtPoint(
                scrollPt,
                totalPixels: afterPageSnap.geometry.pageScrollPixels,
                downward: true,
                pulses: 5,
                pulseDelayNs: 18_000_000
            )
            if !scrolled { break }
            try? await Task.sleep(nanoseconds: 230_000_000)

            guard let nextSnap = await captureSidebarSnapshot(windowID: windowID) else { break }
            if !nextSnap.sidebarHash.isEmpty && nextSnap.sidebarHash == lastSidebarHash {
                bottomUnchangedStreak += 1
                if bottomUnchangedStreak >= 3 {
                    reachedEndOfSidebar = true
                    break
                }
            } else {
                bottomUnchangedStreak = 0
                lastSidebarHash = nextSnap.sidebarHash
            }
        }

        // Quick final top-revisit pass to catch any chat that received a new message mid-run and jumped to top.
        if reachedEndOfSidebar && !shouldHaltWholeRun() {
            telemetry.currentPhaseText = "正在回到顶部复检期间收到新消息的会话…"
            if await scrollSidebarToTop(windowID: windowID),
               let topSnap = await captureSidebarSnapshot(windowID: windowID)
            {
                topRevisitLoop: for row in topSnap.rows {
                    if shouldHaltWholeRun() { break topRevisitLoop }
                    if !SidebarSessionClassifier.shouldExport(
                        title: row.isPureEmojiOrUntexted ? "" : row.title,
                        sessionKey: row.sessionKey,
                        kind: row.kind,
                        settings: settings
                    ) {
                        visitedInRun.insert(row.sessionKey)
                        continue
                    }
                    let idx = upsertDiscoveredRow(row, settings: settings)
                    guard idx < checkpoint.sessions.count else { continue }
                    let session = checkpoint.sessions[idx]
                    guard session.selectedForExport,
                          session.status != .skipped,
                          !visitedInRun.contains(row.sessionKey),
                          !visitedInRun.contains(session.sessionKey),
                          (forceFullRescan || session.status != .completed)
                    else { continue }

                    guard let freshWin = CaptureBoundary.findWeChatChatWindow(requireFrontmost: true),
                          freshWin.windowID == windowID
                    else {
                        checkpoint.lastPauseReason = "微信主窗口离开前台，已自动暂停并保存断点"
                        reachedEndOfSidebar = false
                        break topRevisitLoop
                    }
                    let clickPt = CGPoint(
                        x: freshWin.frame.minX + freshWin.frame.width * row.normalizedCenterX,
                        y: freshWin.frame.minY + freshWin.frame.height * row.normalizedCenterY
                    )
                    guard await autoScroller.performTaggedLeftClick(at: clickPt) else {
                        reachedEndOfSidebar = false
                        break topRevisitLoop
                    }
                    try? await Task.sleep(nanoseconds: 320_000_000)
                    skipCurrentChatRequested = false
                    checkpoint.sessions[idx].status = .inProgress
                    let (outcome, finalIdx) = await exportCurrentlyOpenedChat(
                        windowID: windowID,
                        ownerPID: ownerPID,
                        sidebarRowHint: row,
                        sessionIndex: idx,
                        forceIgnoreIncremental: forceFullRescan,
                        settings: settings
                    )
                    switch outcome {
                    case .completed:
                        if let finalIdx, finalIdx < checkpoint.sessions.count {
                            visitedInRun.insert(checkpoint.sessions[finalIdx].sessionKey)
                        }
                        visitedInRun.insert(row.sessionKey)
                        checkpoint.visitedSessionKeysInCurrentRun = Array(visitedInRun).sorted()
                    case .skipped:
                        if let finalIdx, finalIdx < checkpoint.sessions.count {
                            checkpoint.sessions[finalIdx].status = .skipped
                            visitedInRun.insert(checkpoint.sessions[finalIdx].sessionKey)
                        }
                        visitedInRun.insert(row.sessionKey)
                        checkpoint.visitedSessionKeysInCurrentRun = Array(visitedInRun).sorted()
                        let wasManualSkip = skipCurrentChatRequested
                        skipCurrentChatRequested = false
                        if wasManualSkip && !autoScroller.didUserIntervene && !pauseRequested && !stopRequested {
                            autoScroller.clearCancellationForNextChat()
                        }
                    case .pausedOrAborted:
                        if let finalIdx, finalIdx < checkpoint.sessions.count,
                           checkpoint.sessions[finalIdx].status == .inProgress
                        {
                            checkpoint.sessions[finalIdx].status = .paused
                        }
                        reachedEndOfSidebar = false
                        break topRevisitLoop
                    }
                }
            }
        }

        await finalizeRunState(settings: settings, reachedEndOfSidebar: reachedEndOfSidebar)
    }

    // MARK: - Single Open Chat Deep Export

    private func runSingleOpenChatFlow(forceIgnoreIncremental: Bool) async {
        let settings = settingsProvider()
        guard let win = await prepareWeChatMainWindow(requireSidebar: false) else { return }

        pauseRequested = false
        stopRequested = false
        skipCurrentChatRequested = false
        runState = .running
        telemetry = VaultLiveTelemetry()
        telemetry.startedAt = Date()
        telemetry.totalEligibleChats = 1
        telemetry.currentPhaseText = "准备全量导出当前打开的会话…"

        if settings.preventDisplaySleep {
            sleepPreventer.begin(reason: "WeChat Vault 正在全量导出当前微信会话")
        }
        autoScroller.resetForSession()
        defer {
            autoScroller.stopMonitoringUserIntervention()
            autoScroller.restoreOriginalCursorIfNeeded()
            sleepPreventer.end()
        }

        let placeholder = DiscoveredSidebarRow(
            id: "single_open_pending",
            title: "当前微信会话",
            sessionKey: "single_open_pending",
            kind: .chat
        )
        let (outcome, _) = await exportCurrentlyOpenedChat(
            windowID: win.windowID,
            ownerPID: win.ownerPID,
            sidebarRowHint: placeholder,
            sessionIndex: nil,
            forceIgnoreIncremental: forceIgnoreIncremental,
            settings: settings
        )

        if outcome == .completed {
            runState = .completed
            checkpoint.runState = .idle
            lastStatusMessage = "当前会话「\(telemetry.currentChatTitle)」已全量归档（\(telemetry.currentChatMessages) 条消息）"
        } else if outcome == .skipped {
            runState = .idle
            checkpoint.runState = .idle
            lastStatusMessage = "当前会话被跳过（无可见消息或在屏蔽/系统号名单中）"
        } else {
            runState = .paused
            checkpoint.runState = .paused
            lastStatusMessage = checkpoint.lastPauseReason ?? "单会话导出已暂停，已抓取的内容已安全落盘"
        }
        telemetry.currentPhaseText = lastStatusMessage
        try? await checkpointStore.saveCheckpoint(checkpoint, in: settings.exportDirectoryURL)
        _ = try? await checkpointStore.rebuildManifest(in: settings.exportDirectoryURL, checkpoint: checkpoint)
        syncTelemetryTotalsFromCheckpoint()
        onVaultDataUpdated?()
    }

    // MARK: - Core Unlimited Single-Chat Backfill Engine

    private enum SingleChatOutcome {
        case completed
        case skipped
        case pausedOrAborted
    }

    private func exportCurrentlyOpenedChat(
        windowID: CGWindowID,
        ownerPID: pid_t,
        sidebarRowHint: DiscoveredSidebarRow,
        sessionIndex: Int?,
        forceIgnoreIncremental: Bool,
        settings: VaultSettings
    ) async -> (outcome: SingleChatOutcome, resolvedIndex: Int?) {
        let recognizerRef = recognizer
        let planAMediaRoot: URL? = settings.enablePlanAImageCrop ? settings.exportDirectoryURL : nil
        let allowPlanB = settings.enablePlanBEnrichment
        let enricher = RichMediaEnricher(
            maxActionsPerSession: settings.maxPlanBActionsPerSession,
            openWithTargetName: "wechatvault",
            linkReceiver: .shared
        )

        struct FrameGeo: Sendable {
            let paneLeft: Double
            let paneRight: Double
            let headerBottom: Double
            let inputFloor: Double
            let frameHash: String
            let headerFingerprint: [UInt8]
        }

        var fixedHeaderRect: (paneLeft: Double, paneRight: Double, headerBottom: Double)? = nil

        func captureFastGeo() async -> (geo: FrameGeo, winFrame: CGRect)? {
            guard CaptureBoundary.sessionAvailable() else { return nil }
            guard let captured = try? await recognizerRef.captureWindowImage(windowID: windowID) else { return nil }
            let hAnchor = fixedHeaderRect
            let geo = await Task.detached(priority: .userInitiated) { () -> FrameGeo in
                let g = recognizerRef.inspectGeometryAndHash(
                    cgImage: captured.image,
                    windowFrameWidth: captured.windowFrame.width,
                    windowFrameHeight: captured.windowFrame.height,
                    windowTitle: captured.windowTitle
                )
                let hr = hAnchor ?? (g.paneLeft, g.paneRight, g.headerBottom)
                let hfp = recognizerRef.computeHeaderFingerprint(
                    cgImage: captured.image,
                    paneLeft: hr.paneLeft,
                    paneRight: hr.paneRight,
                    headerBottom: hr.headerBottom
                )
                return FrameGeo(
                    paneLeft: g.paneLeft,
                    paneRight: g.paneRight,
                    headerBottom: g.headerBottom,
                    inputFloor: g.inputFloor,
                    frameHash: g.frameHash,
                    headerFingerprint: hfp
                )
            }.value
            return (geo, captured.windowFrame)
        }

        func captureFullFrame(fallbackTitle: String?, mediaRoot: URL?) async -> (frame: RecognizedChatFrame, geo: FrameGeo, winFrame: CGRect)? {
            guard CaptureBoundary.sessionAvailable() else { return nil }
            guard let captured = try? await recognizerRef.captureWindowImage(windowID: windowID) else { return nil }
            let hAnchor = fixedHeaderRect
            let result = try? await Task.detached(priority: .userInitiated) { () throws -> (RecognizedChatFrame, FrameGeo)? in
                let g = recognizerRef.inspectGeometryAndHash(
                    cgImage: captured.image,
                    windowFrameWidth: captured.windowFrame.width,
                    windowFrameHeight: captured.windowFrame.height,
                    windowTitle: captured.windowTitle
                )
                let hr = hAnchor ?? (g.paneLeft, g.paneRight, g.headerBottom)
                let hfp = recognizerRef.computeHeaderFingerprint(
                    cgImage: captured.image,
                    paneLeft: hr.paneLeft,
                    paneRight: hr.paneRight,
                    headerBottom: hr.headerBottom
                )
                let titleHint = Self.meaningfulWindowTitle(captured.windowTitle)
                guard let frame = try recognizerRef.recognizeFrame(
                    cgImage: captured.image,
                    paneLeft: g.paneLeft,
                    paneRight: g.paneRight,
                    headerBottom: g.headerBottom,
                    inputFloor: g.inputFloor,
                    frameHash: g.frameHash,
                    windowTitleHint: titleHint,
                    fallbackSessionTitle: fallbackTitle,
                    windowFrameSize: captured.windowFrame.size,
                    captureMediaRoot: mediaRoot
                ) else {
                    return nil
                }
                return (
                    frame,
                    FrameGeo(
                        paneLeft: g.paneLeft,
                        paneRight: g.paneRight,
                        headerBottom: g.headerBottom,
                        inputFloor: g.inputFloor,
                        frameHash: g.frameHash,
                        headerFingerprint: hfp
                    )
                )
            }.value
            guard let result else { return nil }
            return (result.0, result.1, captured.windowFrame)
        }

        let hintFallback = sidebarRowHint.isPureEmojiOrUntexted ? "当前微信会话" : sidebarRowHint.title
        var initial = await captureFullFrame(fallbackTitle: hintFallback, mediaRoot: nil)
        if (initial == nil || initial!.frame.bubbles.isEmpty), planAMediaRoot != nil {
            initial = await captureFullFrame(fallbackTitle: hintFallback, mediaRoot: planAMediaRoot)
        }
        guard let probeStart = initial, !probeStart.frame.bubbles.isEmpty else {
            return (.skipped, sessionIndex)
        }

        fixedHeaderRect = (probeStart.geo.paneLeft, probeStart.geo.paneRight, probeStart.geo.headerBottom)
        var targetTitle = probeStart.frame.title
        var isGroup = probeStart.frame.isGroup
        var usedFallbackTitle = probeStart.frame.usedFallbackTitle

        // Resolve pure-emoji / symbol-only titles via bounded Accessibility header lookup.
        if usedFallbackTitle && CaptureBoundary.hasAccessibilityPermission() {
            let wf = probeStart.winFrame
            let pl = probeStart.geo.paneLeft
            let pr = probeStart.geo.paneRight
            let hb = probeStart.geo.headerBottom
            let axTitle = await Task.detached(priority: .userInitiated) {
                AmbientWeChatCollector.findAXHeaderTitle(
                    ownerPID: ownerPID,
                    windowFrame: wf,
                    paneLeft: pl,
                    paneRight: pr,
                    headerBottom: hb
                )
            }.value
            if let axTitle {
                let display = TextSanitizer.displayTitle(axTitle)
                if !display.isEmpty {
                    targetTitle = display
                    usedFallbackTitle = false
                    if let count = AmbientWeChatCollector.extractGroupMemberCount(from: axTitle), count >= 2 {
                        isGroup = true
                    }
                }
            }
        }

        if usedFallbackTitle && !sidebarRowHint.isPureEmojiOrUntexted && sidebarRowHint.title != "当前微信会话" {
            targetTitle = sidebarRowHint.title
            usedFallbackTitle = false
        }

        let resolvedSessionKey = SidebarSessionClassifier.stableSessionKey(
            title: usedFallbackTitle ? "" : targetTitle,
            avatarHash: sidebarRowHint.avatarHash
        )

        // Double-check exclusion & system-account classification against the real opened chat header!
        let headerKind = usedFallbackTitle ? sidebarRowHint.kind : SidebarSessionClassifier.classify(rawTitle: targetTitle)
        if !SidebarSessionClassifier.shouldExport(
            title: targetTitle,
            sessionKey: resolvedSessionKey,
            kind: headerKind,
            settings: settings
        ) {
            Self.cleanupDiscardedCrops(createdPaths: probeStart.frame.newlyCreatedMediaPaths, retainedMessages: [])
            return (.skipped, sessionIndex)
        }

        // Snapshot coordinator epoch BEFORE bottom-seek so concurrent delete/exclude can NEVER resurrect this chat!
        let expectedEpoch = await coordinator.currentEpoch(forTitle: targetTitle, sessionKey: resolvedSessionKey)

        // Safe display title for checkpoint storage (never leaks raw PII when redaction is enabled).
        let safeCheckpointTitle = safeTitleForCheckpoint(rawTitle: targetTitle, settings: settings)

        // Upgrade & deduplicate checkpoint entry (handles BOTH `avatar_*` AND truncated sidebar titles cleanly!).
        let activeIdx = mergeOrUpgradeCheckpointSession(
            existingIndex: sessionIndex,
            resolvedSessionKey: resolvedSessionKey,
            displayTitle: safeCheckpointTitle,
            isGroup: isGroup,
            kind: headerKind,
            avatarHash: sidebarRowHint.avatarHash,
            settings: settings
        )

        telemetry.currentChatTitle = safeCheckpointTitle
        let initialHeaderFp = probeStart.geo.headerFingerprint
        let initialCanonKey = Self.canonicalTitleKey(targetTitle)

        func headerMatches(_ candidateFp: [UInt8]) -> Bool {
            WeChatFrameRecognizer.headerFingerprintsMatch(initialHeaderFp, candidateFp)
        }

        func isSameChat(_ candidate: (frame: RecognizedChatFrame, geo: FrameGeo, winFrame: CGRect)) -> Bool {
            if !candidate.frame.usedFallbackTitle {
                let k = Self.canonicalTitleKey(candidate.frame.title)
                if k == initialCanonKey { return true }
                // Allow sidebar-truncated initial title matching full header title ONLY when perceptual header matches.
                return headerMatches(candidate.geo.headerFingerprint)
            }
            return headerMatches(candidate.geo.headerFingerprint)
        }

        // Step A: Jump to the true bottom of this chat (with direction calibration on step 1 if uncalibrated!).
        telemetry.currentPhaseText = "「\(safeCheckpointTitle)」定位最新消息…"
        var curGeo = probeStart.geo
        var curWinFrame = probeStart.winFrame
        var lastBottomHash = probeStart.geo.frameHash
        var bottomStreak = 0

        for jumpIdx in 1...30 {
            if shouldStopCurrentChat() {
                Self.cleanupDiscardedCrops(createdPaths: probeStart.frame.newlyCreatedMediaPaths, retainedMessages: [])
                return (skipCurrentChatRequested ? .skipped : .pausedOrAborted, activeIdx)
            }
            guard CaptureBoundary.findWeChatChatWindow(requireFrontmost: true)?.windowID == windowID else {
                checkpoint.lastPauseReason = "微信窗口离开前台，已暂停并保存断点"
                Self.cleanupDiscardedCrops(createdPaths: probeStart.frame.newlyCreatedMediaPaths, retainedMessages: [])
                return (.pausedOrAborted, activeIdx)
            }
            let ctx = AutoScroller.StepContext(
                windowFrame: curWinFrame,
                paneLeft: curGeo.paneLeft,
                paneRight: curGeo.paneRight,
                inputFloor: curGeo.inputFloor
            )
            let useProbePixels = (jumpIdx == 1 && !autoScroller.hasCalibratedDirection)
            let ok = await autoScroller.performScrollDownStep(
                context: ctx,
                pixels: useProbePixels ? ctx.stepScrollPixels : nil
            )
            guard ok else {
                Self.cleanupDiscardedCrops(createdPaths: probeStart.frame.newlyCreatedMediaPaths, retainedMessages: [])
                return (skipCurrentChatRequested ? .skipped : .pausedOrAborted, activeIdx)
            }
            try? await Task.sleep(nanoseconds: useProbePixels ? 230_000_000 : 145_000_000)

            // Calibrate downward wheel direction on Jump 1 if uncalibrated (critical for single-chat mode!).
            if useProbePixels, let afterProbe = await captureFullFrame(fallbackTitle: targetTitle, mediaRoot: nil) {
                if !isSameChat(afterProbe) {
                    checkpoint.lastPauseReason = "检测到会话切换，已自动暂停"
                    Self.cleanupDiscardedCrops(createdPaths: probeStart.frame.newlyCreatedMediaPaths, retainedMessages: [])
                    return (.pausedOrAborted, activeIdx)
                }
                if afterProbe.geo.frameHash != probeStart.geo.frameHash {
                    let probeNow = Date()
                    let sBubbles = probeStart.frame.bubbles.map { b -> CapturedBubble in
                        var c = b
                        c.timeLabel = MarkdownExporter.resolveCanonicalTimeLabel(b.timeLabel, referenceDate: probeNow)
                        return c
                    }
                    let pBubbles = afterProbe.frame.bubbles.map { b -> CapturedBubble in
                        var c = b
                        c.timeLabel = MarkdownExporter.resolveCanonicalTimeLabel(b.timeLabel, referenceDate: probeNow)
                        return c
                    }
                    let probeStitcher = TimelineStitcher()
                    _ = probeStitcher.ingestFrame(title: targetTitle, isGroup: isGroup, bubbles: sBubbles, preferredGapDirection: .down)
                    let probeReport = probeStitcher.ingestFrame(title: targetTitle, isGroup: isGroup, bubbles: pBubbles, preferredGapDirection: .down)
                    let outcome = autoScroller.observeBottomSeekStitchDirection(probeReport.direction)
                    if outcome == .unchanged {
                        break
                    }
                }
                curGeo = afterProbe.geo
                curWinFrame = afterProbe.winFrame
                if !afterProbe.geo.frameHash.isEmpty && afterProbe.geo.frameHash == lastBottomHash {
                    bottomStreak += 1
                    if bottomStreak >= 2 { break }
                } else {
                    bottomStreak = 0
                    lastBottomHash = afterProbe.geo.frameHash
                }
                continue
            }

            guard let check = await captureFastGeo() else { break }
            if !headerMatches(check.geo.headerFingerprint) {
                checkpoint.lastPauseReason = "检测到会话切换，已自动暂停"
                Self.cleanupDiscardedCrops(createdPaths: probeStart.frame.newlyCreatedMediaPaths, retainedMessages: [])
                return (.pausedOrAborted, activeIdx)
            }
            curGeo = check.geo
            curWinFrame = check.winFrame
            if !check.geo.frameHash.isEmpty && check.geo.frameHash == lastBottomHash {
                bottomStreak += 1
                if bottomStreak >= 2 { break }
            } else {
                bottomStreak = 0
                lastBottomHash = check.geo.frameHash
            }
        }
        try? await Task.sleep(nanoseconds: 170_000_000)

        // Capture fresh Step 0 at the bottom with Plan A enabled.
        let bottomCaptured = await captureFullFrame(fallbackTitle: targetTitle, mediaRoot: planAMediaRoot)
        guard let bottomFirst = bottomCaptured, !bottomFirst.frame.bubbles.isEmpty else {
            Self.cleanupDiscardedCrops(createdPaths: probeStart.frame.newlyCreatedMediaPaths, retainedMessages: [])
            if let extra = bottomCaptured?.frame.newlyCreatedMediaPaths {
                Self.cleanupDiscardedCrops(createdPaths: extra, retainedMessages: [])
            }
            return (shouldStopCurrentChat() ? (skipCurrentChatRequested ? .skipped : .pausedOrAborted) : .skipped, activeIdx)
        }
        guard isSameChat(bottomFirst) else {
            Self.cleanupDiscardedCrops(createdPaths: probeStart.frame.newlyCreatedMediaPaths, retainedMessages: [])
            Self.cleanupDiscardedCrops(createdPaths: bottomFirst.frame.newlyCreatedMediaPaths, retainedMessages: [])
            checkpoint.lastPauseReason = "检测到会话切换，已自动暂停并保存断点"
            return (.pausedOrAborted, activeIdx)
        }
        Self.cleanupDiscardedCrops(createdPaths: probeStart.frame.newlyCreatedMediaPaths, retainedMessages: [])
        if bottomFirst.frame.isGroup { isGroup = true }

        // Load COMPLETE archived history (not `.last30`!) when incremental early-stop is enabled.
        let previouslyReachedTop = checkpoint.sessions[activeIdx].reachedTop
        let canIncrementalEarlyStop = settings.incrementalEarlyStop && !forceIgnoreIncremental && previouslyReachedTop
        let archivedMessagesForEarlyStop: [ChatMessage]
        if canIncrementalEarlyStop {
            let mdExp = MarkdownExporter()
            let summaries = mdExp.listExportedChats(in: settings.exportDirectoryURL)
            let matchedSummary = summaries.first { s in
                if let sk = s.sessionKey, !sk.isEmpty, sk == resolvedSessionKey { return true }
                return TextSanitizer.normalizeTitle(s.title).lowercased() == TextSanitizer.normalizeTitle(targetTitle).lowercased()
            }
            if let matchedSummary, let loadedDraft = mdExp.loadDraft(fromArchivedFile: matchedSummary.fileURL) {
                archivedMessagesForEarlyStop = loadedDraft.messages
            } else {
                archivedMessagesForEarlyStop = []
            }
        } else {
            archivedMessagesForEarlyStop = []
        }

        func evaluateIncrementalOverlap(_ freshDraft: ChatSessionDraft) -> IncrementalOverlapDetector.Evaluation {
            guard canIncrementalEarlyStop && !archivedMessagesForEarlyStop.isEmpty else {
                return IncrementalOverlapDetector.Evaluation(shouldStopEarly: false, matchedCount: 0, reason: "disabled")
            }
            let freshForCompare: [ChatMessage]
            if settings.redaction.enabled {
                freshForCompare = redactor.redact(freshDraft, options: settings.redaction).0.messages
            } else {
                freshForCompare = freshDraft.messages
            }
            return IncrementalOverlapDetector.evaluate(
                freshMessages: freshForCompare,
                archivedMessages: archivedMessagesForEarlyStop,
                previouslyReachedTop: true
            )
        }

        let stitcher = TimelineStitcher()
        var sessionCreatedCropPaths = bottomFirst.frame.newlyCreatedMediaPaths
        var totalEnrichedLinks = 0
        var totalUpgradedOriginals = 0
        var reachedTop = false
        var incrementalCaughtUp = false
        var scrolledSteps = 0
        var encounteredInterruption = false

        let step0Time = Date()
        var step0Bubbles = bottomFirst.frame.bubbles.map { b -> CapturedBubble in
            var copy = b
            copy.timeLabel = MarkdownExporter.resolveCanonicalTimeLabel(b.timeLabel, referenceDate: step0Time)
            return copy
        }
        if allowPlanB && !shouldStopCurrentChat() {
            let enriched = await enricher.enrichFrameBubbles(
                step0Bubbles,
                windowID: windowID,
                windowFrame: bottomFirst.winFrame,
                ownerPID: ownerPID,
                attachmentsRoot: settings.exportDirectoryURL,
                autoScroller: autoScroller,
                recognizer: recognizer,
                sessionCreatedCropPaths: sessionCreatedCropPaths,
                stitchedMediaPaths: [],
                onStatusLabel: { [weak self] label in
                    self?.telemetry.currentPhaseText = "「\(safeCheckpointTitle)」\(label)"
                }
            )
            step0Bubbles = enriched.bubbles
            totalEnrichedLinks += enriched.enrichedLinkCount
            totalUpgradedOriginals += enriched.upgradedOriginalImageCount
        }
        _ = stitcher.ingestFrame(title: targetTitle, isGroup: isGroup, bubbles: step0Bubbles, preferredGapDirection: .down)
        var currentDraft = stitcher.buildDraft(source: .ocrAutoScroll, fallbackTitle: targetTitle)
        currentDraft.sessionKey = resolvedSessionKey
        updateCurrentChatTelemetry(
            draft: currentDraft,
            step: 0,
            enrichedLinks: totalEnrichedLinks,
            upgradedOriginals: totalUpgradedOriginals,
            phase: "「\(safeCheckpointTitle)」正在向上拉取全部历史…"
        )

        if evaluateIncrementalOverlap(currentDraft).shouldStopEarly {
            reachedTop = true
            incrementalCaughtUp = true
        }

        // Step B: Unlimited upward scroll backfill with resilient top detection & periodic checkpoint flushing!
        var lastHash = bottomFirst.geo.frameHash
        var lastGeo = bottomFirst.geo
        var lastWinFrame = bottomFirst.winFrame
        var unchangedStreak = 0
        var stepsSinceLastFlush = 0
        let absoluteSafetyStepCeiling = 10_000

        while !reachedTop && scrolledSteps < absoluteSafetyStepCeiling {
            if shouldStopCurrentChat() {
                encounteredInterruption = !skipCurrentChatRequested
                break
            }
            guard CaptureBoundary.findWeChatChatWindow(requireFrontmost: true)?.windowID == windowID else {
                checkpoint.lastPauseReason = "微信窗口离开前台，已自动暂停并保存断点"
                encounteredInterruption = true
                break
            }

            let stepCtx = AutoScroller.StepContext(
                windowFrame: lastWinFrame,
                paneLeft: lastGeo.paneLeft,
                paneRight: lastGeo.paneRight,
                inputFloor: lastGeo.inputFloor
            )
            let ok = await autoScroller.performScrollStep(context: stepCtx)
            if !ok {
                if !CaptureBoundary.hasAccessibilityPermission() {
                    checkpoint.lastPauseReason = "缺少辅助功能权限，已暂停并保存断点"
                }
                encounteredInterruption = !skipCurrentChatRequested
                break
            }
            scrolledSteps += 1
            stepsSinceLastFlush += 1

            let settleNs: UInt64 = unchangedStreak == 0 ? 220_000_000 : (unchangedStreak == 1 ? 420_000_000 : 620_000_000)
            try? await Task.sleep(nanoseconds: settleNs)
            if shouldStopCurrentChat() {
                encounteredInterruption = !skipCurrentChatRequested
                break
            }

            guard let next = await captureFullFrame(fallbackTitle: targetTitle, mediaRoot: planAMediaRoot) else {
                checkpoint.lastPauseReason = "无法读取微信窗口画面，已自动暂停"
                encounteredInterruption = true
                break
            }
            lastWinFrame = next.winFrame
            lastGeo = next.geo

            if !isSameChat(next) {
                Self.cleanupDiscardedCrops(createdPaths: next.frame.newlyCreatedMediaPaths, retainedMessages: currentDraft.messages)
                checkpoint.lastPauseReason = "检测到当前微信会话已切换，已自动暂停并保存断点"
                encounteredInterruption = true
                break
            }
            if next.frame.isGroup { isGroup = true }

            if !next.geo.frameHash.isEmpty && next.geo.frameHash == lastHash {
                if autoScroller.tryFlipSignForInitialProbe() {
                    continue
                }
                unchangedStreak += 1
                telemetry.currentPhaseText = "「\(safeCheckpointTitle)」确认是否到达历史顶部（\(unchangedStreak)/3）…"
                if unchangedStreak >= 3 {
                    reachedTop = true
                    break
                }
                continue
            }

            unchangedStreak = 0
            lastHash = next.geo.frameHash
            sessionCreatedCropPaths.formUnion(next.frame.newlyCreatedMediaPaths)

            let stepTime = Date()
            var canonical = next.frame.bubbles.map { b -> CapturedBubble in
                var copy = b
                copy.timeLabel = MarkdownExporter.resolveCanonicalTimeLabel(b.timeLabel, referenceDate: stepTime)
                return copy
            }
            if allowPlanB && !shouldStopCurrentChat() {
                let stitchedPaths = Set(currentDraft.messages.compactMap { msg -> String? in
                    guard msg.text.hasPrefix("[图片] @") else { return nil }
                    let raw = String(msg.text.dropFirst("[图片] @".count))
                    return (raw as NSString).expandingTildeInPath
                })
                let enriched = await enricher.enrichFrameBubbles(
                    canonical,
                    windowID: windowID,
                    windowFrame: next.winFrame,
                    ownerPID: ownerPID,
                    attachmentsRoot: settings.exportDirectoryURL,
                    autoScroller: autoScroller,
                    recognizer: recognizer,
                    sessionCreatedCropPaths: sessionCreatedCropPaths,
                    stitchedMediaPaths: stitchedPaths,
                    onStatusLabel: { [weak self] label in
                        self?.telemetry.currentPhaseText = "「\(safeCheckpointTitle)」第 \(scrolledSteps) 屏 · \(label)"
                    }
                )
                canonical = enriched.bubbles
                totalEnrichedLinks += enriched.enrichedLinkCount
                totalUpgradedOriginals += enriched.upgradedOriginalImageCount
            }

            let report = stitcher.ingestFrame(
                title: targetTitle,
                isGroup: isGroup,
                bubbles: canonical,
                preferredGapDirection: .up
            )
            autoScroller.observeStitchDirection(report.direction)
            currentDraft = stitcher.buildDraft(source: .ocrAutoScroll, fallbackTitle: targetTitle)
            currentDraft.sessionKey = resolvedSessionKey

            updateCurrentChatTelemetry(
                draft: currentDraft,
                step: scrolledSteps,
                enrichedLinks: totalEnrichedLinks,
                upgradedOriginals: totalUpgradedOriginals,
                phase: "「\(safeCheckpointTitle)」第 \(scrolledSteps) 屏 · 已抓 \(currentDraft.nonGapMessageCount) 条"
            )

            if evaluateIncrementalOverlap(currentDraft).shouldStopEarly {
                reachedTop = true
                incrementalCaughtUp = true
                break
            }

            // Periodic flush preserves `previouslyReachedTop` so a mid-incremental crash never clears it!
            if stepsSinceLastFlush >= settings.checkpointFlushEverySteps {
                stepsSinceLastFlush = 0
                _ = await flushSessionDraft(
                    draft: currentDraft,
                    sessionIndex: activeIdx,
                    expectedEpoch: expectedEpoch,
                    reachedTop: previouslyReachedTop,
                    incrementalCaughtUp: false,
                    scrolledSteps: scrolledSteps,
                    enrichedLinks: totalEnrichedLinks,
                    upgradedOriginals: totalUpgradedOriginals,
                    finalStatus: .inProgress,
                    settings: settings
                )
                telemetry.lastFlushAt = Date()
            }
        }

        Self.cleanupDiscardedCrops(createdPaths: sessionCreatedCropPaths, retainedMessages: currentDraft.messages)

        let wasSkipped = skipCurrentChatRequested
        // Fail-closed: ANY exit that did NOT reach top and was NOT explicitly skipped MUST be paused/aborted!
        let wasInterrupted = !wasSkipped && (!reachedTop || encounteredInterruption || shouldHaltWholeRun())
        if !wasSkipped && !reachedTop && checkpoint.lastPauseReason == nil {
            if !CaptureBoundary.sessionAvailable() {
                checkpoint.lastPauseReason = "系统锁屏或休眠，已自动暂停并保存断点"
            } else if scrolledSteps >= absoluteSafetyStepCeiling {
                checkpoint.lastPauseReason = "已达单次安全滚屏上限，已保存进度，可继续导出"
            }
        }

        let finalStatus: VaultSessionStatus = wasSkipped
            ? .skipped
            : (wasInterrupted ? .paused : .completed)

        let flushedOK = await flushSessionDraft(
            draft: currentDraft,
            sessionIndex: activeIdx,
            expectedEpoch: expectedEpoch,
            reachedTop: reachedTop || previouslyReachedTop,
            incrementalCaughtUp: incrementalCaughtUp,
            scrolledSteps: scrolledSteps,
            enrichedLinks: totalEnrichedLinks,
            upgradedOriginals: totalUpgradedOriginals,
            finalStatus: finalStatus,
            settings: settings
        )

        if wasSkipped { return (.skipped, activeIdx) }
        if wasInterrupted || !flushedOK { return (.pausedOrAborted, activeIdx) }
        return (.completed, activeIdx)
    }

    // MARK: - Persistence & Manifest Flushing

    private func flushSessionDraft(
        draft: ChatSessionDraft,
        sessionIndex: Int,
        expectedEpoch: UInt64,
        reachedTop: Bool,
        incrementalCaughtUp: Bool,
        scrolledSteps: Int,
        enrichedLinks: Int,
        upgradedOriginals: Int,
        finalStatus: VaultSessionStatus,
        settings: VaultSettings
    ) async -> Bool {
        guard !draft.messages.isEmpty else {
            if sessionIndex < checkpoint.sessions.count {
                checkpoint.sessions[sessionIndex].status = finalStatus
                checkpoint.sessions[sessionIndex].updatedAt = Date()
                try? await checkpointStore.saveCheckpoint(checkpoint, in: settings.exportDirectoryURL)
            }
            return true
        }

        do {
            let exportResult = try await coordinator.exportExplicit(
                draft: draft,
                to: settings.exportDirectoryURL,
                redaction: settings.redaction,
                mergeExisting: true,
                pushRawMemory: false,
                rawMemoryEndpoint: "",
                expectedEpoch: expectedEpoch
            )

            let jsonlOutcome = try jsonlExporter.writeJSONL(
                for: exportResult,
                rootDir: settings.exportDirectoryURL,
                reachedTop: reachedTop
            )
            let mdSHA = (try? Data(contentsOf: exportResult.summary.fileURL)).map(JSONLExporter.sha256Hex)

            // Use the COMPLETE merged draft for checkpoint stats so incremental updates never shrink counts!
            let completeDraft = exportResult.mergedDraft ?? exportResult.exportedDraft
            let allMessages = completeDraft.messages.filter { !$0.isGapMarker }
            let imageCount = allMessages.filter { $0.text.hasPrefix("[图片] @") }.count
            let stampedLabels = allMessages.compactMap(\.timeLabel)

            if sessionIndex < checkpoint.sessions.count {
                var s = checkpoint.sessions[sessionIndex]
                s.title = exportResult.summary.title
                s.isGroup = exportResult.summary.isGroup
                s.status = finalStatus
                s.reachedTop = reachedTop
                s.incrementalCaughtUp = incrementalCaughtUp
                s.messageCount = allMessages.count
                s.newlyAddedCount = exportResult.addedCount
                s.imageCount = imageCount
                s.enrichedLinkCount = max(s.enrichedLinkCount, enrichedLinks)
                s.upgradedOriginalImageCount = max(s.upgradedOriginalImageCount, upgradedOriginals)
                s.scrolledSteps = scrolledSteps
                s.gapCount = completeDraft.messages.filter(\.isGapMarker).count
                s.earliestTimeLabel = stampedLabels.first ?? s.earliestTimeLabel
                s.latestTimeLabel = stampedLabels.last ?? s.latestTimeLabel
                s.markdownRelativePath = exportResult.summary.relativePath
                s.jsonlRelativePath = jsonlOutcome.relativePath
                s.markdownSHA256 = mdSHA
                s.jsonlSHA256 = jsonlOutcome.sha256
                s.redacted = exportResult.summary.redacted
                s.lastError = nil
                s.updatedAt = Date()
                checkpoint.sessions[sessionIndex] = s
            }

            try await checkpointStore.saveCheckpoint(checkpoint, in: settings.exportDirectoryURL)
            if finalStatus == .completed || finalStatus == .paused {
                _ = try await checkpointStore.rebuildManifest(
                    in: settings.exportDirectoryURL,
                    checkpoint: checkpoint
                )
            }
            syncTelemetryTotalsFromCheckpoint()
            onVaultDataUpdated?()
            return true
        } catch {
            if sessionIndex < checkpoint.sessions.count {
                checkpoint.sessions[sessionIndex].lastError = error.localizedDescription
                if finalStatus == .completed {
                    checkpoint.sessions[sessionIndex].status = .failed
                }
                try? await checkpointStore.saveCheckpoint(checkpoint, in: settings.exportDirectoryURL)
            }
            return false
        }
    }

    // MARK: - Sidebar Navigation Helpers

    private func prepareWeChatMainWindow(requireSidebar: Bool) async -> WeChatWindowInfo? {
        guard CaptureBoundary.hasScreenCapturePermission() else {
            runState = .error
            lastStatusMessage = "缺少「屏幕录制」权限，请先在上方一键引导中授权"
            return nil
        }
        guard CaptureBoundary.hasAccessibilityPermission() else {
            runState = .error
            lastStatusMessage = "缺少「辅助功能」权限，自动遍历与滚屏需要此权限"
            return nil
        }
        guard CaptureBoundary.sessionAvailable() else {
            runState = .error
            lastStatusMessage = "当前屏幕已锁定或休眠，无法执行导出"
            return nil
        }
        guard var win = CaptureBoundary.findWeChatChatWindow(requireFrontmost: true)
            ?? CaptureBoundary.findWeChatChatWindow(requireFrontmost: false)
        else {
            runState = .error
            lastStatusMessage = "未找到正在运行的微信窗口，请先打开 macOS 微信"
            return nil
        }

        if !win.isFrontmost {
            CaptureBoundary.activateWeChat()
            for _ in 0..<10 {
                if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == CaptureBoundary.chatBundleID {
                    break
                }
                try? await Task.sleep(nanoseconds: 35_000_000)
            }
            try? await Task.sleep(nanoseconds: 80_000_000)
            if let refreshed = CaptureBoundary.findWeChatChatWindow(requireFrontmost: true) {
                win = refreshed
            }
        }

        if requireSidebar {
            if let snap = await captureSidebarSnapshot(windowID: win.windowID), !snap.geometry.hasSidebar {
                runState = .error
                lastStatusMessage = "未检测到微信左侧会话列表，请切换到微信主窗口（而非独立弹出的单聊窗口）"
                return nil
            }
        }
        return win
    }

    private func captureSidebarSnapshot(windowID: CGWindowID) async -> WeChatSidebarRecognizer.RecognizedSidebarSnapshot? {
        guard CaptureBoundary.sessionAvailable(),
              let captured = try? await recognizer.captureWindowImage(windowID: windowID)
        else { return nil }
        let recRef = recognizer
        let sideRef = sidebarRecognizer
        return try? await Task.detached(priority: .userInitiated) {
            let geo = recRef.inspectGeometryAndHash(
                cgImage: captured.image,
                windowFrameWidth: captured.windowFrame.width,
                windowFrameHeight: captured.windowFrame.height,
                windowTitle: captured.windowTitle
            )
            return try sideRef.recognizeSidebar(
                cgImage: captured.image,
                paneLeft: geo.paneLeft,
                headerBottom: geo.headerBottom,
                windowFrameWidth: captured.windowFrame.width,
                windowFrameHeight: captured.windowFrame.height
            )
        }.value
    }

    /// Calibrates sidebar scroll direction (probing both directions if at a bumper!) and scrolls cleanly to top.
    private func scrollSidebarToTop(windowID: CGWindowID) async -> Bool {
        guard let initialSnap = await captureSidebarSnapshot(windowID: windowID),
              initialSnap.geometry.hasSidebar,
              let win = CaptureBoundary.findWeChatChatWindow(requireFrontmost: true),
              win.windowID == windowID
        else { return false }

        if !autoScroller.hasCalibratedDirection {
            let pt = initialSnap.geometry.scrollCenterPoint(in: win.frame)
            guard await autoScroller.performScrollAtPoint(pt, totalPixels: 210, downward: true, pulses: 4, pulseDelayNs: 16_000_000) else {
                return false
            }
            try? await Task.sleep(nanoseconds: 190_000_000)
            if let afterDown = await captureSidebarSnapshot(windowID: windowID) {
                if let deltaY = Self.medianRowYDelta(before: initialSnap.rows, after: afterDown.rows), abs(deltaY) > 0.015 {
                    if deltaY > 0.015 {
                        autoScroller.flipSignAndLockCalibration()
                    } else {
                        autoScroller.observeStitchDirection(.up)
                    }
                } else {
                    // Hit top/bottom bumper on downward probe (e.g., at top under non-Natural Scrolling):
                    // issue an opposite probe (`downward: false`) so calibration ALWAYS locks accurately!
                    guard await autoScroller.performScrollAtPoint(pt, totalPixels: 210, downward: false, pulses: 4, pulseDelayNs: 16_000_000) else {
                        return false
                    }
                    try? await Task.sleep(nanoseconds: 190_000_000)
                    if let afterUp = await captureSidebarSnapshot(windowID: windowID),
                       let deltaY2 = Self.medianRowYDelta(before: afterDown.rows, after: afterUp.rows),
                       abs(deltaY2) > 0.015
                    {
                        if deltaY2 < -0.015 {
                            // Rows moved UP when we asked to scroll UP -> sign is inverted!
                            autoScroller.flipSignAndLockCalibration()
                        } else {
                            autoScroller.observeStitchDirection(.up)
                        }
                    }
                }
            }
        }

        var lastHash = ""
        var topStreak = 0
        for _ in 0..<80 {
            if shouldHaltWholeRun() { return false }
            guard let liveWin = CaptureBoundary.findWeChatChatWindow(requireFrontmost: true),
                  liveWin.windowID == windowID,
                  let snap = await captureSidebarSnapshot(windowID: windowID),
                  snap.geometry.hasSidebar
            else { return false }

            if !snap.sidebarHash.isEmpty && snap.sidebarHash == lastHash {
                topStreak += 1
                if topStreak >= 2 { return true }
            } else {
                topStreak = 0
                lastHash = snap.sidebarHash
            }

            let pt = snap.geometry.scrollCenterPoint(in: liveWin.frame)
            let ok = await autoScroller.performScrollAtPoint(
                pt,
                totalPixels: max(500, snap.geometry.pageScrollPixels * 2),
                downward: false,
                pulses: 5,
                pulseDelayNs: 14_000_000
            )
            if !ok { return false }
            try? await Task.sleep(nanoseconds: 140_000_000)
        }
        return true
    }

    /// Walks WeChat's sidebar top-to-bottom to collect every discoverable chat into `checkpoint.sessions`.
    private func discoverAllSidebarSessions(windowID: CGWindowID, settings: VaultSettings) async -> Bool {
        guard await scrollSidebarToTop(windowID: windowID) else { return false }

        var lastHash = ""
        var bottomStreak = 0

        for page in 0..<400 {
            if shouldHaltWholeRun() { return false }
            guard let liveWin = CaptureBoundary.findWeChatChatWindow(requireFrontmost: true),
                  liveWin.windowID == windowID,
                  let snap = await captureSidebarSnapshot(windowID: windowID),
                  snap.geometry.hasSidebar
            else { return false }

            for row in snap.rows {
                _ = upsertDiscoveredRow(row, settings: settings)
            }
            syncTelemetryTotalsFromCheckpoint()
            telemetry.currentPhaseText = "正在扫描会话列表（第 \(page + 1) 页 · 已发现 \(checkpoint.sessions.count) 个）…"

            if !snap.sidebarHash.isEmpty && snap.sidebarHash == lastHash {
                bottomStreak += 1
                if bottomStreak >= 3 {
                    return true
                }
            } else {
                bottomStreak = 0
                lastHash = snap.sidebarHash
            }

            let pt = snap.geometry.scrollCenterPoint(in: liveWin.frame)
            let ok = await autoScroller.performScrollAtPoint(
                pt,
                totalPixels: snap.geometry.pageScrollPixels,
                downward: true,
                pulses: 5,
                pulseDelayNs: 16_000_000
            )
            if !ok { return false }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return true
    }

    /// Redacts title for checkpoint storage whenever redaction is enabled so raw PII is never written to `checkpoint.json`.
    private func safeTitleForCheckpoint(rawTitle: String, settings: VaultSettings) -> String {
        guard settings.redaction.enabled else { return rawTitle }
        return redactor.redactText(rawTitle, options: settings.redaction).0
    }

    @discardableResult
    private func upsertDiscoveredRow(_ row: DiscoveredSidebarRow, settings: VaultSettings) -> Int {
        if let existingIdx = checkpoint.sessions.firstIndex(where: { existing in
            if existing.sessionKey == row.sessionKey { return true }
            if row.isPureEmojiOrUntexted,
               let ah = row.avatarHash, ah != 0,
               let eh = existing.avatarHash, eh != 0,
               (ah == eh || PerceptualHash.matches(ah, eh))
            {
                return true
            }
            return false
        }) {
            if let t = row.lastTimeLabel, !t.isEmpty {
                checkpoint.sessions[existingIdx].lastSidebarTimeLabel = t
            }
            if checkpoint.sessions[existingIdx].avatarHash == nil {
                checkpoint.sessions[existingIdx].avatarHash = row.avatarHash
            }
            return existingIdx
        }

        let isExcluded = settings.isSessionExcluded(
            title: row.isPureEmojiOrUntexted ? "" : row.title,
            sessionKey: row.sessionKey
        )
        let shouldSelect = SidebarSessionClassifier.shouldExport(
            title: row.isPureEmojiOrUntexted ? "" : row.title,
            sessionKey: row.sessionKey,
            kind: row.kind,
            settings: settings
        )
        let safeTitle: String
        if isExcluded {
            // Never leak raw excluded titles into vault/checkpoint.json.
            safeTitle = "已屏蔽会话"
        } else if row.isPureEmojiOrUntexted {
            safeTitle = row.title
        } else {
            safeTitle = safeTitleForCheckpoint(rawTitle: row.title, settings: settings)
        }

        let entry = VaultSessionProgress(
            sessionKey: row.sessionKey,
            title: safeTitle,
            isGroup: false,
            kind: row.kind,
            avatarHash: row.avatarHash,
            lastSidebarTimeLabel: row.lastTimeLabel,
            status: shouldSelect ? .pending : .skipped,
            selectedForExport: shouldSelect
        )
        checkpoint.sessions.append(entry)
        return checkpoint.sessions.count - 1
    }

    /// Safely upgrades a placeholder (`avatar_*`) or truncated-sidebar `sessionKey` to the resolved full-header
    /// `sessionKey`, merging and deduplicating if another entry already owns `resolvedSessionKey` (zero duplicate keys!).
    private func mergeOrUpgradeCheckpointSession(
        existingIndex: Int?,
        resolvedSessionKey: String,
        displayTitle: String,
        isGroup: Bool,
        kind: SidebarSessionKind,
        avatarHash: UInt64?,
        settings: VaultSettings
    ) -> Int {
        if let idx = existingIndex, idx < checkpoint.sessions.count {
            let currentKey = checkpoint.sessions[idx].sessionKey
            if currentKey != resolvedSessionKey {
                // Check if another checkpoint entry already owns `resolvedSessionKey`.
                if let ownerIdx = checkpoint.sessions.firstIndex(where: { $0.sessionKey == resolvedSessionKey }),
                   ownerIdx != idx
                {
                    let dup = checkpoint.sessions[idx]
                    checkpoint.sessions[ownerIdx].title = displayTitle
                    checkpoint.sessions[ownerIdx].isGroup = checkpoint.sessions[ownerIdx].isGroup || isGroup
                    checkpoint.sessions[ownerIdx].kind = kind
                    if checkpoint.sessions[ownerIdx].avatarHash == nil {
                        checkpoint.sessions[ownerIdx].avatarHash = avatarHash ?? dup.avatarHash
                    }
                    if let st = dup.lastSidebarTimeLabel, !st.isEmpty {
                        checkpoint.sessions[ownerIdx].lastSidebarTimeLabel = st
                    }
                    checkpoint.sessions[ownerIdx].status = .inProgress
                    checkpoint.sessions.remove(at: idx)
                    return ownerIdx > idx ? ownerIdx - 1 : ownerIdx
                }
                checkpoint.sessions[idx].sessionKey = resolvedSessionKey
            }
            checkpoint.sessions[idx].title = displayTitle
            checkpoint.sessions[idx].isGroup = isGroup
            checkpoint.sessions[idx].kind = kind
            if checkpoint.sessions[idx].avatarHash == nil {
                checkpoint.sessions[idx].avatarHash = avatarHash
            }
            return idx
        }

        if let ownerIdx = checkpoint.sessions.firstIndex(where: { $0.sessionKey == resolvedSessionKey }) {
            checkpoint.sessions[ownerIdx].title = displayTitle
            checkpoint.sessions[ownerIdx].isGroup = checkpoint.sessions[ownerIdx].isGroup || isGroup
            checkpoint.sessions[ownerIdx].kind = kind
            checkpoint.sessions[ownerIdx].status = .inProgress
            return ownerIdx
        }

        let syntheticRow = DiscoveredSidebarRow(
            id: resolvedSessionKey,
            title: displayTitle,
            sessionKey: resolvedSessionKey,
            kind: kind,
            avatarHash: avatarHash
        )
        let newIdx = upsertDiscoveredRow(syntheticRow, settings: settings)
        checkpoint.sessions[newIdx].isGroup = isGroup
        checkpoint.sessions[newIdx].status = .inProgress
        return newIdx
    }

    // MARK: - Helpers

    private func finalizeRunState(settings: VaultSettings, reachedEndOfSidebar: Bool) async {
        if stopRequested {
            runState = .cancelled
            checkpoint.runState = .cancelled
            checkpoint.lastPauseReason = "用户已手动停止，已保存全部进度"
        } else if pauseRequested || autoScroller.didUserIntervene || checkpoint.lastPauseReason != nil || !CaptureBoundary.sessionAvailable() {
            runState = .paused
            checkpoint.runState = .paused
            if checkpoint.lastPauseReason == nil {
                checkpoint.lastPauseReason = autoScroller.didUserIntervene
                    ? "检测到鼠标或键盘操作，已自动暂停并保存断点"
                    : "已暂停并保存断点，随时可一键继续"
            }
        } else if reachedEndOfSidebar {
            runState = .completed
            checkpoint.runState = .completed
            checkpoint.lastPauseReason = nil
        } else {
            runState = .paused
            checkpoint.runState = .paused
        }

        try? await checkpointStore.saveCheckpoint(checkpoint, in: settings.exportDirectoryURL)
        _ = try? await checkpointStore.rebuildManifest(in: settings.exportDirectoryURL, checkpoint: checkpoint)
        syncTelemetryTotalsFromCheckpoint()

        switch runState {
        case .completed:
            lastStatusMessage = "全量导出完成：共完成 \(checkpoint.completedSessionCount) 个会话，累计 \(checkpoint.totalMessages) 条消息"
        case .paused:
            lastStatusMessage = checkpoint.lastPauseReason ?? "已暂停并保存断点"
        case .cancelled:
            lastStatusMessage = "已停止导出（已导出的 \(checkpoint.completedSessionCount) 个会话已安全落盘）"
        default:
            break
        }
        telemetry.currentPhaseText = lastStatusMessage
        onVaultDataUpdated?()
    }

    private func shouldHaltWholeRun() -> Bool {
        pauseRequested || stopRequested || autoScroller.didUserIntervene || !CaptureBoundary.sessionAvailable()
    }

    private func shouldStopCurrentChat() -> Bool {
        shouldHaltWholeRun() || skipCurrentChatRequested
    }

    private func persistCheckpointAsync() {
        let cp = checkpoint
        let rootDir = settingsProvider().exportDirectoryURL
        let store = checkpointStore
        Task {
            try? await store.saveCheckpoint(cp, in: rootDir)
        }
    }

    private func syncTelemetryTotalsFromCheckpoint() {
        telemetry.completedChats = checkpoint.completedSessionCount
        telemetry.totalEligibleChats = max(checkpoint.eligibleSessionCount, telemetry.completedChats)
        telemetry.totalExportedMessages = checkpoint.totalMessages
        telemetry.totalExportedImages = checkpoint.totalImages
        telemetry.totalEnrichedLinks = checkpoint.totalEnrichedLinks
        telemetry.totalUpgradedOriginals = checkpoint.totalUpgradedOriginals
    }

    private func updateCurrentChatTelemetry(
        draft: ChatSessionDraft,
        step: Int,
        enrichedLinks: Int,
        upgradedOriginals: Int,
        phase: String
    ) {
        telemetry.currentChatStep = step
        telemetry.currentChatMessages = draft.nonGapMessageCount
        telemetry.currentChatImages = draft.messages.filter { !$0.isGapMarker && $0.text.hasPrefix("[图片] @") }.count
        telemetry.currentChatEnrichedLinks = enrichedLinks
        telemetry.currentChatUpgradedOriginals = upgradedOriginals
        telemetry.currentPhaseText = phase
    }

    private static func medianRowYDelta(
        before: [DiscoveredSidebarRow],
        after: [DiscoveredSidebarRow]
    ) -> Double? {
        var deltas: [Double] = []
        for b in before {
            if let match = after.first(where: { $0.sessionKey == b.sessionKey }) {
                deltas.append(match.normalizedCenterY - b.normalizedCenterY)
            }
        }
        guard !deltas.isEmpty else { return nil }
        deltas.sort()
        return deltas[deltas.count / 2]
    }

    private nonisolated static func meaningfulWindowTitle(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        if trimmed == "微信" || trimmed.lowercased() == "wechat" || trimmed == "当前微信会话" { return nil }
        return trimmed
    }

    private static func canonicalTitleKey(_ title: String) -> String {
        let norm = TextSanitizer.normalizeTitle(title)
        let canon = norm.isEmpty ? TextSanitizer.singleLine(title) : norm
        return TextSanitizer.sha256Prefix(canon, length: 16)
    }

    private static func cleanupDiscardedCrops(createdPaths: Set<String>, retainedMessages: [ChatMessage]) {
        guard !createdPaths.isEmpty else { return }
        var retained = Set<String>()
        for msg in retainedMessages where !msg.isGapMarker {
            guard msg.text.hasPrefix("[图片] @") else { continue }
            let raw = String(msg.text.dropFirst("[图片] @".count))
                .split(whereSeparator: \.isNewline)
                .first
                .map(String.init)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !raw.isEmpty else { continue }
            let expanded = (raw as NSString).expandingTildeInPath
            retained.insert(expanded)
            retained.insert(URL(fileURLWithPath: expanded).standardizedFileURL.path)
            retained.insert(URL(fileURLWithPath: expanded).lastPathComponent)
        }
        for path in createdPaths where path.contains("/attachments/img_") {
            let std = URL(fileURLWithPath: path).standardizedFileURL.path
            let name = URL(fileURLWithPath: path).lastPathComponent
            if retained.contains(path) || retained.contains(std) || retained.contains(name) {
                continue
            }
            var st = stat()
            if lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
    }
}
