import SwiftUI
import WeChatForAgentCore
import WeChatVaultCore

public struct LocalVaultBrowserView: View {
    @ObservedObject var appState: VaultAppState

    private static let primaryGreen = Color(red: 0.08, green: 0.50, blue: 0.24)

    public var body: some View {
        HSplitView {
            leftListColumn
                .frame(minWidth: 250, idealWidth: 290, maxWidth: 360)
            rightTranscriptColumn
                .frame(minWidth: 420, maxWidth: .infinity)
        }
    }

    private var leftListColumn: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                HStack {
                    Text("本地已归档（\(appState.archivedChats.count)）")
                        .font(.headline)
                    Spacer()
                    Button {
                        Task { await appState.refreshArchiveAndManifest() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("刷新本地归档")
                }
                TextField("搜索会话名或摘要…", text: $appState.archiveSearchQuery)
                    .textFieldStyle(.roundedBorder)
            }
            .padding(12)

            Divider()

            if appState.filteredArchivedChats.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "archivebox")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text(appState.archivedChats.isEmpty ? "本地归档目录暂无聊天记录" : "未找到匹配的会话")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(appState.filteredArchivedChats, selection: Binding(
                    get: { appState.selectedArchiveID },
                    set: { newID in
                        if let newID, let chat = appState.archivedChats.first(where: { $0.id == newID }) {
                            appState.selectArchive(chat)
                        }
                    }
                )) { chat in
                    archiveListRow(chat)
                        .tag(chat.id)
                }
                .listStyle(.inset)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func archiveListRow(_ chat: ExportedChatSummary) -> some View {
        let entry = appState.manifestEntry(for: chat)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(chat.title)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Spacer()
                Text("\(chat.messageCount) 条")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                if let range = chat.dateRange, !range.isEmpty {
                    Text(range)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if entry?.reachedTop == true {
                    Text("完整")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Self.primaryGreen.opacity(0.14)))
                        .foregroundStyle(Self.primaryGreen)
                }
                if appState.hasJSONLMirror(for: chat) {
                    Text("JSONL")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.blue.opacity(0.12)))
                        .foregroundStyle(.blue)
                }
                if chat.redacted {
                    Text("已脱敏")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.orange.opacity(0.14)))
                        .foregroundStyle(.orange)
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var rightTranscriptColumn: some View {
        if let selectedID = appState.selectedArchiveID,
           let chat = appState.archivedChats.first(where: { $0.id == selectedID })
        {
            let entry = appState.manifestEntry(for: chat)
            VStack(spacing: 0) {
                // Header & Actions
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text(chat.title)
                                    .font(.title3.weight(.semibold))
                                if chat.isGroup {
                                    Text("群聊")
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(Color.blue.opacity(0.14)))
                                        .foregroundStyle(.blue)
                                }
                            }
                            HStack(spacing: 12) {
                                Text("\(chat.messageCount) 条消息")
                                if let range = chat.dateRange {
                                    Text(range)
                                        .lineLimit(1)
                                }
                                if let sha = entry?.markdownSHA256 {
                                    Text("SHA-256: \(sha.prefix(12))…")
                                        .font(.caption.monospaced())
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        HStack(spacing: 8) {
                            Button("复制给 Agent") {
                                appState.copyArchiveForAgent(chat)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Self.primaryGreen)
                            .controlSize(.small)
                            .fixedSize()

                            Button("显示 MD") {
                                appState.revealMarkdownInFinder(chat)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize()

                            Button("显示 JSONL") {
                                appState.revealJSONLInFinder(chat)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize()

                            Button(role: .destructive) {
                                appState.deleteAndExcludeArchive(chat)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(appState.exporter.isBusy)
                            .help(appState.exporter.isBusy ? "导出进行中暂不可删除" : "移入废纸篓并永久屏蔽此会话")
                        }
                    }
                }
                .padding(16)
                .background(Color(nsColor: .controlBackgroundColor))

                Divider()

                // Transcript Stream (indexed by offset to prevent SwiftUI duplicate-ID collisions on repeated messages)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(appState.selectedArchiveMessages.enumerated()), id: \.offset) { _, msg in
                            messageRowView(msg)
                        }
                    }
                    .padding(16)
                }
                .background(Color(nsColor: .windowBackgroundColor))
            }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("在左侧选择一个已归档会话以预览聊天内容")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func messageRowView(_ msg: ChatMessage) -> some View {
        if msg.isGapMarker {
            HStack {
                Spacer()
                Text(msg.text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.secondary.opacity(0.12)))
                Spacer()
            }
            .padding(.vertical, 4)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(msg.sender)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(msg.side == .selfUser ? Self.primaryGreen : .primary)
                    if let t = msg.timeLabel, !t.isEmpty {
                        Text(t)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                if let quote = msg.quoteText, !quote.isEmpty {
                    Text("引用：\(quote)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 8)
                        .overlay(
                            Rectangle()
                                .fill(Color.secondary.opacity(0.4))
                                .frame(width: 2),
                            alignment: .leading
                        )
                }
                Text(msg.text)
                    .font(.body)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(msg.side == .selfUser ? Self.primaryGreen.opacity(0.08) : Color(nsColor: .controlBackgroundColor))
            )
        }
    }
}
