import AppKit
import SwiftUI
import WeChatCaptureEngine
import WeChatVaultCore

/// Non-activating compact top-right HUD shown while WeChat is frontmost during active full export,
/// so the user always sees live progress without stealing focus or touching WeChat's chat canvas.
@MainActor
public final class FloatingProgressHUDController {
    private var panel: NSPanel?
    private var hosting: NSHostingView<FloatingHUDContent>?

    public init() {}

    public func update(
        telemetry: VaultLiveTelemetry,
        runState: VaultRunState,
        onPause: @escaping () -> Void
    ) {
        let content = FloatingHUDContent(
            telemetry: telemetry,
            runState: runState,
            onPause: onPause
        )
        if let hosting {
            hosting.rootView = content
        } else {
            let p = NonActivatingHUDPanel(
                contentRect: NSRect(x: 0, y: 0, width: 340, height: 54),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.level = .floating
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.isMovableByWindowBackground = true

            let host = NSHostingView(rootView: content)
            host.frame = NSRect(x: 0, y: 0, width: 340, height: 54)
            p.contentView = host
            self.panel = p
            self.hosting = host
            positionTopRight(p)
        }
        panel?.orderFrontRegardless()
    }

    public func hide() {
        panel?.orderOut(nil)
    }

    private func positionTopRight(_ panel: NSPanel) {
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }
        let x = visible.maxX - panel.frame.width - 16
        let y = visible.maxY - panel.frame.height - 12
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }
}

private final class NonActivatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct FloatingHUDContent: View {
    let telemetry: VaultLiveTelemetry
    let runState: VaultRunState
    let onPause: () -> Void

    private static let primaryGreen = Color(red: 0.08, green: 0.50, blue: 0.24)

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(Self.primaryGreen)
                .frame(width: 9, height: 9)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(runState == .scanning ? "WeChat Vault · 扫描会话" : "WeChat Vault · \(telemetry.completedChats)/\(max(1, telemetry.totalEligibleChats))")
                        .font(.caption.weight(.semibold))
                    if !telemetry.currentChatTitle.isEmpty {
                        Text(telemetry.currentChatTitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Text(telemetry.currentPhaseText.isEmpty ? "动鼠或按键随时暂停" : telemetry.currentPhaseText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button("暂停") {
                onPause()
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(width: 340, height: 54)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.ultraThinMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Self.primaryGreen.opacity(0.35), lineWidth: 1)
        )
    }
}
