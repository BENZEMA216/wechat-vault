import AppKit
import SwiftUI
import WeChatCaptureEngine
import WeChatVaultCore

@main
struct WeChatVaultDesktopApp: App {
    @NSApplicationDelegateAdaptor(VaultAppDelegate.self) var appDelegate
    @StateObject private var appState = VaultAppState()

    var body: some Scene {
        WindowGroup("WeChat Vault") {
            VaultMainWindow(appState: appState)
                .frame(minWidth: 880, minHeight: 620)
                .onAppear {
                    appDelegate.appState = appState
                }
        }
        .defaultSize(width: 1040, height: 720)
        .commands {
            CommandMenu("导出控制") {
                Button("一键开始 / 继续全量导出") {
                    appState.startOrResumeFullExport(forceFullRescan: false)
                }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(appState.exporter.isBusy)

                Button("暂停并保存断点") {
                    appState.pauseExport()
                }
                .keyboardShortcut(".", modifiers: [.command])
                .disabled(!appState.exporter.isBusy)

                Divider()

                Button("立即执行本地完整性校验") {
                    appState.selectedTab = .complianceStorage
                    appState.runIntegrityAudit()
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])
            }
        }
    }
}

@MainActor
final class VaultAppDelegate: NSObject, NSApplicationDelegate {
    weak var appState: VaultAppState?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Receives `http://` / `https://` URLs sent via macOS `打开方式 > WeChat Vault`
    /// during Plan B link-card enrichment without ever hijacking the user's default browser.
    func application(_ application: NSApplication, open urls: [URL]) {
        RichMediaLinkReceiver.shared.handleIncomingURLs(urls)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let state = appState, state.exporter.isBusy else {
            return .terminateNow
        }
        Task { @MainActor in
            await state.exporter.stopAndAwaitFlush(timeoutSeconds: 3.0)
            state.hudController.hide()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        appState?.exporter.requestStop()
        appState?.hudController.hide()
    }
}

private struct VaultMainWindow: View {
    @ObservedObject var appState: VaultAppState

    private static let primaryGreen = Color(red: 0.08, green: 0.50, blue: 0.24)

    var body: some View {
        NavigationSplitView {
            List(VaultNavTab.allCases, selection: $appState.selectedTab) { tab in
                Label(tab.title, systemImage: tab.symbolName)
                    .tag(tab)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 170, ideal: 196, max: 230)
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 4) {
                    Divider()
                    HStack(spacing: 6) {
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(Self.primaryGreen)
                        Text("WeChat Vault v0.1.0")
                            .font(.caption.weight(.semibold))
                    }
                    Text("100% 本地合规 · 离线运行")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        } detail: {
            ZStack(alignment: .bottom) {
                Group {
                    switch appState.selectedTab {
                    case .exportCenter:
                        ExportCenterView(appState: appState)
                    case .localArchive:
                        LocalVaultBrowserView(appState: appState)
                    case .complianceStorage:
                        ComplianceAndStorageView(appState: appState)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if let toast = appState.toastText {
                    HStack(spacing: 8) {
                        Image(systemName: appState.toastIsWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(appState.toastIsWarning ? Color.orange : Self.primaryGreen)
                        Text(toast)
                            .font(.callout.weight(.medium))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(.regularMaterial)
                            .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Color.primary.opacity(0.10), lineWidth: 1)
                    )
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: appState.toastText)
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button {
                    appState.openExportDirectoryInFinder()
                } label: {
                    Label("打开归档目录", systemImage: "folder")
                }
                .help("在 Finder 中打开 \(appState.settings.displayExportPath)")
            }
        }
    }
}
