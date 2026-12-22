import CoreGraphics
import Foundation
import WeChatForAgentCore
import WeChatShareKit

// MARK: - Copy Constants

/// Canonical user-facing copy shared across the companion dock and main popover.
public enum DockCopyStrings: Sendable {
    public static let copyToAgentButtonTitle = "复制给 Agent"
    public static let grabCurrentChatButtonTitle = "复制当前会话"
    public static let clearBasketHelp = "清空已捕内容"
    public static let collapseDockHelp = "折叠"
    public static let moreMenuHelp = "更多"
    public static let expandDockTooltip = "展开贴窗条"
}

// MARK: - Basket Copy Formatting

/// Pure, view-independent formatter for companion dock & popover basket counts.
///
/// Guarantees consistent CJK/digit spacing and NEVER emits `"0 条"` or `"0条"` when only
/// images or file attachments are captured.
public enum DockBasketCopy: Sendable {
    /// Resolves `(imageCount, fileCount)` against an optional `totalAttachments` fallback so callers
    /// that only track an aggregate attachment count still render `"N 附件"` cleanly.
    public static func resolveAttachmentBreakdown(
        totalAttachments: Int,
        imageCount: Int,
        fileCount: Int
    ) -> (images: Int, files: Int) {
        let images = max(0, imageCount)
        let files = max(0, fileCount)
        let total = max(0, totalAttachments)
        if images + files >= total {
            return (images, files)
        }
        return (images, files + (total - images - files))
    }

    /// Formats only the compact count portion (e.g. `"3 条"`, `"1 图"`, `"2 附件"`, `"3 条 + 2 图"`, `"3 条 + 1 附件"`).
    /// Returns `""` when the basket is empty.
    public static func countsSummary(
        messageCount: Int,
        imageCount: Int,
        fileCount: Int
    ) -> String {
        let messages = max(0, messageCount)
        let images = max(0, imageCount)
        let files = max(0, fileCount)
        let totalAttachments = images + files

        var parts: [String] = []
        if messages > 0 {
            parts.append("\(messages) 条")
        }
        if totalAttachments > 0 {
            if files == 0 {
                parts.append("\(images) 图")
            } else {
                parts.append("\(totalAttachments) 附件")
            }
        }
        return parts.joined(separator: " + ")
    }

    public static func countsSummary(
        messageCount: Int,
        totalAttachments: Int,
        imageCount: Int,
        fileCount: Int
    ) -> String {
        let resolved = resolveAttachmentBreakdown(
            totalAttachments: totalAttachments,
            imageCount: imageCount,
            fileCount: fileCount
        )
        return countsSummary(
            messageCount: messageCount,
            imageCount: resolved.images,
            fileCount: resolved.files
        )
    }

    /// Compact pill status label shown beside the pulsing dot in the expanded dock basket state.
    ///
    /// Examples:
    /// - `3 msg, 0 att` -> `"已捕 3 条"`
    /// - `0 msg, 1 img` -> `"已捕 1 图"`
    /// - `0 msg, 2 files` -> `"已捕 2 附件"`
    /// - `0 msg, 1 img + 1 file` -> `"已捕 2 附件"`
    /// - `3 msg, 2 img` -> `"已捕 3 条 + 2 图"`
    /// - `3 msg, 1 file` -> `"已捕 3 条 + 1 附件"`
    public static func pillLabel(
        messageCount: Int,
        imageCount: Int,
        fileCount: Int
    ) -> String {
        let summary = countsSummary(
            messageCount: messageCount,
            imageCount: imageCount,
            fileCount: fileCount
        )
        guard !summary.isEmpty else { return "" }
        return "已捕 \(summary)"
    }

    public static func pillLabel(
        messageCount: Int,
        totalAttachments: Int,
        imageCount: Int,
        fileCount: Int
    ) -> String {
        let resolved = resolveAttachmentBreakdown(
            totalAttachments: totalAttachments,
            imageCount: imageCount,
            fileCount: fileCount
        )
        return pillLabel(
            messageCount: messageCount,
            imageCount: resolved.images,
            fileCount: resolved.files
        )
    }

    /// Hover tooltip for the collapsed circular orb button.
    public static func collapsedTooltip(
        messageCount: Int,
        imageCount: Int,
        fileCount: Int
    ) -> String {
        let label = pillLabel(
            messageCount: messageCount,
            imageCount: imageCount,
            fileCount: fileCount
        )
        guard !label.isEmpty else {
            return DockCopyStrings.expandDockTooltip
        }
        return "\(label) · 点击展开"
    }

    public static func collapsedTooltip(
        messageCount: Int,
        totalAttachments: Int,
        imageCount: Int,
        fileCount: Int
    ) -> String {
        let resolved = resolveAttachmentBreakdown(
            totalAttachments: totalAttachments,
            imageCount: imageCount,
            fileCount: fileCount
        )
        return collapsedTooltip(
            messageCount: messageCount,
            imageCount: resolved.images,
            fileCount: resolved.files
        )
    }

    /// Banner headline shown in `MainPopoverView` when the capture basket is non-empty.
    public static func popoverHeadline(
        title: String,
        messageCount: Int,
        totalAttachments: Int,
        imageCount: Int,
        fileCount: Int
    ) -> String {
        let effectiveTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "微信剪贴板摘录"
            : title
        let summary = countsSummary(
            messageCount: messageCount,
            totalAttachments: totalAttachments,
            imageCount: imageCount,
            fileCount: fileCount
        )
        guard !summary.isEmpty else {
            return "已收入「\(effectiveTitle)」"
        }
        return "已收入「\(effectiveTitle)」· \(summary)"
    }

    /// Overlay toast title shown after copying the capture basket to the clipboard.
    public static func basketToastTitle(
        title: String,
        messageCount: Int,
        totalAttachments: Int,
        imageCount: Int,
        fileCount: Int
    ) -> String {
        let summary = countsSummary(
            messageCount: messageCount,
            totalAttachments: totalAttachments,
            imageCount: imageCount,
            fileCount: fileCount
        )
        guard !summary.isEmpty else {
            return "已复制「\(title)」"
        }
        return "已复制「\(title)」· \(summary)"
    }
}

// MARK: - Companion Dock Layout Geometry

/// Pure layout & coordinate geometry for positioning the floating companion dock inside WeChat's
/// chat header bar without colliding with WeChat 4.2.1's right-side header icons (`👤` / `···`)
/// or top-left traffic-light window controls.
public enum DockLayoutGeometry: Sendable {
    /// Clearance from WeChat's right edge so the pill stays cleanly left of WeChat 4.2.1's
    /// top-right header controls (`···` + `👤` / call icons, ~96pt wide).
    public static let defaultRightInset: CGFloat = 104
    /// Top inset aligning the 36pt pill vertically in WeChat 4.2.1's 67pt chat header bar (`(67 - 36) / 2 ≈ 15.5`).
    public static let defaultTopInset: CGFloat = 15
    public static let pillHeight: CGFloat = 36
    public static let minPillWidth: CGFloat = 36
    public static let trafficLightSize = CGSize(width: 84, height: 34)
    public static let trafficLightClearance: CGFloat = 6
    public static let screenEdgePadding: CGFloat = 4

    /// Converts a CoreGraphics (top-left origin) window rect into AppKit (bottom-left origin) screen coordinates.
    public static func appKitWindowRect(
        fromCoreGraphics cgRect: CGRect,
        primaryScreenHeight: CGFloat
    ) -> CGRect {
        CGRect(
            x: cgRect.minX,
            y: primaryScreenHeight - cgRect.maxY,
            width: cgRect.width,
            height: cgRect.height
        )
    }

    /// Approximate top-left traffic-light exclusion rectangle inside WeChat's AppKit window frame.
    public static func trafficLightRect(inWeChatAppKitFrame win: CGRect) -> CGRect {
        CGRect(
            x: win.minX,
            y: win.maxY - trafficLightSize.height,
            width: trafficLightSize.width,
            height: trafficLightSize.height
        )
    }

    /// Normalizes a SwiftUI `NSHostingView`'s measured intrinsic and fitting sizes into an integral
    /// panel size that never collapses below `36×36` and never truncates natural single-line width.
    public static func normalizedPillSize(
        intrinsicSize: CGSize,
        fittingSize: CGSize
    ) -> CGSize {
        // `NSView.noIntrinsicMetric` is `-1`, so requiring strictly positive finite dimensions excludes it.
        let validIntrinsicWidth = intrinsicSize.width.isFinite && intrinsicSize.width > 0
        let validIntrinsicHeight = intrinsicSize.height.isFinite && intrinsicSize.height > 0
        let validFittingWidth = fittingSize.width.isFinite && fittingSize.width > 0
        let validFittingHeight = fittingSize.height.isFinite && fittingSize.height > 0

        let rawWidth: CGFloat
        if validIntrinsicWidth && validFittingWidth {
            rawWidth = max(intrinsicSize.width, fittingSize.width)
        } else if validIntrinsicWidth {
            rawWidth = intrinsicSize.width
        } else if validFittingWidth {
            rawWidth = fittingSize.width
        } else {
            rawWidth = minPillWidth
        }

        let rawHeight: CGFloat
        if validIntrinsicHeight {
            rawHeight = intrinsicSize.height
        } else if validFittingHeight {
            rawHeight = fittingSize.height
        } else {
            rawHeight = pillHeight
        }

        return CGSize(
            width: ceil(max(rawWidth, minPillWidth)),
            height: ceil(max(rawHeight, pillHeight))
        )
    }

    /// Computes the docked AppKit frame for the companion pill relative to WeChat's AppKit window frame,
    /// avoiding WeChat's top-left traffic lights on narrow windows and clamping inside `visibleScreenFrame`.
    public static func frame(
        weChatAppKitFrame win: CGRect,
        pillSize: CGSize,
        visibleScreenFrame visible: CGRect,
        offset: CGVector = .zero,
        rightInset: CGFloat = defaultRightInset,
        topInset: CGFloat = defaultTopInset
    ) -> CGRect {
        let width = ceil(max(pillSize.width.isFinite ? pillSize.width : minPillWidth, minPillWidth))
        let height = ceil(max(pillSize.height.isFinite ? pillSize.height : pillHeight, pillHeight))

        var x = win.maxX - rightInset - width + offset.dx
        var y = win.maxY - topInset - height + offset.dy

        let trafficLights = trafficLightRect(inWeChatAppKitFrame: win)
        if CGRect(x: x, y: y, width: width, height: height).intersects(trafficLights) {
            x = trafficLights.maxX + trafficLightClearance
        }

        let minX = visible.minX + screenEdgePadding
        let maxX = max(minX, visible.maxX - width - screenEdgePadding)
        let minY = visible.minY + screenEdgePadding
        let maxY = max(minY, visible.maxY - height - screenEdgePadding)

        x = min(max(x, minX), maxX)
        y = min(max(y, minY), maxY)

        return CGRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
    }

    /// Convenience overload accepting a CoreGraphics (top-left origin) WeChat window rect directly.
    public static func frame(
        weChatCGFrame: CGRect,
        primaryScreenHeight: CGFloat,
        pillSize: CGSize,
        visibleScreenFrame: CGRect,
        offset: CGVector = .zero,
        rightInset: CGFloat = defaultRightInset,
        topInset: CGFloat = defaultTopInset
    ) -> CGRect {
        let appKitWin = appKitWindowRect(
            fromCoreGraphics: weChatCGFrame,
            primaryScreenHeight: primaryScreenHeight
        )
        return frame(
            weChatAppKitFrame: appKitWin,
            pillSize: pillSize,
            visibleScreenFrame: visibleScreenFrame,
            offset: offset,
            rightInset: rightInset,
            topInset: topInset
        )
    }
}

// MARK: - Basket Overflow Menu Policy

/// Actions exposed by the companion dock's `···` ("更多") menu while in the basket state.
public enum DockBasketMenuAction: Equatable, Sendable {
    case grabCurrentChat
    case copyBasketAsFileRef
    case openQuickPicker
    case openBasketInCodex
    case permission(PermissionMenuAction)
    case clearBasket
    case collapseDock
    case disableDock
}

/// Pure, view-independent entry for the companion dock's basket-state `···` menu.
public enum DockBasketMenuItem: Equatable, Sendable {
    case action(title: String, symbol: String, action: DockBasketMenuAction)
    case info(title: String, symbol: String?)
    case separator
}

/// Builds the basket-state `···` menu so `"复制当前会话"` remains immediately accessible
/// even after a passive 1-image or text `⌘C` capture switches the pill into basket mode.
public enum DockBasketMenuPolicy: Sendable {
    public static func moreMenuItems(
        scopeShortLabel: String,
        permissionStatus: PermissionStatus
    ) -> [DockBasketMenuItem] {
        var items: [DockBasketMenuItem] = [
            .action(
                title: "复制当前会话（\(scopeShortLabel)）",
                symbol: "doc.on.doc",
                action: .grabCurrentChat
            ),
            .action(
                title: "复制篮子 @文件路径",
                symbol: "at",
                action: .copyBasketAsFileRef
            ),
            .action(
                title: "打开速选 (⌥⇧W)",
                symbol: "magnifyingglass",
                action: .openQuickPicker
            ),
            .action(
                title: "在 Codex 中打开 (codex://)",
                symbol: "arrow.up.forward.app",
                action: .openBasketInCodex
            ),
        ]

        let permissionEntries = DockPermissionPolicy.moreMenuPermissionItems(for: permissionStatus)
        if !permissionEntries.isEmpty {
            items.append(.separator)
            for entry in permissionEntries {
                switch entry {
                case .separator:
                    items.append(.separator)
                case let .info(title, symbol):
                    items.append(.info(title: title, symbol: symbol))
                case let .action(title, symbol, action):
                    items.append(.action(title: title, symbol: symbol, action: .permission(action)))
                }
            }
        }

        items.append(contentsOf: [
            .separator,
            .action(
                title: DockCopyStrings.clearBasketHelp,
                symbol: "trash",
                action: .clearBasket
            ),
            .action(
                title: "折叠胶囊",
                symbol: "chevron.right.circle",
                action: .collapseDock
            ),
            .action(
                title: "关闭贴窗条",
                symbol: "xmark.circle",
                action: .disableDock
            ),
        ])
        return items
    }
}

// MARK: - Settings Section Visibility

/// Pure visibility policy for optional sections in `SettingsView`.
public enum SettingsSectionVisibility: Sendable {
    /// Shows the 「场景 Prompt 模板」 section only when at least one shipped Share Extension slot
    /// actually consumes scene presets (`.sendToCodex` or `.collectBatch`).
    public static func showScenePresets(for shippedSlots: [ShareSlotAction]) -> Bool {
        shippedSlots.contains(.sendToCodex) || shippedSlots.contains(.collectBatch)
    }
}

// MARK: - QuickPicker Selection Policy

/// Pure selection-index clamping and keyboard navigation helpers for `QuickPickerPanel`.
public enum QuickPickerSelectionPolicy: Sendable {
    /// Clamps `selectedIndex` into `0..<matchCount`, returning `0` when the match list is empty.
    public static func clampedIndex(_ current: Int, matchCount: Int) -> Int {
        guard matchCount > 0 else { return 0 }
        return min(max(current, 0), matchCount - 1)
    }

    /// Advances selection one row downward (wrapping around) after clamping to `0..<matchCount`.
    public static func moveDown(from current: Int, matchCount: Int) -> Int {
        guard matchCount > 0 else { return 0 }
        let safe = clampedIndex(current, matchCount: matchCount)
        return (safe + 1) % matchCount
    }

    /// Advances selection one row upward (wrapping around) after clamping to `0..<matchCount`.
    public static func moveUp(from current: Int, matchCount: Int) -> Int {
        guard matchCount > 0 else { return 0 }
        let safe = clampedIndex(current, matchCount: matchCount)
        return (safe - 1 + matchCount) % matchCount
    }
}

// MARK: - Agent Integration Footer Readiness

/// Pure readiness evaluation for `MainPopoverView`'s Agent Skill + `wechat-ctx` CLI footer.
public struct AgentIntegrationFooterState: Equatable, Sendable {
    public let codexReady: Bool
    public let claudeReady: Bool
    public let anySkillInstalled: Bool
    public let needsUpdate: Bool
    public let isCLIInstalled: Bool
    public let allReady: Bool

    public init(
        codexReady: Bool,
        claudeReady: Bool,
        anySkillInstalled: Bool,
        needsUpdate: Bool,
        isCLIInstalled: Bool,
        allReady: Bool
    ) {
        self.codexReady = codexReady
        self.claudeReady = claudeReady
        self.anySkillInstalled = anySkillInstalled
        self.needsUpdate = needsUpdate
        self.isCLIInstalled = isCLIInstalled
        self.allReady = allReady
    }

    public var headline: String {
        if allReady { return "Agent Skill + wechat-ctx 已就绪" }
        if needsUpdate { return "Skill 需要同步更新" }
        return "一键接入 Codex / Claude Code"
    }

    public var subtitle: String {
        let codex = codexReady ? "Codex ✓" : "Codex –"
        let claude = claudeReady ? "Claude Code ✓" : "Claude Code –"
        let cli = isCLIInstalled ? "wechat-ctx ✓" : "wechat-ctx –"
        return "\(codex) · \(claude) · \(cli)"
    }

    public var actionButtonTitle: String {
        if allReady { return "复制索引" }
        return (needsUpdate || anySkillInstalled) ? "同步" : "一键安装"
    }

    public static func evaluate(
        codexStatus: AgentSkillInstaller.InstallStatus,
        claudeStatus: AgentSkillInstaller.InstallStatus,
        isCLIInstalled: Bool
    ) -> AgentIntegrationFooterState {
        let codexReady: Bool = {
            if case .installed = codexStatus { return true }
            return false
        }()
        let claudeReady: Bool = {
            if case .installed = claudeStatus { return true }
            return false
        }()
        let needsUpdate: Bool = {
            if case .needsUpdate = codexStatus { return true }
            if case .needsUpdate = claudeStatus { return true }
            return false
        }()
        let anySkillInstalled = codexReady || claudeReady
        let allReady = anySkillInstalled && isCLIInstalled && !needsUpdate
        return AgentIntegrationFooterState(
            codexReady: codexReady,
            claudeReady: claudeReady,
            anySkillInstalled: anySkillInstalled,
            needsUpdate: needsUpdate,
            isCLIInstalled: isCLIInstalled,
            allReady: allReady
        )
    }
}
