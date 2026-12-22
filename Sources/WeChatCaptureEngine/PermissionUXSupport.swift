import CoreGraphics
import Foundation

/// Visual severity style for non-activating floating confirmation toasts (`ToastOverlayPanel`).
public enum ToastOverlayStyle: Equatable, Sendable {
    case success
    case warning
    case error

    public var symbolName: String {
        switch self {
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "exclamationmark.circle.fill"
        }
    }

    public static func from(isError: Bool) -> ToastOverlayStyle {
        isError ? .error : .success
    }
}

/// Pure, view-independent payload for an overlay toast.
public struct ToastMessageSpec: Equatable, Sendable {
    public let title: String
    public let subtitle: String
    public let style: ToastOverlayStyle
    public let durationSeconds: Double

    public init(
        title: String,
        subtitle: String,
        style: ToastOverlayStyle,
        durationSeconds: Double = 1.7
    ) {
        self.title = title
        self.subtitle = subtitle
        self.style = style
        self.durationSeconds = durationSeconds
    }
}

/// Live snapshot of the two optional macOS TCC permissions used by WeChat for Agent.
public struct PermissionStatus: Equatable, Sendable {
    public let hasScreenRecording: Bool
    public let hasAccessibility: Bool

    public init(hasScreenRecording: Bool, hasAccessibility: Bool) {
        self.hasScreenRecording = hasScreenRecording
        self.hasAccessibility = hasAccessibility
    }

    public var isMissingAnyPermission: Bool {
        !hasScreenRecording || !hasAccessibility
    }

    public var allGranted: Bool {
        hasScreenRecording && hasAccessibility
    }
}

/// Actions exposed by permission recovery menus on the companion dock.
public enum PermissionMenuAction: Equatable, Sendable {
    case openPermissionGuide
    case openScreenRecordingSettings
    case openAccessibilitySettings
    case relaunchApp
    case revealAppInFinder
}

/// Pure, view-independent representation of a permission menu entry.
public enum PermissionMenuItem: Equatable, Sendable {
    case action(title: String, symbol: String, action: PermissionMenuAction)
    case info(title: String, symbol: String?)
    case separator
}

/// Compactness mode for the permission prompt area inside `MainPopoverView`.
public enum PopoverPermissionBannerMode: Equatable, Sendable {
    /// Both Screen Recording and Accessibility are granted; render nothing.
    case hidden
    /// Screen Recording is granted and only optional Accessibility is missing; render one compact optional pill.
    case compactOptionalAccessibility
    /// Screen Recording is missing; render the full recovery card (Screen Recording + optional Accessibility + relaunch/Finder).
    case fullRecoveryCard
}

/// Pure UI policy for the companion dock's permission warning indicator and menus.
public enum DockPermissionPolicy {
    /// Shows the orange warning triangle ONLY when required Screen Recording permission is missing.
    /// Once Screen Recording is granted, missing optional Accessibility no longer triggers alarming dock chrome.
    public static func shouldShowWarningTriangle(for status: PermissionStatus) -> Bool {
        !status.hasScreenRecording
    }

    /// Determines whether `MainPopoverView` renders the full recovery card, a single compact optional pill,
    /// or nothing at all.
    public static func popoverBannerMode(for status: PermissionStatus) -> PopoverPermissionBannerMode {
        if !status.hasScreenRecording {
            return .fullRecoveryCard
        }
        if !status.hasAccessibility {
            return .compactOptionalAccessibility
        }
        return .hidden
    }

    /// Shows the neutral chat-bubble icon when there is no short chat title and no warning triangle.
    public static func shouldShowIdleChatIcon(for status: PermissionStatus, hasShortChatTitle: Bool) -> Bool {
        !hasShortChatTitle && !shouldShowWarningTriangle(for: status)
    }

    /// Default privacy pane opened when launching the drag-to-grant permission guide.
    public static func defaultGuidePane(for status: PermissionStatus) -> SystemSettingsPrivacyPane {
        !status.hasScreenRecording ? .screenCapture : .accessibility
    }

    /// Overlay toast specification shown when `"复制当前会话"` cannot locate any readable messages.
    /// Always uses `.warning` (orange warning triangle) rather than a green checkmark.
    public static func noCurrentChatToast(for status: PermissionStatus) -> ToastMessageSpec {
        let subtitle = status.hasScreenRecording
            ? "可在微信里多选消息按 ⌘C，或先点开一个微信聊天窗口后重试"
            : "可在微信里多选消息按 ⌘C，或点贴窗条左侧橙色图标打开权限引导"
        return ToastMessageSpec(
            title: "未获取到当前会话记录",
            subtitle: subtitle,
            style: .warning,
            durationSeconds: 2.8
        )
    }

    public static func warningTooltip(for status: PermissionStatus) -> String {
        switch (status.hasScreenRecording, status.hasAccessibility) {
        case (false, false):
            return "未开启「屏幕录制」权限（必选）· 点击打开权限引导（拖入图标即可授权）"
        case (false, true):
            return "未开启「屏幕录制」权限（辅助功能已开启）· 点击打开权限引导（拖入图标即可授权）"
        case (true, false):
            return "「屏幕录制」已开启；如需自动上滚抓齐，可在「···」菜单开启「辅助功能」"
        case (true, true):
            return "「屏幕录制」与「辅助功能」权限均已开启"
        }
    }

    /// Structured status + recovery menu shown when clicking the dock's orange permission triangle.
    public static func warningMenuItems(for status: PermissionStatus) -> [PermissionMenuItem] {
        var items: [PermissionMenuItem] = []

        if status.hasScreenRecording {
            items.append(.info(title: "✓ 屏幕录制（抓当前屏）已开启", symbol: nil))
        } else {
            items.append(.action(
                title: "开启「屏幕录制」权限（必选 · 抓当前屏）",
                symbol: "lock.shield",
                action: .openScreenRecordingSettings
            ))
        }

        if status.hasAccessibility {
            items.append(.info(title: "✓ 辅助功能（自动上滚）已开启", symbol: nil))
        } else {
            items.append(.action(
                title: "开启「辅助功能」权限（可选 · 自动上滚抓齐）",
                symbol: "arrow.up.and.down.text.horizontal",
                action: .openAccessibilitySettings
            ))
        }

        items.append(.separator)
        items.append(.action(
            title: "已开启但仍提示？重启 App 生效",
            symbol: "arrow.clockwise",
            action: .relaunchApp
        ))
        items.append(.action(
            title: "在访达中显示 App（升级覆盖后请先点「-」删旧再拖入）",
            symbol: "folder",
            action: .revealAppInFinder
        ))
        return items
    }

    /// Permission entries appended inside the dock's `···` ("更多") menu whenever either permission is missing.
    public static func moreMenuPermissionItems(for status: PermissionStatus) -> [PermissionMenuItem] {
        guard status.isMissingAnyPermission else { return [] }
        var items: [PermissionMenuItem] = [
            .action(
                title: "打开权限引导（拖入图标授权）…",
                symbol: "hand.draw",
                action: .openPermissionGuide
            ),
        ]
        if !status.hasScreenRecording {
            items.append(.action(
                title: "开启「屏幕录制」权限（必选 · 抓当前屏）",
                symbol: "lock.shield",
                action: .openScreenRecordingSettings
            ))
        }
        if !status.hasAccessibility {
            items.append(.action(
                title: "开启「辅助功能」权限（自动上滚抓齐）",
                symbol: "arrow.up.and.down.text.horizontal",
                action: .openAccessibilitySettings
            ))
        }
        items.append(.action(
            title: "重启 App 生效",
            symbol: "arrow.clockwise",
            action: .relaunchApp
        ))
        items.append(.action(
            title: "在访达中显示 App…",
            symbol: "folder",
            action: .revealAppInFinder
        ))
        return items
    }
}

/// Privacy & Security sub-panes opened in macOS System Settings.
public enum SystemSettingsPrivacyPane: String, Equatable, Sendable, CaseIterable {
    case screenCapture = "Privacy_ScreenCapture"
    case accessibility = "Privacy_Accessibility"

    public var deepLinkURL: URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?\(rawValue)")!
    }
}

/// One URL-open step in a System Settings navigation plan.
public struct SystemSettingsNavigationStep: Equatable, Sendable {
    public let url: URL
    public let delayMilliseconds: UInt64

    public init(url: URL, delayMilliseconds: UInt64) {
        self.url = url
        self.delayMilliseconds = delayMilliseconds
    }
}

/// Reliable macOS 13–26 System Settings pane-switching planner.
///
/// When `System Settings.app` is already open on a sibling privacy leaf (e.g. `Privacy_ScreenCapture`),
/// directly opening `Privacy_Accessibility` frequently fails to switch panes. Resetting to the
/// `com.apple.preference.security` root first and then opening the target leaf after ~280ms
/// forces System Settings to reset its navigation stack before pushing the requested pane.
public enum SystemSettingsNavigator {
    public static let systemSettingsBundleID = "com.apple.systempreferences"
    public static let privacySecurityRootURL = URL(string: "x-apple.systempreferences:com.apple.preference.security")!
    public static let runningResetDelayMs: UInt64 = 280

    public static func navigationSteps(
        for pane: SystemSettingsPrivacyPane,
        isSystemSettingsRunning: Bool
    ) -> [SystemSettingsNavigationStep] {
        if isSystemSettingsRunning {
            return [
                SystemSettingsNavigationStep(url: privacySecurityRootURL, delayMilliseconds: 0),
                SystemSettingsNavigationStep(url: pane.deepLinkURL, delayMilliseconds: runningResetDelayMs),
            ]
        }
        return [
            SystemSettingsNavigationStep(url: pane.deepLinkURL, delayMilliseconds: 0),
        ]
    }
}

/// Injection-safe relaunch process specification for macOS `.app` bundles.
public struct AppRelaunchPlan: Equatable, Sendable {
    public let executablePath: String
    public let arguments: [String]
    public let bundleURL: URL

    public static let shellExecutablePath = "/bin/sh"
    /// Constant shell script with zero interpolated paths: `$1` is always passed as a separate argv element.
    public static let relaunchScript = "sleep 0.4; exec /usr/bin/open -n -- \"$1\""
    public static let scriptArgv0 = "relaunch"

    /// Validates that `bundleURL` refers to a local `.app` bundle and builds a safe relaunch plan.
    ///
    /// Returns `nil` for non-file URLs, non-`.app` executables (such as `swift run` / `xctest`),
    /// empty or relative paths, dot-only names, or paths containing NUL bytes.
    public static func make(bundleURL: URL) -> AppRelaunchPlan? {
        guard bundleURL.isFileURL else { return nil }
        let standardized = bundleURL.standardizedFileURL
        let path = standardized.path
        guard !path.isEmpty,
              path.hasPrefix("/"),
              !path.contains("\0"),
              standardized.pathExtension.lowercased() == "app" else {
            return nil
        }
        let stem = standardized.deletingPathExtension().lastPathComponent
        guard !stem.isEmpty, stem != ".", stem != ".." else {
            return nil
        }
        return AppRelaunchPlan(
            executablePath: shellExecutablePath,
            arguments: ["-c", relaunchScript, scriptArgv0, path],
            bundleURL: standardized
        )
    }
}

/// Validates whether a bundle URL refers to an existing local `.app` bundle safe for Finder-grade
/// drag-and-drop into macOS System Settings Privacy tables.
public enum DraggableAppBundleValidator: Sendable {
    /// Syntactic check: local file URL ending in `.app` with a valid non-dot stem and no NUL bytes.
    public static func isValidAppBundleURL(_ url: URL) -> Bool {
        AppRelaunchPlan.make(bundleURL: url) != nil
    }

    /// Full check: valid `.app` bundle URL that currently exists as a directory on disk.
    public static func validatedBundleURL(
        _ url: URL,
        fileManager: FileManager = .default
    ) -> URL? {
        guard let plan = AppRelaunchPlan.make(bundleURL: url) else {
            return nil
        }
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: plan.bundleURL.path, isDirectory: &isDir),
              isDir.boolValue else {
            return nil
        }
        return plan.bundleURL
    }
}

/// Direction the visual drag-arrow trail points inside `PermissionGuidePanel`, always aiming toward System Settings.
public enum PermissionGuideArrowDirection: Equatable, Sendable {
    /// Guide panel sits to the RIGHT of System Settings, so arrows point LEFT toward System Settings.
    case left
    /// Guide panel sits to the LEFT of System Settings, so arrows point RIGHT toward System Settings.
    case right
}

/// Computed AppKit screen placement and directional arrow cue for `PermissionGuidePanel`.
public struct PermissionGuidePlacement: Equatable, Sendable {
    public let frame: CGRect
    public let arrowDirection: PermissionGuideArrowDirection

    public init(frame: CGRect, arrowDirection: PermissionGuideArrowDirection) {
        self.frame = frame
        self.arrowDirection = arrowDirection
    }
}

/// Pure, `Sendable` AppKit-coordinate layout helper for docking `PermissionGuidePanel` neatly
/// side-by-side with macOS System Settings without obscuring the Privacy table.
public enum PermissionGuideLayout: Sendable {
    public static let defaultGap: CGFloat = 12
    public static let screenEdgePadding: CGFloat = 16
    public static let minPanelWidth: CGFloat = 240
    public static let minPanelHeight: CGFloat = 170

    public static func frame(
        systemSettingsAppKitFrame settingsFrame: CGRect?,
        panelSize: CGSize,
        visibleScreenFrame visible: CGRect,
        gap: CGFloat = defaultGap,
        edgePadding: CGFloat = screenEdgePadding
    ) -> PermissionGuidePlacement {
        let width = ceil(max(panelSize.width.isFinite ? panelSize.width : 260, minPanelWidth))
        let height = ceil(max(panelSize.height.isFinite ? panelSize.height : 240, minPanelHeight))

        let minX = visible.minX + edgePadding
        let maxX = max(minX, visible.maxX - width - edgePadding)
        let minY = visible.minY + edgePadding
        let maxY = max(minY, visible.maxY - height - edgePadding)

        guard let settings = settingsFrame,
              settings.width.isFinite, settings.height.isFinite,
              settings.width > 0, settings.height > 0 else {
            // System Settings isn't open yet: park cleanly on the right edge, leaving center open.
            let fallbackX = maxX
            let fallbackY = min(max(visible.minY + (visible.height - height) * 0.62, minY), maxY)
            return PermissionGuidePlacement(
                frame: CGRect(x: fallbackX.rounded(), y: fallbackY.rounded(), width: width, height: height),
                arrowDirection: .left
            )
        }

        // Top-align neatly with System Settings, clamped inside the visible display.
        let desiredY = min(max(settings.maxY - height, minY), maxY)

        // 1. Prefer docking to the RIGHT of System Settings (arrows point LEFT toward System Settings).
        let rightCandidateX = settings.maxX + gap
        if rightCandidateX >= minX && rightCandidateX + width <= visible.maxX - edgePadding {
            return PermissionGuidePlacement(
                frame: CGRect(x: rightCandidateX.rounded(), y: desiredY.rounded(), width: width, height: height),
                arrowDirection: .left
            )
        }

        // 2. Otherwise flip cleanly to the LEFT of System Settings (arrows point RIGHT toward System Settings).
        let leftCandidateX = settings.minX - gap - width
        if leftCandidateX >= minX && leftCandidateX + width <= visible.maxX - edgePadding {
            return PermissionGuidePlacement(
                frame: CGRect(x: leftCandidateX.rounded(), y: desiredY.rounded(), width: width, height: height),
                arrowDirection: .right
            )
        }

        // 3. Tight screen fallback: anchor to the side with larger clearance so System Settings' center stays unobstructed.
        let rightSpace = visible.maxX - settings.maxX
        let leftSpace = settings.minX - visible.minX
        if leftSpace > rightSpace {
            return PermissionGuidePlacement(
                frame: CGRect(x: minX.rounded(), y: desiredY.rounded(), width: width, height: height),
                arrowDirection: .right
            )
        } else {
            return PermissionGuidePlacement(
                frame: CGRect(x: maxX.rounded(), y: desiredY.rounded(), width: width, height: height),
                arrowDirection: .left
            )
        }
    }
}

/// Pure, `Sendable` invocation plan for Apple's official `/usr/bin/tccutil reset` tool so users
/// upgrading ad-hoc builds can clear stale `-67050` `cdhash` TCC rows in one click without shell
/// interpolation or touching any other app's permissions.
public struct TCCResetPlan: Equatable, Sendable {
    public let executablePath: String
    public let arguments: [String]
    public let serviceName: String
    public let bundleIdentifier: String

    public static func make(
        for pane: SystemSettingsPrivacyPane,
        bundleIdentifier rawBundleID: String?
    ) -> TCCResetPlan? {
        guard let raw = rawBundleID,
              !raw.isEmpty,
              raw.count <= 128,
              raw == raw.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }
        let alnum = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        let labelAllowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
        let labels = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return nil }
        for label in labels {
            guard !label.isEmpty,
                  let first = label.unicodeScalars.first,
                  let last = label.unicodeScalars.last,
                  alnum.contains(first),
                  alnum.contains(last),
                  label.unicodeScalars.allSatisfy({ labelAllowed.contains($0) }) else {
                return nil
            }
        }
        let serviceName: String
        switch pane {
        case .screenCapture:
            serviceName = "ScreenCapture"
        case .accessibility:
            serviceName = "Accessibility"
        }
        return TCCResetPlan(
            executablePath: "/usr/bin/tccutil",
            arguments: ["reset", serviceName, raw],
            serviceName: serviceName,
            bundleIdentifier: raw
        )
    }
}
