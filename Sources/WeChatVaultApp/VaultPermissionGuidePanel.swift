import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WeChatCaptureEngine

/// Compact floating drag-to-System-Settings permission helper for WeChat Vault.
@MainActor
public final class VaultPermissionGuideController {
    private var panel: NSPanel?

    public init() {}

    public func show(for pane: SystemSettingsPrivacyPane, onStatusChanged: @escaping () -> Void) {
        openSystemSettings(for: pane)

        let view = VaultPermissionGuideView(
            pane: pane,
            onOpenSettingsAgain: { [weak self] in
                self?.openSystemSettings(for: pane)
            },
            onResetStaleTCC: { [weak self] in
                guard let bundleID = Bundle.main.bundleIdentifier,
                      let plan = TCCResetPlan.make(for: pane, bundleIdentifier: bundleID)
                else {
                    self?.openSystemSettings(for: pane)
                    return
                }
                Task { @MainActor [weak self] in
                    await Task.detached(priority: .userInitiated) {
                        let proc = Process()
                        proc.executableURL = URL(fileURLWithPath: plan.executablePath)
                        proc.arguments = plan.arguments
                        proc.standardInput = FileHandle.nullDevice
                        proc.standardOutput = FileHandle.nullDevice
                        proc.standardError = FileHandle.nullDevice
                        do {
                            try proc.run()
                            let deadline = Date().addingTimeInterval(5.0)
                            while proc.isRunning && Date() < deadline {
                                try? await Task.sleep(nanoseconds: 50_000_000)
                            }
                            if proc.isRunning {
                                proc.terminate()
                            }
                            proc.waitUntilExit()
                        } catch {
                            // Never call waitUntilExit() when launch failed.
                        }
                    }.value
                    self?.openSystemSettings(for: pane)
                    onStatusChanged()
                }
            },
            onRelaunch: {
                if let plan = AppRelaunchPlan.make(bundleURL: Bundle.main.bundleURL) {
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: plan.executablePath)
                    proc.arguments = plan.arguments
                    proc.standardInput = FileHandle.nullDevice
                    proc.standardOutput = FileHandle.nullDevice
                    proc.standardError = FileHandle.nullDevice
                    do {
                        try proc.run()
                        NSApp.terminate(nil)
                    } catch {
                        // Do not terminate if relaunch helper failed to spawn.
                    }
                }
            },
            onClose: { [weak self] in
                self?.panel?.orderOut(nil)
                onStatusChanged()
            }
        )

        if let panel {
            panel.contentView = NSHostingView(rootView: view)
            panel.makeKeyAndOrderFront(nil)
            return
        }

        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 292, height: 268),
            styleMask: [.titled, .closable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        p.title = "权限快捷引导 · WeChat Vault"
        p.level = .floating
        p.isReleasedWhenClosed = false
        p.contentView = NSHostingView(rootView: view)
        p.center()
        self.panel = p
        p.makeKeyAndOrderFront(nil)
    }

    private func openSystemSettings(for pane: SystemSettingsPrivacyPane) {
        let isRunning = !NSRunningApplication.runningApplications(
            withBundleIdentifier: SystemSettingsNavigator.systemSettingsBundleID
        ).isEmpty
        let steps = SystemSettingsNavigator.navigationSteps(for: pane, isSystemSettingsRunning: isRunning)
        Task { @MainActor in
            for step in steps {
                if step.delayMilliseconds > 0 {
                    try? await Task.sleep(nanoseconds: step.delayMilliseconds * 1_000_000)
                }
                NSWorkspace.shared.open(step.url)
            }
        }
    }
}

private struct VaultPermissionGuideView: View {
    let pane: SystemSettingsPrivacyPane
    let onOpenSettingsAgain: () -> Void
    let onResetStaleTCC: () -> Void
    let onRelaunch: () -> Void
    let onClose: () -> Void

    private static let primaryGreen = Color(red: 0.08, green: 0.50, blue: 0.24)

    var body: some View {
        VStack(spacing: 14) {
            Text(pane == .screenCapture ? "授予「屏幕录制」权限" : "授予「辅助功能」权限")
                .font(.headline)

            Text("将下方 WeChat Vault 图标直接拖入右侧「系统设置」列表中，或点击列表底部的「+」号选择 /Applications/WeChat Vault.app。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            VStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 56, height: 56)
                Text("拖我进系统设置")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Self.primaryGreen)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Self.primaryGreen.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.2, dash: [5, 3]))
                    .foregroundStyle(Self.primaryGreen.opacity(0.5))
            )
            .onDrag {
                guard let url = DraggableAppBundleValidator.validatedBundleURL(Bundle.main.bundleURL) else {
                    return NSItemProvider()
                }
                return NSItemProvider(object: url as NSURL)
            }

            HStack(spacing: 8) {
                Button("打开系统设置", action: onOpenSettingsAgain)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("重置旧签名记录", action: onResetStaleTCC)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }

            HStack(spacing: 8) {
                Button("授权后重启生效", action: onRelaunch)
                    .buttonStyle(.borderedProminent)
                    .tint(Self.primaryGreen)
                    .controlSize(.small)
                Button("完成", action: onClose)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(18)
        .frame(width: 292)
    }
}
