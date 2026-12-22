import SwiftUI
import WeChatVaultCore

public struct ComplianceAndStorageView: View {
    @ObservedObject var appState: VaultAppState
    @State private var newExcludedTitle: String = ""

    private static let primaryGreen = Color(red: 0.08, green: 0.50, blue: 0.24)

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                storageDirectoryCard
                integrityAuditCard
                privacyAndExclusionsCard
                compliancePledgeCard
            }
            .padding(24)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Storage Directory

    private var storageDirectoryCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("本地合规归档存储目录", systemImage: "folder.badge.gearshape")
                    .font(.headline)
                Spacer()
                Text("与 WeChat for Agent / wechat-ctx 互通")
                    .font(.caption)
                    .foregroundStyle(Self.primaryGreen)
            }

            HStack {
                Text(appState.settings.displayExportPath)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .windowBackgroundColor)))

                Button("在 Finder 打开") {
                    appState.openExportDirectoryInFinder()
                }
                .buttonStyle(.bordered)

                Button("更改目录…") {
                    appState.chooseExportDirectory()
                }
                .buttonStyle(.bordered)
                .disabled(appState.exporter.isBusy)
            }

            Text("目录结构：`chats/*.md`（Markdown）· `jsonl/*.jsonl`（结构化 JSONL）· `attachments/`（原图与裁图去重存储）· `vault/checkpoint.json`（断点）· `vault/MANIFEST.json`（SHA-256 清单）。所有目录 `0700`、所有文件 `0600`。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.08), lineWidth: 1))
    }

    // MARK: - Integrity & Permissions Audit

    private var integrityAuditCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("完整性校验与权限审计（SHA-256 + 0700/0600 + 防符号链接）", systemImage: "checkmark.seal.fill")
                    .font(.headline)
                Spacer()
                Button {
                    appState.runIntegrityAudit()
                } label: {
                    Label("立即校验", systemImage: "magnifyingglass")
                }
                .buttonStyle(.bordered)
                .disabled(appState.isAuditing)

                Button {
                    appState.repairPermissionsAndSyncManifest()
                } label: {
                    Label("修复权限并补齐 JSONL / 清单", systemImage: "wrench.and.screwdriver")
                }
                .buttonStyle(.borderedProminent)
                .tint(Self.primaryGreen)
                .disabled(appState.isAuditing || appState.exporter.isBusy)
            }

            if let report = appState.integrityReport {
                HStack(spacing: 14) {
                    Label(
                        report.isHealthy ? "校验通过" : "发现 \(report.errorCount) 项错误",
                        systemImage: report.isHealthy ? "checkmark.circle.fill" : "xmark.octagon.fill"
                    )
                    .foregroundStyle(report.isHealthy ? Self.primaryGreen : .red)
                    .font(.subheadline.weight(.semibold))

                    Text("MD: \(report.checkedMarkdownFiles)")
                    Text("JSONL: \(report.checkedJSONLFiles)")
                    Text("附件: \(report.checkedAttachments)")
                    Text("提醒: \(report.warningCount)")
                    Spacer()
                    Text(report.checkedAt.formatted(date: .omitted, time: .standard))
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                if !report.issues.isEmpty {
                    let orderedIssues = report.issues.sorted { lhs, rhs in
                        if lhs.severity != rhs.severity {
                            return lhs.severity == .error
                        }
                        return lhs.relativePath < rhs.relativePath
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(orderedIssues.prefix(12)) { issue in
                            HStack(spacing: 8) {
                                Image(systemName: issue.severity == .error ? "xmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(issue.severity == .error ? .red : .orange)
                                Text(issue.relativePath)
                                    .font(.caption.monospaced())
                                Text(issue.message)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                        }
                        if orderedIssues.count > 12 {
                            Text("…以及其余 \(orderedIssues.count - 12) 项未展开")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .windowBackgroundColor)))
                }
            } else {
                Text("点击「立即校验」检查本地全部归档文件的权限边界、防软链接隔离以及 MANIFEST.json 的 SHA-256 哈希一致性；点击「修复权限并补齐 JSONL / 清单」可为历史归档补齐 JSONL 并重建清单。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.08), lineWidth: 1))
    }

    // MARK: - Privacy Redaction & Exclusions

    private var privacyAndExclusionsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("本地隐私脱敏与会话屏蔽名单", systemImage: "lock.shield")
                .font(.headline)

            Toggle("导出落盘前在本地自动脱敏敏感信息（手机号 / 邮箱 / 证件号 / 银行卡 / API Key）", isOn: Binding(
                get: { appState.settings.redaction.enabled },
                set: { enabled in appState.updateSettings { $0.redaction.enabled = enabled } }
            ))
            .disabled(appState.exporter.isBusy)

            if appState.settings.redaction.enabled {
                HStack(spacing: 16) {
                    Toggle("手机号", isOn: Binding(
                        get: { appState.settings.redaction.redactPhone },
                        set: { v in appState.updateSettings { $0.redaction.redactPhone = v } }
                    ))
                    Toggle("邮箱", isOn: Binding(
                        get: { appState.settings.redaction.redactEmail },
                        set: { v in appState.updateSettings { $0.redaction.redactEmail = v } }
                    ))
                    Toggle("身份证号", isOn: Binding(
                        get: { appState.settings.redaction.redactIDCard },
                        set: { v in appState.updateSettings { $0.redaction.redactIDCard = v } }
                    ))
                    Toggle("银行卡", isOn: Binding(
                        get: { appState.settings.redaction.redactBankCard },
                        set: { v in appState.updateSettings { $0.redaction.redactBankCard = v } }
                    ))
                    Toggle("API Key", isOn: Binding(
                        get: { appState.settings.redaction.redactAPIKeys },
                        set: { v in appState.updateSettings { $0.redaction.redactAPIKeys = v } }
                    ))
                }
                .font(.caption)
                .toggleStyle(.checkbox)
                .disabled(appState.exporter.isBusy)
            }

            Divider()

            HStack {
                TextField("输入要永久屏蔽的联系人或群聊名称…", text: $newExcludedTitle)
                    .textFieldStyle(.roundedBorder)
                Button("加入屏蔽名单") {
                    let trimmed = newExcludedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    appState.updateSettings { s in
                        if !s.excludedTitles.contains(trimmed) {
                            s.excludedTitles.append(trimmed)
                        }
                    }
                    newExcludedTitle = ""
                }
                .buttonStyle(.bordered)
                .disabled(newExcludedTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if !appState.settings.excludedTitles.isEmpty || !appState.settings.excludedSessionKeys.isEmpty {
                    Button("全部清除") {
                        appState.clearAllExclusions()
                    }
                    .buttonStyle(.bordered)
                }
            }

            if !appState.settings.excludedTitles.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("已屏蔽会话名：").font(.caption).foregroundStyle(.secondary)
                    FlowChipStack(items: appState.settings.excludedTitles) { title in
                        appState.removeExcludedTitle(title)
                    }
                }
            }

            if !appState.settings.excludedSessionKeys.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("已按脱敏会话键屏蔽（sessionKey）：").font(.caption).foregroundStyle(.secondary)
                    FlowChipStack(items: appState.settings.excludedSessionKeys) { key in
                        appState.removeExcludedSessionKey(key)
                    }
                }
            }
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.08), lineWidth: 1))
    }

    // MARK: - Compliance Statement

    private var compliancePledgeCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("100% 本地合规架构边界", systemImage: "hand.raised.fill")
                .font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                complianceBullet("严格仅使用 macOS 官方接口（ScreenCaptureKit、Apple Vision、Accessibility、IOKit）")
                complianceBullet("绝不破解微信本地 SQLite 加密数据库、绝不提取内存密钥、绝不附加调试器、绝不重签或注入微信进程")
                complianceBullet("100% 离线运行，零网络外传，零整屏原始截图落盘（OCR 全程在内存中完成）")
                complianceBullet("注册 Alternate 级 http/https 链接接收器仅用于 Plan B 提取卡片真实链接，绝不接管系统默认浏览器")
                complianceBullet("本地归档目录严格执行 0700 / 0600 私有权限、原子落盘与符号链接穿越防护，随时可一键审计或清空")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.08), lineWidth: 1))
    }

    private func complianceBullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(Self.primaryGreen)
                .font(.caption)
                .padding(.top, 3)
            Text(text)
        }
    }
}

private struct FlowChipStack: View {
    let items: [String]
    let onRemove: (String) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(items, id: \.self) { item in
                HStack(spacing: 4) {
                    Text(item)
                        .font(.caption)
                        .lineLimit(1)
                    Button {
                        onRemove(item)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption2)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.secondary.opacity(0.14)))
            }
        }
    }
}
