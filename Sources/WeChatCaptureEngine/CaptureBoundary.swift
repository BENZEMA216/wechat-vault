import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation

public struct WeChatWindowInfo: Equatable, Sendable {
    public let windowID: CGWindowID
    public let ownerPID: pid_t
    public let frame: CGRect
    public let title: String
    public let isFrontmost: Bool
}

/// Inspects active console session, permissions, and visible WeChat chat windows strictly via official macOS APIs.
public enum CaptureBoundary {
    public static let chatBundleID = "com.tencent.xinWeChat"

    private static let ignoredExactTitles: Set<String> = [
        "朋友圈", "视频号", "小程序", "图片查看", "图片与视频", "文件预览",
        "设置", "偏好设置", "登录", "微信登录", "语音通话", "视频通话",
        "moments", "channels", "mini program", "settings", "preferences",
    ]
    private static let ignoredTitlePrefixes: [String] = [
        "图片查看", "图片与视频", "文件预览", "微信登录",
        "设置 -", "设置-", "偏好设置 -", "偏好设置-",
    ]

    static func isIgnoredWindowTitle(_ title: String) -> Bool {
        let lower = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        if ignoredExactTitles.contains(lower) { return true }
        return ignoredTitlePrefixes.contains(where: { lower.hasPrefix($0) })
    }

    public static func hasScreenCapturePermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    public static func requestScreenCapturePermission() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        return CGRequestScreenCaptureAccess()
    }

    public static func hasAccessibilityPermission() -> Bool {
        AXIsProcessTrusted()
    }

    @discardableResult
    public static func requestAccessibilityPermission(prompt: Bool = true) -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    public static func sessionAvailable() -> Bool {
        guard let properties = CGSessionCopyCurrentDictionary() as? [String: Any],
              properties[kCGSessionOnConsoleKey as String] as? Bool == true,
              properties["CGSSessionScreenIsLocked"] as? Bool != true,
              CGDisplayIsAsleep(CGMainDisplayID()) == 0 else {
            return false
        }
        return true
    }

    public static func isWeChatRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: chatBundleID).isEmpty
    }

    @MainActor
    @discardableResult
    public static func activateWeChat() -> Bool {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: chatBundleID).first else {
            return false
        }
        if app.isHidden {
            app.unhide()
        }
        return app.activate(options: [.activateAllWindows])
    }

    /// Returns the frontmost WeChat chat window if WeChat is currently active, or optionally the topmost visible WeChat chat window.
    public static func findWeChatChatWindow(requireFrontmost: Bool) -> WeChatWindowInfo? {
        guard sessionAvailable() else { return nil }
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: chatBundleID)
        let pids = Set(apps.filter { !$0.isHidden }.map(\.processIdentifier))
        guard !pids.isEmpty else { return nil }

        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let weChatIsFront = frontPID.map { pids.contains($0) } ?? false
        if requireFrontmost && !weChatIsFront {
            return nil
        }

        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else {
            return nil
        }

        for item in windows {
            guard (item[kCGWindowLayer as String] as? Int) == 0,
                  let pid = item[kCGWindowOwnerPID as String] as? pid_t,
                  pids.contains(pid),
                  let wid = item[kCGWindowNumber as String] as? CGWindowID,
                  let boundsDict = item[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 320, rect.height >= 320 else {
                continue
            }
            let title = (item[kCGWindowName as String] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if isIgnoredWindowTitle(title) {
                continue
            }
            return WeChatWindowInfo(
                windowID: wid,
                ownerPID: pid,
                frame: rect,
                title: title,
                isFrontmost: weChatIsFront
            )
        }
        return nil
    }

    /// Returns the topmost visible macOS System Settings window rect in CoreGraphics (top-left origin)
    /// coordinates. Inspects only PID + window bounds so it works even before Screen Recording is granted.
    public static func findSystemSettingsWindowCGFrame() -> CGRect? {
        let apps = NSRunningApplication.runningApplications(
            withBundleIdentifier: SystemSettingsNavigator.systemSettingsBundleID
        )
        let pids = Set(apps.filter { !$0.isHidden }.map(\.processIdentifier))
        guard !pids.isEmpty else { return nil }

        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else {
            return nil
        }

        for item in windows {
            guard (item[kCGWindowLayer as String] as? Int) == 0,
                  let pid = item[kCGWindowOwnerPID as String] as? pid_t,
                  pids.contains(pid),
                  let boundsDict = item[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 300, rect.height >= 300 else {
                continue
            }
            let alpha = (item[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard alpha > 0.05 else { continue }
            return rect
        }
        return nil
    }
}
