import Foundation
import WeChatForAgentCore

/// Deterministic classifier separating real WeChat DMs & group chats from system/service rows.
public enum SidebarSessionClassifier: Sendable {
    private static let fileTransferTitles: Set<String> = [
        "文件传输助手",
        "file transfer",
    ]

    private static let systemAccountExactTitles: Set<String> = [
        "微信支付", "wechat pay",
        "服务通知", "service notifications",
        "订阅号消息", "订阅号", "subscription accounts", "subscriptions",
        "公众号", "服务号", "official accounts", "service accounts",
        "微信团队", "wechat team",
        "腾讯新闻", "tencent news",
        "微信运动", "werun", "wechat sports",
        "折叠置顶聊天", "展开全部置顶聊天", "折叠的群聊", "folded chats", "collapsed chats",
        "微信安全中心", "wechat security",
        "微信转账助手", "微信收款助手", "微信收款商业版",
        "群发助手", "语音记事本", "qq邮箱提醒", "腾讯客服", "微信客服",
        "微信游戏", "企业微信通知", "微信听书", "朋友圈", "视频号", "小程序",
        "摇一摇", "漂流瓶", "附近的人", "看一看", "搜一搜", "微信公众平台",
        "微信", "wechat", "搜索", "search",
    ]

    private static let systemAccountPrefixes: [String] = [
        "折叠置顶聊天",
        "折叠的群聊",
        "服务号",
        "订阅号消息",
    ]

    public static func classify(rawTitle: String) -> SidebarSessionKind {
        let norm = TextSanitizer.normalizeTitle(rawTitle)
        let lower = norm.lowercased()
        guard !lower.isEmpty else {
            // Pure-emoji / symbol-only contact titles resolve empty under ASCII/CJK OCR;
            // treat them as real chats so they are never silently dropped as system rows!
            return .chat
        }
        if fileTransferTitles.contains(lower) {
            return .fileTransfer
        }
        if systemAccountExactTitles.contains(lower) {
            return .systemAccount
        }
        if systemAccountPrefixes.contains(where: { lower.hasPrefix($0) }) {
            return .systemAccount
        }
        return .chat
    }

    /// Evaluates whether a sidebar entry should be selected for export under `settings`.
    public static func shouldExport(
        title rawTitle: String,
        sessionKey: String? = nil,
        kind: SidebarSessionKind? = nil,
        settings: VaultSettings
    ) -> Bool {
        if settings.isSessionExcluded(title: rawTitle, sessionKey: sessionKey) {
            return false
        }
        let resolvedKind = kind ?? classify(rawTitle: rawTitle)
        switch resolvedKind {
        case .chat:
            return true
        case .fileTransfer:
            return settings.includeFileTransferHelper
        case .systemAccount:
            return !settings.skipSystemAccounts
        }
    }

    /// Computes a deterministic row identifier across sidebar scroll pages.
    /// Uses `sessionKey` when a readable title exists, falling back to avatar perceptual dHash
    /// for pure-emoji / untexted contacts so they deduplicate across overlapping sidebar screens.
    public static func stableSessionKey(title rawTitle: String, avatarHash: UInt64?) -> String {
        let trimmed = TextSanitizer.singleLine(rawTitle)
        if !trimmed.isEmpty {
            let computed = MarkdownExporter.computeSessionKey(forRawTitle: trimmed)
            if !computed.isEmpty {
                return computed
            }
        }
        if let avatarHash, avatarHash != 0 {
            return String(format: "avatar_%016llx", avatarHash)
        }
        return "untitled_\(UUID().uuidString.prefix(8).lowercased())"
    }
}
