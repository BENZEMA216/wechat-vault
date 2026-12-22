import SwiftUI
import WeChatCaptureEngine
import WeChatForAgentCore
import WeChatVaultCore

public struct ExportCenterView: View {
    @ObservedObject var appState: VaultAppState
    @State private var queueFilter: QueueFilter = .all
    @State private var queueSearch: String = ""

    private enum QueueFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case pending = "待导出"
        case completed = "已完成"
        case skipped = "已跳过"
        var id: String { rawValue }
    }

    private var exporter: FullVaultExporter { appState.exporter }
    private var checkpoint: VaultCheckpoint { exporter.checkpoint }
    private var telemetry: VaultLiveTelemetry { exporter.telemetry }

    private static let primaryGreen = Color(red: 0.08, green: 0.50, blue: 0.24) // WCAG AA ~5.2:1 with white

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                readinessHeaderStrip
                if appState.hasCorruptSettingsSentinel {
                    corruptSettingsBanner
                }
                heroControlCard
                if exporter.isBusy || !checkpoint.sessions.isEmpty {
                    liveProgressCard
                }
                sessionQueueCard
            }
            .padding(24)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - 1. Readiness & Permission Strip

    private var readinessHeaderStrip: some View {
        HStack(spacing: 10) {
            statusPill(
                title: appState.hasWeChatWindow ? "微信主窗口就绪" : (appState.isWeChatRunning ? "微信已运行（请切至主窗）" : "未检测到微信"),
                ok: appState.hasWeChatWindow,
                actionLabel: appState.hasWeChatWindow ? nil : "打开微信",
                action: { appState.openWeChat() }
            )
            statusPill(
                title: appState.hasScreenRecording ? "屏幕录制已授权" : "需开启屏幕录制",
                ok: appState.hasScreenRecording,
                actionLabel: appState.hasScreenRecording ? nil : "一键引导",
                action: { appState.openPermissionGuide(for: .screenCapture) }
            )
            statusPill(
                title: appState.hasAccessibility ? "辅助功能已授权" : "需开启辅助功能",
                ok: appState.hasAccessibility,
                actionLabel: appState.hasAccessibility ? nil : "一键引导",
                action: { appState.openPermissionGuide(for: .accessibility) }
            )
            Spacer()
            Button {
                appState.refreshEnvironmentStatus()
            } label: {
                Label("刷新状态", systemImage: "arrow.clockwise")
                    .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private func statusPill(title: String, ok: Bool, actionLabel: String?, action: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ok ? Self.primaryGreen : Color.orange)
                .font(.caption)
            Text(title)
                .font(.caption.weight(.medium))
            if let actionLabel {
                Button(actionLabel, action: action)
                    .buttonStyle(.link)
                    .font(.caption.weight(.semibold))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(ok ? Self.primaryGreen.opacity(0.25) : Color.orange.opacity(0.45), lineWidth: 1)
        )
    }

    private var corruptSettingsBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.title3)
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 2) {
                Text("检测到配置文件异常，已启用 fail-closed 隐私保护（已暂停导出）")
                    .font(.callout.weight(.semibold))
                Text("损坏原件已自动备份为 settings.json.corrupt-*。请核对隐私与屏蔽设置后点击恢复安全配置。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("确认并恢复安全配置") {
                appState.confirmRecoverFromCorruptSettings()
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .controlSize(.small)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.red.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.red.opacity(0.35), lineWidth: 1))
    }

    // MARK: - 2. Primary Hero Control Card

    private var heroControlCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("一键全量合规导出微信聊天记录")
                            .font(.title2.weight(.semibold))
                        Text("100% 本地 · 零破解")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Self.primaryGreen.opacity(0.14)))
                            .foregroundStyle(Self.primaryGreen)
                    }
                    Text("自动遍历微信左侧全部私聊与群聊，逐个上滚至真实历史顶部并实时双格式落盘（Markdown + JSONL + 原图/链接附件）至 \(appState.settings.displayExportPath)。移动鼠标或按任意键随时安全暂停并保存断点。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }

            // Action Buttons Row
            HStack(spacing: 10) {
                if exporter.isBusy {
                    Button {
                        appState.pauseExport()
                    } label: {
                        Label("暂停并保存断点", systemImage: "pause.fill")
                            .font(.body.weight(.semibold))
                            .padding(.horizontal, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.large)

                    if exporter.runState == .running {
                        Button {
                            appState.skipCurrentChat()
                        } label: {
                            Label("跳过当前会话", systemImage: "forward.end.fill")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                    }

                    Button(role: .destructive) {
                        appState.stopExport()
                    } label: {
                        Label("停止", systemImage: "stop.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                } else {
                    Button {
                        appState.startOrResumeFullExport(forceFullRescan: false)
                    } label: {
                        Label(primaryStartButtonTitle, systemImage: hasResumableCheckpoint ? "play.fill" : "arrow.down.circle.fill")
                            .font(.body.weight(.semibold))
                            .padding(.horizontal, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Self.primaryGreen)
                    .controlSize(.large)

                    Button {
                        appState.scanSidebarOnly()
                    } label: {
                        Label("先扫描会话清单", systemImage: "list.bullet.rectangle")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    Button {
                        appState.exportCurrentOpenChatOnly(forceIgnoreIncremental: false)
                    } label: {
                        Label("仅导出当前打开会话", systemImage: "bubble.left.and.bubble.right")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    if !checkpoint.sessions.isEmpty {
                        Button {
                            appState.startOrResumeFullExport(forceFullRescan: true)
                        } label: {
                            Label("从头全量重扫", systemImage: "arrow.counterclockwise")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                    }
                }
                Spacer()
            }

            Divider()

            // Quick Policy Toggles Grid
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], spacing: 10) {
                Toggle(isOn: Binding(
                    get: { appState.settings.enablePlanBEnrichment },
                    set: { v in appState.updateSettings { $0.enablePlanBEnrichment = v } }
                )) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("全程深度补全原图与真实链接（Plan B）").font(.callout.weight(.medium))
                        Text("右键提取卡片真实 URL（经 打开方式 > WeChat Vault）及高清原图").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .disabled(exporter.isBusy)

                Toggle(isOn: Binding(
                    get: { appState.settings.skipSystemAccounts },
                    set: { v in appState.updateSettings { $0.skipSystemAccounts = v } }
                )) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("自动跳过系统号与服务通知").font(.callout.weight(.medium))
                        Text("跳过微信支付/服务通知/订阅号/微信运动/折叠群聊，保留文件传输助手").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .disabled(exporter.isBusy)

                Toggle(isOn: Binding(
                    get: { appState.settings.incrementalEarlyStop },
                    set: { v in appState.updateSettings { $0.incrementalEarlyStop = v } }
                )) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("增量早停加速（续导推荐）").font(.callout.weight(.medium))
                        Text("已导到顶的会话再次运行时，连续重叠已归档消息即自动停止").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .disabled(exporter.isBusy)

                Toggle(isOn: Binding(
                    get: { appState.settings.preventDisplaySleep && appState.settings.showFloatingHUD },
                    set: { v in
                        appState.updateSettings {
                            $0.preventDisplaySleep = v
                            $0.showFloatingHUD = v
                        }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("导出期间防息屏休眠 + 顶部悬浮进度条").font(.callout.weight(.medium))
                        Text("支持午休/夜间挂机跑完全量，动鼠或按键立即让权并保存断点").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .disabled(exporter.isBusy)
            }
            .toggleStyle(.checkbox)
        }
        .padding(20)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var hasResumableCheckpoint: Bool {
        checkpoint.remainingSessionCount > 0 && checkpoint.completedSessionCount > 0
    }

    private var primaryStartButtonTitle: String {
        if hasResumableCheckpoint {
            return "继续上次全量导出（剩余 \(checkpoint.remainingSessionCount) 个会话）"
        }
        if !checkpoint.sessions.isEmpty && checkpoint.remainingSessionCount == 0 {
            return "一键增量更新全部会话"
        }
        return "一键导出全部聊天记录"
    }

    // MARK: - 3. Live Progress & Telemetry Card

    private var liveProgressCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 9, height: 9)
                    Text(exporter.runState.displayName)
                        .font(.headline)
                    if !telemetry.currentChatTitle.isEmpty && exporter.runState == .running {
                        Text("· 正在处理「\(telemetry.currentChatTitle)」")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if let lastFlush = telemetry.lastFlushAt {
                    Text("最近断点刷盘：\(lastFlush.formatted(date: .omitted, time: .standard))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            let total = max(1, telemetry.totalEligibleChats)
            let done = min(telemetry.completedChats, total)
            ProgressView(value: Double(done), total: Double(total))
                .tint(Self.primaryGreen)

            HStack {
                Text(telemetry.currentPhaseText.isEmpty ? exporter.lastStatusMessage : telemetry.currentPhaseText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text("\(telemetry.completedChats) / \(telemetry.totalEligibleChats) 个会话")
                    .font(.caption.monospacedDigit().weight(.semibold))
            }

            HStack(spacing: 12) {
                metricBox(title: "累计导出消息", value: "\(telemetry.totalExportedMessages)", icon: "text.bubble")
                metricBox(title: "已存图片附件", value: "\(telemetry.totalExportedImages)", icon: "photo")
                metricBox(title: "提取真实链接", value: "\(telemetry.totalEnrichedLinks)", icon: "link")
                metricBox(title: "升级高清原图", value: "\(telemetry.totalUpgradedOriginals)", icon: "sparkles")
            }

            if let pauseReason = checkpoint.lastPauseReason, exporter.runState == .paused {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill").foregroundStyle(.orange)
                    Text(pauseReason).font(.caption).foregroundStyle(.primary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.10)))
            }
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var statusDotColor: Color {
        switch exporter.runState {
        case .running, .scanning: return Self.primaryGreen
        case .paused: return .orange
        case .completed: return .blue
        case .error: return .red
        default: return .secondary
        }
    }

    private func metricBox(title: String, value: String, icon: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(Self.primaryGreen)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(value)
                    .font(.title3.monospacedDigit().weight(.semibold))
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .windowBackgroundColor)))
    }

    // MARK: - 4. Session Queue Table

    private var sessionQueueCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("会话导出队列（\(checkpoint.sessions.count)）")
                    .font(.headline)

                Picker("", selection: $queueFilter) {
                    ForEach(QueueFilter.allCases) { f in
                        Text(f.rawValue).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 260)

                TextField("筛选会话名…", text: $queueSearch)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 180)

                Spacer()

                if !checkpoint.sessions.isEmpty && !exporter.isBusy {
                    Button("全选聊天") { exporter.setAllChatsSelected(true) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    Button("重置队列") { appState.resetCheckpoint() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }

            if filteredSessions.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.title)
                        .foregroundStyle(.secondary)
                    Text(checkpoint.sessions.isEmpty
                         ? "尚未扫描会话列表：直接点击上方「一键导出全部聊天记录」或「先扫描会话清单」即可自动发现微信中的全部聊天。"
                         : "当前筛选条件下没有匹配的会话。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
            } else {
                LazyVStack(spacing: 6) {
                    ForEach(filteredSessions) { item in
                        sessionQueueRow(item)
                    }
                }
            }
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var filteredSessions: [VaultSessionProgress] {
        let q = queueSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return checkpoint.sessions.filter { item in
            let filterMatch: Bool
            switch queueFilter {
            case .all: filterMatch = true
            case .pending: filterMatch = item.selectedForExport && (item.status == .pending || item.status == .paused || item.status == .inProgress)
            case .completed: filterMatch = item.status == .completed
            case .skipped: filterMatch = item.status == .skipped || !item.selectedForExport
            }
            guard filterMatch else { return false }
            if q.isEmpty { return true }
            return item.title.lowercased().contains(q)
        }
    }

    private func sessionQueueRow(_ item: VaultSessionProgress) -> some View {
        HStack(spacing: 12) {
            Toggle("", isOn: Binding(
                get: { item.selectedForExport },
                set: { _ in exporter.toggleSessionSelection(sessionKey: item.sessionKey) }
            ))
            .labelsHidden()
            .toggleStyle(.checkbox)
            .disabled(exporter.isBusy)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.title)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    if item.isGroup {
                        tinyTag("群聊", color: .blue)
                    } else if item.kind == .systemAccount {
                        tinyTag("系统号", color: .secondary)
                    } else if item.kind == .fileTransfer {
                        tinyTag("文件助手", color: .teal)
                    }
                    if item.reachedTop {
                        tinyTag(item.incrementalCaughtUp ? "增量已同步" : "已到历史顶部", color: Self.primaryGreen)
                    }
                }
                HStack(spacing: 10) {
                    if item.messageCount > 0 {
                        Text("\(item.messageCount) 条消息")
                    }
                    if item.imageCount > 0 {
                        Text("\(item.imageCount) 图")
                    }
                    if item.enrichedLinkCount > 0 {
                        Text("\(item.enrichedLinkCount) 链接")
                    }
                    if let earliest = item.earliestTimeLabel, let latest = item.latestTimeLabel {
                        Text("\(earliest.prefix(10)) ~ \(latest.prefix(10))")
                    } else if let sideTime = item.lastSidebarTimeLabel {
                        Text("最近：\(sideTime)")
                    }
                    if let err = item.lastError {
                        Text(err).foregroundStyle(.red)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()

            sessionStatusBadge(item.status)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(item.status == .inProgress ? Self.primaryGreen.opacity(0.08) : Color(nsColor: .windowBackgroundColor))
        )
    }

    private func tinyTag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.14)))
            .foregroundStyle(color)
    }

    private func sessionStatusBadge(_ status: VaultSessionStatus) -> some View {
        let color: Color
        switch status {
        case .completed: color = Self.primaryGreen
        case .inProgress: color = .blue
        case .paused: color = .orange
        case .failed: color = .red
        case .skipped: color = .secondary
        case .pending: color = .primary.opacity(0.65)
        }
        return Text(status.displayName)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.12)))
    }
}
