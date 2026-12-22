import AppKit
@preconcurrency import ApplicationServices
import Foundation
import WeChatForAgentCore

public struct NotificationCapturedMessage: Equatable, Sendable {
    public let sessionTitle: String
    public let isGroup: Bool
    public let sender: String
    public let text: String
    public let timestamp: Date
    public let dedupKey: String
}

/// 0%-CPU event-driven macOS Notification Center AX banner observer for incoming WeChat messages.
/// Uses a weak callback box + proper `deinit` teardown + 150ms coalesced scanning so animations
/// never storm `@MainActor` and deallocation can never leave a dangling `refcon`.
@MainActor
public final class WeChatNotificationSensor {
    private final class WeakBox: @unchecked Sendable {
        weak var sensor: WeChatNotificationSensor?
        init(_ sensor: WeChatNotificationSensor) { self.sensor = sensor }
    }

    private final class CleanupBag: @unchecked Sendable {
        var observer: AXObserver?
        var retainedBox: Unmanaged<WeakBox>?
        var reattachTimer: Timer?

        func invalidateAll() {
            if Thread.isMainThread {
                performCleanupOnMain()
            } else {
                DispatchQueue.main.async {
                    self.performCleanupOnMain()
                }
            }
        }

        private func performCleanupOnMain() {
            reattachTimer?.invalidate()
            reattachTimer = nil
            if let obs = observer {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
                observer = nil
            }
            if let box = retainedBox {
                box.release()
                retainedBox = nil
            }
        }
    }

    private static let uiNoise: Set<String> = [
        "现在", "now", "回复", "Reply", "关闭", "Close", "选项", "Options",
    ]
    private static let maskedBodies: Set<String> = [
        "你收到了一条消息", "您收到了一条新消息", "You have received a new message",
        "[图片]", "[动画表情]", "[语音]", "[视频]",
    ]
    private static let nonSenderPrefixes: Set<String> = [
        "注意", "提示", "提醒", "通知", "说明", "备注", "时间", "地点", "链接", "问题", "结论", "方案", "步骤", "原因",
        "note", "tip", "todo", "fixme", "error", "warn", "warning", "http", "https",
    ]

    private let cleanupBag = CleanupBag()
    private var debounceTask: Task<Void, Never>?
    private var ncPID: pid_t = 0
    private var recentDedupKeys: [String: Date] = [:]
    private var started = false

    public var isEnabled: () -> Bool = { true }
    public var onMessage: ((NotificationCapturedMessage) -> Void)?

    public init() {}

    deinit {
        debounceTask?.cancel()
        cleanupBag.invalidateAll()
    }

    public var isRunning: Bool { started }

    public func start() {
        guard !started else {
            attachIfNeeded()
            return
        }
        started = true
        attachIfNeeded()
        cleanupBag.reattachTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.attachIfNeeded()
            }
        }
    }

    public func stop() {
        started = false
        cleanupBag.reattachTimer?.invalidate()
        cleanupBag.reattachTimer = nil
        debounceTask?.cancel()
        debounceTask = nil
        detachObserver()
    }

    private func detachObserver() {
        if let obs = cleanupBag.observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
            cleanupBag.observer = nil
        }
        if let box = cleanupBag.retainedBox {
            box.release()
            cleanupBag.retainedBox = nil
        }
        ncPID = 0
    }

    private func attachIfNeeded() {
        guard started, isEnabled(), CaptureBoundary.hasAccessibilityPermission(), CaptureBoundary.sessionAvailable() else {
            return
        }
        guard let nc = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui").first else {
            return
        }
        if nc.processIdentifier == ncPID && cleanupBag.observer != nil { return }

        detachObserver()

        let pid = nc.processIdentifier
        var newObs: AXObserver?
        let cb: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let box = Unmanaged<WeakBox>.fromOpaque(refcon).takeUnretainedValue()
            Task { @MainActor in
                box.sensor?.scheduleCoalescedBannerScan()
            }
        }
        guard AXObserverCreate(pid, cb, &newObs) == .success, let obs = newObs else { return }

        let appElem = AXUIElementCreateApplication(pid)
        let box = Unmanaged.passRetained(WeakBox(self))
        let refcon = box.toOpaque()

        var registered = 0
        for notif in [kAXWindowCreatedNotification, kAXCreatedNotification, kAXLayoutChangedNotification] {
            if AXObserverAddNotification(obs, appElem, notif as CFString, refcon) == .success {
                registered += 1
            }
        }

        // Only retain observer & ncPID if at least one notification registered cleanly; otherwise retry on next timer tick!
        guard registered > 0 else {
            box.release()
            return
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        cleanupBag.observer = obs
        cleanupBag.retainedBox = box
        ncPID = pid
    }

    /// Debounces rapid NotificationCenter banner layout bursts into a single scan every 150ms.
    private func scheduleCoalescedBannerScan() {
        guard started, isEnabled(), CaptureBoundary.sessionAvailable() else { return }
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            self?.scanCurrentWindows()
        }
    }

    private func scanCurrentWindows() {
        guard started, ncPID > 0, isEnabled(), CaptureBoundary.sessionAvailable() else { return }
        let appElem = AXUIElementCreateApplication(ncPID)
        var winsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &winsRef) == .success,
              let wins = winsRef as? [AXUIElement] else {
            return
        }
        for win in wins {
            let ident = axString(win, kAXIdentifierAttribute as String)
            if ident.hasPrefix("widget-") { continue }
            handleBannerElement(win)
        }
    }

    private func handleBannerElement(_ elem: AXUIElement) {
        var rawLines: [String] = []
        collectStrings(elem, depth: 0, out: &rawLines)
        guard let msg = Self.parseBannerLines(rawLines) else { return }

        let now = Date()
        if recentDedupKeys.count > 200 {
            recentDedupKeys = recentDedupKeys.filter { now.timeIntervalSince($0.value) < 720 }
        }
        if let seenAt = recentDedupKeys[msg.dedupKey], now.timeIntervalSince(seenAt) < 600 {
            return
        }
        recentDedupKeys[msg.dedupKey] = now
        onMessage?(msg)
    }

    private func axString(_ el: AXUIElement, _ attr: String) -> String {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return "" }
        return (ref as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func axChildren(_ el: AXUIElement) -> [AXUIElement] {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success else { return [] }
        return (ref as? [AXUIElement]) ?? []
    }

    private func collectStrings(_ el: AXUIElement, depth: Int, out: inout [String]) {
        if depth > 8 || out.count >= 24 { return }
        let ident = axString(el, kAXIdentifierAttribute as String)
        if ident.hasPrefix("widget-") { return }
        let role = axString(el, kAXRoleAttribute as String)
        let subrole = axString(el, kAXSubroleAttribute as String)
        if role == (kAXStaticTextRole as String) {
            for attr in [kAXValueAttribute as String, kAXTitleAttribute as String] {
                let v = axString(el, attr)
                if !v.isEmpty && !out.contains(v) { out.append(v) }
            }
        } else if subrole == "AXNotificationCenterBanner" || subrole == "AXNotificationCenterAlert" || role == "AXGroup" {
            let desc = axString(el, kAXDescriptionAttribute as String)
            if !desc.isEmpty && (desc.contains("微信") || desc.localizedCaseInsensitiveContains("WeChat")) && !out.contains(desc) {
                out.append(desc)
            }
        }
        for ch in axChildren(el) {
            collectStrings(ch, depth: depth + 1, out: &out)
        }
    }

    // MARK: - Pure Banner Line Parser (100% unit-testable)

    public static func parseBannerLines(_ rawLines: [String], now: Date = Date()) -> NotificationCapturedMessage? {
        let cleaned = rawLines
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !uiNoise.contains($0) }
        guard !cleaned.isEmpty else { return nil }

        func isAppLabel(_ s: String) -> Bool {
            s == "微信" || s.caseInsensitiveCompare("WeChat") == .orderedSame
        }
        func isCombined(_ s: String) -> Bool {
            s.hasPrefix("微信,") || s.hasPrefix("微信，") || s.lowercased().hasPrefix("wechat,")
        }

        guard let first = cleaned.first, isAppLabel(first) || isCombined(first) else { return nil }

        var parts = cleaned.filter { !isAppLabel($0) }
        if parts.count == 1 && isCombined(parts[0]) {
            let split = parts[0]
                .replacingOccurrences(of: "，", with: ",")
                .split(separator: ",", maxSplits: 3, omittingEmptySubsequences: true)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !isAppLabel($0) }
            if !split.isEmpty { parts = split }
        } else if parts.count > 1 && isCombined(parts[0]) {
            // Only drop combined accessibility summary from the header slot, never filter message body lines!
            parts.removeFirst()
        }
        guard parts.count >= 2 else { return nil }

        let rawTitle = TextSanitizer.sanitize(parts[0], as: .title)
        guard TextSanitizer.isPlausibleChatTitle(rawTitle, fromOCR: false) else { return nil }

        let subtitle = parts.count >= 3 ? TextSanitizer.sanitize(parts[1], as: .title) : ""
        let rawBody = TextSanitizer.sanitize(
            parts.count >= 3 ? parts[2...].joined(separator: "\n") : parts[1],
            as: .body
        )
        let cleanBody = rawBody.replacingOccurrences(
            of: #"^\[(?:\d+条|有人@我)\]\s*"#,
            with: "",
            options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard isMessageBody(cleanBody) else { return nil }

        let displayTitle = TextSanitizer.displayTitle(rawTitle)
        let normTitle = TextSanitizer.normalizeTitle(rawTitle)
        let explicitGroupCount = rawTitle.range(of: #"[（(]\d+[）)]$"#, options: .regularExpression) != nil
        var isGroup = explicitGroupCount
        var sender = displayTitle
        var bodyText = cleanBody

        if !subtitle.isEmpty && subtitle != normTitle && subtitle != displayTitle {
            isGroup = true
            sender = subtitle
        } else if let colonIdx = cleanBody.firstIndex(where: { $0 == ":" || $0 == "：" }),
                  !OCRQuality.looksLikeCode(cleanBody)
        {
            let candSender = TextSanitizer.singleLine(String(cleanBody[..<colonIdx]))
            let candBody = String(cleanBody[cleanBody.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            let lowerSender = candSender.lowercased()
            let looksLikeProseLabel = nonSenderPrefixes.contains(lowerSender)
            if !looksLikeProseLabel && !candSender.isEmpty && candSender.count <= 24 && !candBody.isEmpty
                && !candBody.hasPrefix("//") && !lowerSender.hasPrefix("http") && Int(candSender) == nil
                && (explicitGroupCount || !candSender.contains(where: { "，。？！,!?".contains($0) }))
            {
                isGroup = true
                sender = candSender
                bodyText = candBody
            }
        }
        guard isMessageBody(bodyText) else { return nil }

        // Sliding 600s TTL in `recentDedupKeys` handles dedup without fixed-bucket `:00/:10` boundary bugs!
        let dedupKey = TextSanitizer.sha256Prefix(
            "notif|\(normTitle.lowercased())|\(sender.lowercased())|\(TextSanitizer.normalizeForDedup(bodyText))",
            length: 20
        )

        return NotificationCapturedMessage(
            sessionTitle: displayTitle,
            isGroup: isGroup,
            sender: sender,
            text: bodyText,
            timestamp: now,
            dedupKey: dedupKey
        )
    }

    private static func isMessageBody(_ text: String) -> Bool {
        let marker = TextSanitizer.uiMarker(text)
        return !marker.isEmpty && !marker.hasPrefix("[草稿]") && !maskedBodies.contains(marker)
            && !TextSanitizer.isSystemOrStickerNoise(marker)
    }
}
