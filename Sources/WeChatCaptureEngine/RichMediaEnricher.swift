import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision
import WeChatForAgentCore

// MARK: - Private Attachment Persistence (0o700 dir / 0o600 atomic file / SHA-256 dedup)

public enum MediaAttachmentStore: Sendable {
    /// Writes image/media bytes atomically into `<rootDir>/attachments/<prefix>_<sha256_12>.<ext>`
    /// with strict `0o700` directory and `0o600` file permissions, returning whether a new file was created.
    public static func savePrivateImageDetailed(
        data: Data,
        prefix: String = "img",
        fileExtension rawExt: String = "png",
        rootDir: URL
    ) -> (url: URL, createdNew: Bool)? {
        guard !data.isEmpty else { return nil }
        let fm = FileManager.default
        let stdRoot = rootDir.standardizedFileURL
        var rootSt = stat()
        if lstat(stdRoot.path, &rootSt) == 0 && (rootSt.st_mode & S_IFMT) != S_IFDIR {
            return nil
        }
        let attachmentsDir = stdRoot.appendingPathComponent("attachments", isDirectory: true)
        var dirSt = stat()
        if lstat(attachmentsDir.path, &dirSt) == 0 && (dirSt.st_mode & S_IFMT) != S_IFDIR {
            return nil
        }
        let safePrefix = String(prefix.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") })
        let finalPrefix = safePrefix.isEmpty ? "img" : safePrefix
        let safeExt = String(rawExt.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) })
        let finalExt = safeExt.isEmpty ? "png" : safeExt

        let digest = SHA256.hash(data: data)
        let shortHash = digest.map { String(format: "%02x", $0) }.joined().prefix(12)
        let destURL = attachmentsDir.appendingPathComponent("\(finalPrefix)_\(shortHash).\(finalExt)")

        do {
            try fm.createDirectory(
                at: attachmentsDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let dfd = Darwin.open(attachmentsDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard dfd >= 0 else { return nil }
            _ = fchmod(dfd, 0o700)
            Darwin.close(dfd)

            var destSt = stat()
            if lstat(destURL.path, &destSt) == 0 {
                guard (destSt.st_mode & S_IFMT) == S_IFREG else { return nil }
                let efd = Darwin.open(destURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                if efd >= 0 {
                    _ = fchmod(efd, 0o600)
                    Darwin.close(efd)
                }
                return (destURL, false)
            }

            let tempURL = attachmentsDir.appendingPathComponent(".tmp_\(UUID().uuidString)")
            let tfd = Darwin.open(tempURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            guard tfd >= 0 else { return nil }
            _ = fchmod(tfd, 0o600)
            var written = 0
            let ok = data.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return true }
                while written < raw.count {
                    let n = Darwin.write(tfd, base.advanced(by: written), raw.count - written)
                    if n <= 0 { return false }
                    written += n
                }
                return true
            }
            Darwin.close(tfd)
            guard ok else {
                _ = Darwin.unlink(tempURL.path)
                return nil
            }
            if Darwin.rename(tempURL.path, destURL.path) != 0 {
                _ = Darwin.unlink(tempURL.path)
                return nil
            }
            return (destURL, true)
        } catch {
            return nil
        }
    }

    /// Writes image/media bytes atomically into `<rootDir>/attachments/<prefix>_<sha256_12>.<ext>`.
    public static func savePrivateImage(
        data: Data,
        prefix: String = "img",
        fileExtension rawExt: String = "png",
        rootDir: URL
    ) -> URL? {
        savePrivateImageDetailed(data: data, prefix: prefix, fileExtension: rawExt, rootDir: rootDir)?.url
    }

    public static func abbreviateHomePath(
        _ path: String,
        homeDirectoryPath: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String {
        if path == homeDirectoryPath { return "~" }
        if path.hasPrefix(homeDirectoryPath + "/") {
            return "~" + path.dropFirst(homeDirectoryPath.count)
        }
        return path
    }

    public static func formatImageBubbleText(
        fileURL: URL,
        homeDirectoryPath: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String {
        "[图片] @\(abbreviateHomePath(fileURL.path, homeDirectoryPath: homeDirectoryPath))"
    }

    /// Encodes a `CGImage` as PNG data via thread-safe `ImageIO` (`CGImageDestination`) so background tasks
    /// never depend on AppKit's `NSBitmapImageRep`.
    public static func encodePNG(cgImage: CGImage) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}

// MARK: - Pure Menu Selection & Formatting Policy (Unit-Tested)

public enum RichMediaMenuPolicy: Sendable {
    public struct MenuCandidate: Equatable, Sendable {
        public let label: String
        public let screenPoint: CGPoint

        public init(label: String, screenPoint: CGPoint) {
            self.label = label
            self.screenPoint = screenPoint
        }
    }

    private static let linkCardTier0: Set<String> = [
        "复制链接", "复制网址", "复制链接地址",
        "拷贝链接", "拷贝网址", "拷贝链接地址",
        "copylink", "copyurl", "copylinkaddress",
    ]
    private static let linkCardTier1: Set<String> = [
        "复制", "拷贝", "copy",
    ]
    private static let imageTier0: Set<String> = [
        "复制图片", "拷贝图片", "copyimage",
    ]
    private static let imageTier1: Set<String> = [
        "复制", "拷贝", "copy",
    ]
    private static let openWithTriggerLabels: Set<String> = [
        "打开方式", "使用其他应用打开", "openwith",
    ]

    /// Normalizes a menu item title by stripping shortcut hints (`⌘C`, `Ctrl+C`), submenu arrows (`>`, `›`),
    /// whitespace, punctuation, and symbols so exact-match allowlists never misfire on destructive actions.
    public static func normalizedMenuLabel(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: #"\s*[⌘⌃⌥⇧]+.*$"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s*\([A-Za-z]\)$"#, with: "", options: .regularExpression)
        let collapsed = s.lowercased().unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0)
                && !CharacterSet.punctuationCharacters.contains($0)
                && !CharacterSet.symbols.contains($0)
        }
        return String(String.UnicodeScalarView(collapsed))
    }

    /// Normalizes an application row in macOS's `打开方式 >` submenu by stripping version/default parentheticals
    /// (e.g. `(0.6.2)`, `(默认)`) and trailing `.app`, then collapsing whitespace/punctuation/symbols.
    public static func normalizedAppTargetLabel(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: #"\s*[\(（][^\)）]{1,24}[\)）]\s*$"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)\.app$"#, with: "", options: .regularExpression)
        let collapsed = s.lowercased().unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0)
                && !CharacterSet.punctuationCharacters.contains($0)
                && !CharacterSet.symbols.contains($0)
        }
        return String(String.UnicodeScalarView(collapsed))
    }

    /// Selects the cascading `打开方式 >` submenu trigger on link cards (strictly rejecting `在微信中打开`,
    /// `使用默认浏览器打开`, `转发`, `收藏`, `删除`, etc.).
    public static func selectOpenWithTrigger(candidates: [MenuCandidate]) -> MenuCandidate? {
        for candidate in candidates {
            let norm = normalizedMenuLabel(candidate.label)
            if openWithTriggerLabels.contains(norm) {
                return candidate
            }
        }
        return nil
    }

    /// Selects ONLY `WeChat for Agent` inside the `打开方式 >` submenu so no external browser ever opens.
    public static func selectOpenWithAppTarget(
        candidates: [MenuCandidate],
        targetNormalizedName: String = "wechatforagent"
    ) -> MenuCandidate? {
        guard !targetNormalizedName.isEmpty else { return nil }
        for candidate in candidates {
            if normalizedAppTargetLabel(candidate.label) == targetNormalizedName {
                return candidate
            }
        }
        return nil
    }

    /// Selects the highest-priority safe read-only copy menu item for a `.linkCard` or `.image` bubble.
    /// Returns `nil` when no exact allowlisted label matches (never guesses or clicks unknown items).
    public static func selectBestMenuItem(
        candidates: [MenuCandidate],
        for kind: CapturedBubbleKind
    ) -> MenuCandidate? {
        let tier0: Set<String>
        let tier1: Set<String>
        switch kind {
        case .linkCard:
            tier0 = linkCardTier0
            tier1 = linkCardTier1
        case .image:
            tier0 = imageTier0
            tier1 = imageTier1
        case .text:
            return nil
        }
        var fallbackMatch: MenuCandidate? = nil
        for candidate in candidates {
            let norm = normalizedMenuLabel(candidate.label)
            guard !norm.isEmpty else { continue }
            if tier0.contains(norm) {
                return candidate
            }
            if fallbackMatch == nil && tier1.contains(norm) {
                fallbackMatch = candidate
            }
        }
        return fallbackMatch
    }

    /// Appends a discovered URL to link-card text cleanly without duplicating it.
    public static func formatEnrichedCardText(existingText: String, url: String) -> String {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else { return existingText }
        let trimmedText = existingText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedText.contains(trimmedURL) {
            return trimmedText
        }
        if trimmedText.isEmpty {
            return trimmedURL
        }
        return "\(trimmedText)\n\(trimmedURL)"
    }

    public static func cardCacheKey(for text: String) -> String {
        TextSanitizer.normalizeForDedup(text)
    }
}

// MARK: - Lossless Pasteboard Snapshot & Restore Guard

@MainActor
public final class PasteboardGuard {
    private struct SavedItem {
        let entries: [(NSPasteboard.PasteboardType, Data)]
    }

    /// Cap snapshotted bytes at 32 MB to avoid OOM when a user has huge multi-representation assets copied.
    public nonisolated static let maxSnapshotBytes: Int = 32 * 1024 * 1024

    public let initialChangeCount: Int
    private let pasteboard: NSPasteboard
    private let savedItems: [SavedItem]

    private init(pasteboard: NSPasteboard, initialChangeCount: Int, savedItems: [SavedItem]) {
        self.pasteboard = pasteboard
        self.initialChangeCount = initialChangeCount
        self.savedItems = savedItems
    }

    /// Captures all current items & types from `pasteboard`, failing closed (`nil`) if:
    /// - sensitive/Vault clipboard markers are present,
    /// - any non-empty item is lazy/promised (zero readable `Data` representations — avoids wiping it), or
    /// - total snapshotted bytes exceed `maxBytes`.
    public static func capture(
        from pasteboard: NSPasteboard = .general,
        maxBytes: Int = maxSnapshotBytes
    ) -> PasteboardGuard? {
        guard !WeChatClipboardWatcher.containsSensitiveContent(in: pasteboard) else {
            return nil
        }
        let changeCount = pasteboard.changeCount
        var snapshots: [SavedItem] = []
        var totalBytes = 0
        if let items = pasteboard.pasteboardItems {
            for item in items {
                guard !item.types.isEmpty else { continue }
                var entries: [(NSPasteboard.PasteboardType, Data)] = []
                for type in item.types {
                    if let data = item.data(forType: type) {
                        totalBytes += data.count
                        if totalBytes > maxBytes {
                            return nil
                        }
                        entries.append((type, data))
                    }
                }
                // Fail closed if a non-empty item yielded zero readable data (e.g. promised file clipboard).
                guard !entries.isEmpty else { return nil }
                snapshots.append(SavedItem(entries: entries))
            }
        }
        return PasteboardGuard(pasteboard: pasteboard, initialChangeCount: changeCount, savedItems: snapshots)
    }

    /// Restores the exact snapshotted pasteboard contents and returns the resulting `changeCount`.
    @discardableResult
    public func restore() -> Int {
        pasteboard.clearContents()
        guard !savedItems.isEmpty else { return pasteboard.changeCount }
        var restored: [NSPasteboardItem] = []
        for saved in savedItems {
            let item = NSPasteboardItem()
            for (type, data) in saved.entries {
                item.setData(data, forType: type)
            }
            restored.append(item)
        }
        pasteboard.writeObjects(restored)
        return pasteboard.changeCount
    }

    /// Restores the snapshotted pasteboard ONLY if Plan B mutated it, no external app overwrote it
    /// since `expectedChangeCount`, and no sensitive clipboard content is currently present.
    @discardableResult
    public func restoreIfUncontested(didMutate: Bool, expectedChangeCount: Int) -> Int? {
        guard didMutate else { return nil }
        guard pasteboard.changeCount == expectedChangeCount else { return nil }
        guard !WeChatClipboardWatcher.containsSensitiveContent(in: pasteboard) else { return nil }
        return restore()
    }
}

// MARK: - Zero-Flash LaunchServices URL Receiver (`打开方式 > → WeChat for Agent`)

/// Receives validated `http://` / `https://` URLs delivered via macOS LaunchServices (`application(_:open:)`).
/// During active Plan B capture, resolves the armed capture window in memory (< 5ms, zero browser window flash,
/// zero clipboard mutation). Outside capture, invokes `onManualLinkReceived` so users can also right-click any
/// WeChat link card → `打开方式 → WeChat for Agent` to copy its URL directly.
@MainActor
public final class RichMediaLinkReceiver {
    public static let shared = RichMediaLinkReceiver()

    public var onManualLinkReceived: ((String) -> Void)?

    private var armedToken: UUID?
    private var bufferedURL: (token: UUID, url: String)?
    private var activeWaiter: (token: UUID, continuation: CheckedContinuation<String?, Never>, watcher: Task<Void, Never>?)?
    private var activeEnrichmentDepth: Int = 0
    private var suppressManualUntilUptimeNs: UInt64 = 0

    public init() {}

    /// Marks an automated Plan B enrichment loop as active so delayed LaunchServices callbacks arriving
    /// between cards can never fall through to `onManualLinkReceived` and mutate the clipboard.
    public func beginAutomatedEnrichment() {
        activeEnrichmentDepth += 1
    }

    public func endAutomatedEnrichment() {
        activeEnrichmentDepth = max(0, activeEnrichmentDepth - 1)
    }

    /// Suppresses BOTH manual fallback delivery AND new automated capture windows during the grace
    /// window after a timed-out/cancelled automated `打开方式 >` click so a late `application(_:open:)`
    /// from Card A can NEVER misattribute onto Card B OR clobber a protected clipboard.
    public func suppressManualDelivery(forNanoseconds duration: UInt64 = 3_000_000_000) {
        let now = DispatchTime.now().uptimeNanoseconds
        let (sum, overflow) = now.addingReportingOverflow(duration)
        let until = overflow ? UInt64.max : sum
        suppressManualUntilUptimeNs = max(suppressManualUntilUptimeNs, until)
    }

    /// Returns `true` while a post-timeout late-callback isolation window is still active.
    public var isInLateCallbackQuarantine: Bool {
        DispatchTime.now().uptimeNanoseconds < suppressManualUntilUptimeNs
    }

    /// Arms a one-shot capture slot BEFORE clicking `WeChat for Agent` in `打开方式 >` so an immediate
    /// LaunchServices callback can never race ahead of `awaitArmedURL`.
    public func armCaptureWindow() -> UUID {
        if let stale = activeWaiter {
            activeWaiter = nil
            stale.watcher?.cancel()
            stale.continuation.resume(returning: nil)
        }
        let token = UUID()
        armedToken = token
        bufferedURL = nil
        return token
    }

    /// Cancels and cleans up an armed capture slot cleanly without leaking continuations.
    public func disarmCaptureWindow(token: UUID) {
        if let waiter = activeWaiter, waiter.token == token {
            activeWaiter = nil
            waiter.watcher?.cancel()
            waiter.continuation.resume(returning: nil)
        }
        if armedToken == token {
            armedToken = nil
        }
        if bufferedURL?.token == token {
            bufferedURL = nil
        }
    }

    /// Entry point invoked from `NSApplicationDelegate.application(_:open:)`.
    public func handleIncomingURLs(_ urls: [URL]) {
        guard let validURL = urls.lazy.compactMap({ WeChatClipboardWatcher.validatedHTTPURLString($0.absoluteString) }).first else {
            return
        }
        if let waiter = activeWaiter {
            activeWaiter = nil
            armedToken = nil
            bufferedURL = nil
            waiter.watcher?.cancel()
            waiter.continuation.resume(returning: validURL)
            return
        }
        if let token = armedToken {
            if bufferedURL?.token != token {
                bufferedURL = (token, validURL)
            }
            armedToken = nil
            return
        }
        let now = DispatchTime.now().uptimeNanoseconds
        if activeEnrichmentDepth > 0 || now < suppressManualUntilUptimeNs {
            return
        }
        onManualLinkReceived?(validURL)
    }

    /// Awaits a URL delivered to `token`, returning immediately if already buffered, or `nil` on timeout/cancel.
    /// Rejects duplicate concurrent awaits on the same token and honors both `shouldCancel` and Swift `Task` cancellation.
    public func awaitArmedURL(
        token: UUID,
        timeoutNanoseconds: UInt64 = 1_500_000_000,
        shouldCancel: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> String? {
        if Task.isCancelled || shouldCancel?() == true {
            disarmCaptureWindow(token: token)
            return nil
        }
        if let buffered = bufferedURL, buffered.token == token {
            bufferedURL = nil
            return buffered.url
        }
        guard armedToken == token, activeWaiter == nil else { return nil }

        let (sum, overflow) = DispatchTime.now().uptimeNanoseconds.addingReportingOverflow(timeoutNanoseconds)
        let deadline = overflow ? UInt64.max : sum

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // Re-check after entering continuation in case of concurrent disarm/cancel.
                if let buffered = bufferedURL, buffered.token == token {
                    bufferedURL = nil
                    continuation.resume(returning: buffered.url)
                    return
                }
                guard armedToken == token, activeWaiter == nil, !Task.isCancelled, shouldCancel?() != true else {
                    disarmCaptureWindow(token: token)
                    continuation.resume(returning: nil)
                    return
                }
                let watcher = Task { @MainActor [weak self] in
                    while let self, self.activeWaiter?.token == token {
                        if Task.isCancelled || shouldCancel?() == true || DispatchTime.now().uptimeNanoseconds >= deadline {
                            self.disarmCaptureWindow(token: token)
                            return
                        }
                        try? await Task.sleep(nanoseconds: 40_000_000)
                    }
                }
                activeWaiter = (token, continuation, watcher)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.disarmCaptureWindow(token: token)
            }
        }
    }
}

// MARK: - Plan B: Accessibility + Visual-OCR Right-Click Enricher

/// Enriches visible WeChat link cards (extracting hidden real URLs via direct copy OR zero-flash
/// `打开方式 > → WeChat for Agent` LaunchServices handoff) and image bubbles (fetching full-resolution
/// originals) via two-tier context-menu automation:
/// 1. Native Accessibility (`AXMenuItem`) inspection & `AXPress`,
/// 2. ScreenCaptureKit + Apple Vision OCR strictly on newly appeared Qt/native popup menu windows.
///
/// Strictly runs ONLY during explicit user-initiated capture (never passive ambient OCR), ensures global
/// user-intervention monitoring is active from Step 0, re-verifies frontmost WeChat focus before every
/// synthetic click/Escape, fails closed on sensitive/promised clipboards, and restores only uncontested writes.
@MainActor
public final class RichMediaEnricher {
    public struct EnrichmentResult: Sendable {
        public let bubbles: [CapturedBubble]
        public let enrichedLinkCount: Int
        public let upgradedOriginalImageCount: Int
    }

    private enum MenuActionOutcome {
        case clipboardCopy
        case directURL(String)
        case none
    }

    private struct CachedImageRecord {
        let hash: UInt64
        let path: String
        let isOriginal: Bool
    }

    private static let maxPopupDistancePt: CGFloat = 450.0

    private let maxActionsPerSession: Int
    private let openWithTargetName: String
    private let linkReceiver: RichMediaLinkReceiver
    private var actionsUsed: Int = 0
    private var cachedCardURLs: [String: String] = [:]
    private var attemptedCardKeys: Set<String> = []
    private var cachedImages: [CachedImageRecord] = []
    private var attemptedImageHashes: [UInt64] = []

    public init(
        maxActionsPerSession: Int = 16,
        openWithTargetName: String = "wechatforagent",
        linkReceiver: RichMediaLinkReceiver? = nil
    ) {
        self.maxActionsPerSession = max(0, maxActionsPerSession)
        let normalizedTarget = RichMediaMenuPolicy.normalizedAppTargetLabel(openWithTargetName)
        self.openWithTargetName = normalizedTarget.isEmpty ? "wechatforagent" : normalizedTarget
        self.linkReceiver = linkReceiver ?? .shared
    }

    public func resetForSession() {
        actionsUsed = 0
        cachedCardURLs.removeAll()
        attemptedCardKeys.removeAll()
        cachedImages.removeAll()
        attemptedImageHashes.removeAll()
    }

    public func enrichFrameBubbles(
        _ inputBubbles: [CapturedBubble],
        windowID: CGWindowID,
        windowFrame: CGRect,
        ownerPID: pid_t,
        attachmentsRoot: URL,
        autoScroller: AutoScroller,
        recognizer: WeChatFrameRecognizer,
        sessionCreatedCropPaths: Set<String> = [],
        stitchedMediaPaths: Set<String> = [],
        setClipboardSuppressed: ((Bool) -> Void)? = nil,
        markSelfClipboardWrite: ((Int) -> Void)? = nil,
        onStatusLabel: ((String) -> Void)? = nil
    ) async -> EnrichmentResult {
        var bubbles = inputBubbles
        var enrichedLinkCount = 0
        var upgradedOriginalImageCount = 0

        func removeSupersededCropIfSafe(_ oldPath: String?, newPath: String) {
            guard let oldPath,
                  oldPath != newPath,
                  oldPath.contains("/attachments/img_"),
                  sessionCreatedCropPaths.contains(oldPath),
                  !stitchedMediaPaths.contains(oldPath),
                  !bubbles.contains(where: { $0.mediaPath == oldPath })
            else { return }
            try? FileManager.default.removeItem(atPath: oldPath)
        }

        // Pass 1: apply any already-cached URLs or original image paths with zero clicks.
        var pendingIndices: [Int] = []
        for idx in bubbles.indices {
            var b = bubbles[idx]
            switch b.kind {
            case .linkCard:
                guard b.sharedURL == nil else { continue }
                let key = RichMediaMenuPolicy.cardCacheKey(for: b.text)
                guard !key.isEmpty else { continue }
                if let cachedURL = cachedCardURLs[key] {
                    b.sharedURL = cachedURL
                    b.text = RichMediaMenuPolicy.formatEnrichedCardText(existingText: b.text, url: cachedURL)
                    bubbles[idx] = b
                    continue
                }
                guard !attemptedCardKeys.contains(key),
                      !b.isTopClipped && !b.isBottomClipped,
                      b.windowNormalizedRect != nil else { continue }
                pendingIndices.append(idx)

            case .image:
                guard !b.isOriginalMedia else { continue }
                if let h = b.mediaHash,
                   let match = cachedImages.first(where: { PerceptualHash.matches($0.hash, h) })
                {
                    let oldPath = b.mediaPath
                    b.mediaPath = match.path
                    b.text = MediaAttachmentStore.formatImageBubbleText(fileURL: URL(fileURLWithPath: match.path))
                    b.isOriginalMedia = match.isOriginal
                    bubbles[idx] = b
                    removeSupersededCropIfSafe(oldPath, newPath: match.path)
                    continue
                }
                if let h = b.mediaHash,
                   attemptedImageHashes.contains(where: { PerceptualHash.matches($0, h) })
                {
                    continue
                }
                guard !b.isTopClipped && !b.isBottomClipped,
                      b.windowNormalizedRect != nil else { continue }
                pendingIndices.append(idx)

            case .text:
                continue
            }
        }

        guard !pendingIndices.isEmpty,
              actionsUsed < maxActionsPerSession,
              CaptureBoundary.hasAccessibilityPermission(),
              Self.canSendSyntheticInput(mainWindowID: windowID, autoScroller: autoScroller) else {
            return EnrichmentResult(
                bubbles: bubbles,
                enrichedLinkCount: enrichedLinkCount,
                upgradedOriginalImageCount: upgradedOriginalImageCount
            )
        }

        // Fail closed on sensitive / Vault / promised / oversized clipboards for clipboard-based actions.
        // Link cards can still use zero-clipboard `打开方式 > → WeChat for Agent` safely even if pbGuard is nil.
        let pasteboard = NSPasteboard.general
        let pbGuard = PasteboardGuard.capture(from: pasteboard)
        let allowClipboardCopy = (pbGuard != nil)
        let eligibleIndices = pendingIndices.filter { idx in
            bubbles[idx].kind == .linkCard || allowClipboardCopy
        }
        guard !eligibleIndices.isEmpty else {
            return EnrichmentResult(
                bubbles: bubbles,
                enrichedLinkCount: enrichedLinkCount,
                upgradedOriginalImageCount: upgradedOriginalImageCount
            )
        }

        var didMutatePasteboard = false
        var lastExpectedChangeCount = pbGuard?.initialChangeCount ?? pasteboard.changeCount
        linkReceiver.beginAutomatedEnrichment()
        if allowClipboardCopy {
            setClipboardSuppressed?(true)
        }
        defer {
            linkReceiver.endAutomatedEnrichment()
            if let pbGuard {
                if let restoredCount = pbGuard.restoreIfUncontested(
                    didMutate: didMutatePasteboard,
                    expectedChangeCount: lastExpectedChangeCount
                ) {
                    markSelfClipboardWrite?(restoredCount)
                } else if didMutatePasteboard {
                    markSelfClipboardWrite?(pasteboard.changeCount)
                }
                setClipboardSuppressed?(false)
            }
        }

        for idx in eligibleIndices {
            guard actionsUsed < maxActionsPerSession,
                  Self.canSendSyntheticInput(mainWindowID: windowID, autoScroller: autoScroller) else {
                break
            }
            var b = bubbles[idx]
            guard let normRect = b.windowNormalizedRect else { continue }

            // Mark attempted before clicking so a failing card/image is never retried across scroll steps.
            let cardKey: String?
            if b.kind == .linkCard {
                let k = RichMediaMenuPolicy.cardCacheKey(for: b.text)
                cardKey = k
                attemptedCardKeys.insert(k)
                onStatusLabel?("提取卡片链接…")
            } else {
                cardKey = nil
                if let h = b.mediaHash, PerceptualHash.hasUsableEntropy(h) {
                    attemptedImageHashes.append(h)
                }
                onStatusLabel?("提取高清原图…")
            }

            actionsUsed += 1

            let clickPt = CGPoint(
                x: windowFrame.minX + (b.kind == .linkCard ? (normRect.minX + normRect.width * 0.35) : normRect.midX) * windowFrame.width,
                y: windowFrame.minY + (b.kind == .linkCard ? (normRect.minY + normRect.height * 0.45) : normRect.midY) * windowFrame.height
            )

            let preWindowIDs = Self.currentWindowIDs(for: ownerPID)
            let preChangeCount = pasteboard.changeCount

            // 1. Ensure user-intervention monitoring is active (crucial on Step 0 before any scroll step!)
            //    and open the context menu with tagged synthetic events.
            autoScroller.ensureMonitoringUserIntervention(at: clickPt, suppressDuration: 0.45)
            guard Self.canSendSyntheticInput(mainWindowID: windowID, autoScroller: autoScroller) else { break }
            Self.postSyntheticMove(to: clickPt)
            try? await Task.sleep(nanoseconds: 25_000_000)
            guard Self.canSendSyntheticInput(mainWindowID: windowID, autoScroller: autoScroller) else { break }
            Self.postSyntheticClick(at: clickPt, button: .right)

            // Poll up to 270ms for the context menu popup window to appear (fast on snappy frames, resilient under load).
            var popupAppeared = false
            for _ in 0..<9 {
                try? await Task.sleep(nanoseconds: 30_000_000)
                if !Self.canSendSyntheticInput(mainWindowID: windowID, autoScroller: autoScroller) { break }
                if !Self.newPopupWindows(for: ownerPID, excluding: preWindowIDs, near: clickPt).isEmpty {
                    popupAppeared = true
                    break
                }
            }
            if popupAppeared {
                try? await Task.sleep(nanoseconds: 40_000_000)
            }

            if !Self.canSendSyntheticInput(mainWindowID: windowID, autoScroller: autoScroller) {
                await Self.dismissMenusIfOpen(
                    ownerPID: ownerPID,
                    mainWindowID: windowID,
                    preWindowIDs: preWindowIDs,
                    near: clickPt,
                    autoScroller: autoScroller
                )
                break
            }

            // 2. Locate and trigger safe read-only extraction (direct copy OR zero-flash `打开方式 > → WeChat for Agent`).
            let outcome = await triggerSafeExtractionAction(
                for: b.kind,
                allowClipboardCopy: allowClipboardCopy,
                ownerPID: ownerPID,
                mainWindowID: windowID,
                clickPoint: clickPt,
                preWindowIDs: preWindowIDs,
                autoScroller: autoScroller,
                recognizer: recognizer
            )

            switch outcome {
            case .none:
                await Self.dismissMenusIfOpen(
                    ownerPID: ownerPID,
                    mainWindowID: windowID,
                    preWindowIDs: preWindowIDs,
                    near: clickPt,
                    autoScroller: autoScroller
                )
                try? await Task.sleep(nanoseconds: 60_000_000)
                continue

            case .directURL(let url):
                await Self.dismissMenusIfOpen(
                    ownerPID: ownerPID,
                    mainWindowID: windowID,
                    preWindowIDs: preWindowIDs,
                    near: clickPt,
                    autoScroller: autoScroller
                )
                if b.kind == .linkCard {
                    if let cardKey, !cardKey.isEmpty {
                        cachedCardURLs[cardKey] = url
                    }
                    b.sharedURL = url
                    b.text = RichMediaMenuPolicy.formatEnrichedCardText(existingText: b.text, url: url)
                    bubbles[idx] = b
                    enrichedLinkCount += 1
                }
                continue

            case .clipboardCopy:
                break
            }

            // 3. Wait briefly for WeChat to populate NSPasteboard.general (up to 500ms; breaks immediately on change).
            var updated = false
            for _ in 0..<20 {
                if pasteboard.changeCount != preChangeCount {
                    updated = true
                    didMutatePasteboard = true
                    lastExpectedChangeCount = pasteboard.changeCount
                    break
                }
                try? await Task.sleep(nanoseconds: 25_000_000)
            }

            // Dismiss any lingering menu cleanly ONLY if WeChat is still frontmost and user has not intervened.
            await Self.dismissMenusIfOpen(
                ownerPID: ownerPID,
                mainWindowID: windowID,
                preWindowIDs: preWindowIDs,
                near: clickPt,
                autoScroller: autoScroller
            )

            guard updated else { continue }

            // 4. Parse clipboard payload and upgrade the bubble in place.
            switch b.kind {
            case .linkCard:
                if let url = WeChatClipboardWatcher.extractHTTPURL(from: pasteboard) {
                    if let cardKey, !cardKey.isEmpty {
                        cachedCardURLs[cardKey] = url
                    }
                    b.sharedURL = url
                    b.text = RichMediaMenuPolicy.formatEnrichedCardText(existingText: b.text, url: url)
                    bubbles[idx] = b
                    enrichedLinkCount += 1
                }
            case .image:
                if let payload = WeChatClipboardWatcher.extractImagePayload(from: pasteboard),
                   let savedURL = MediaAttachmentStore.savePrivateImage(
                       data: payload.data,
                       prefix: "orig",
                       fileExtension: payload.ext,
                       rootDir: attachmentsRoot
                   )
                {
                    let oldPath = b.mediaPath
                    b.mediaPath = savedURL.path
                    b.text = MediaAttachmentStore.formatImageBubbleText(fileURL: savedURL)
                    b.isOriginalMedia = true
                    bubbles[idx] = b
                    upgradedOriginalImageCount += 1
                    if let h = b.mediaHash, PerceptualHash.hasUsableEntropy(h) {
                        cachedImages.append(CachedImageRecord(hash: h, path: savedURL.path, isOriginal: true))
                    }
                    removeSupersededCropIfSafe(oldPath, newPath: savedURL.path)
                }
            case .text:
                break
            }
        }

        return EnrichmentResult(
            bubbles: bubbles,
            enrichedLinkCount: enrichedLinkCount,
            upgradedOriginalImageCount: upgradedOriginalImageCount
        )
    }

    // MARK: - Two-Tier Menu Locator (Direct Copy + Cascading `打开方式 > → WeChat for Agent`)

    private static func canSendSyntheticInput(mainWindowID: CGWindowID, autoScroller: AutoScroller) -> Bool {
        !autoScroller.isCancelled
            && !autoScroller.didUserIntervene
            && CaptureBoundary.findWeChatChatWindow(requireFrontmost: true)?.windowID == mainWindowID
    }

    private static func framesMatch(_ a: CGRect, _ b: CGRect, tol: CGFloat = 4.0) -> Bool {
        abs(a.minX - b.minX) <= tol
            && abs(a.minY - b.minY) <= tol
            && abs(a.width - b.width) <= tol
            && abs(a.height - b.height) <= tol
    }

    private static func dismissMenusIfOpen(
        ownerPID: pid_t,
        mainWindowID: CGWindowID,
        preWindowIDs: Set<CGWindowID>,
        near clickPoint: CGPoint,
        autoScroller: AutoScroller
    ) async {
        for _ in 0..<2 {
            guard !autoScroller.didUserIntervene,
                  CaptureBoundary.findWeChatChatWindow(requireFrontmost: true)?.windowID == mainWindowID,
                  !newPopupWindows(for: ownerPID, excluding: preWindowIDs, near: clickPoint).isEmpty else {
                break
            }
            postSyntheticEscape()
            try? await Task.sleep(nanoseconds: 35_000_000)
        }
    }

    private func triggerSafeExtractionAction(
        for kind: CapturedBubbleKind,
        allowClipboardCopy: Bool,
        ownerPID: pid_t,
        mainWindowID: CGWindowID,
        clickPoint: CGPoint,
        preWindowIDs: Set<CGWindowID>,
        autoScroller: AutoScroller,
        recognizer: WeChatFrameRecognizer
    ) async -> MenuActionOutcome {
        guard Self.canSendSyntheticInput(mainWindowID: mainWindowID, autoScroller: autoScroller) else {
            return .none
        }

        // Tier 1: Native AXMenu / AXMenuItem lookup scoped near `clickPoint` (~5ms)
        let axItems = Self.collectAXMenuCandidates(ownerPID: ownerPID, near: clickPoint)
        if !axItems.isEmpty {
            let candidates = axItems.map { RichMediaMenuPolicy.MenuCandidate(label: $0.label, screenPoint: $0.center) }
            if allowClipboardCopy,
               let chosen = RichMediaMenuPolicy.selectBestMenuItem(candidates: candidates, for: kind),
               let match = axItems.first(where: { $0.label == chosen.label && $0.center == chosen.screenPoint })
            {
                guard Self.canSendSyntheticInput(mainWindowID: mainWindowID, autoScroller: autoScroller) else {
                    return .none
                }
                if AXUIElementPerformAction(match.element, kAXPressAction as CFString) == .success {
                    return .clipboardCopy
                }
                if match.center.x.isFinite && match.center.y.isFinite && (match.center.x != 0 || match.center.y != 0) {
                    autoScroller.ensureMonitoringUserIntervention(at: match.center, suppressDuration: 0.35)
                    Self.postSyntheticMove(to: match.center)
                    try? await Task.sleep(nanoseconds: 20_000_000)
                    guard Self.canSendSyntheticInput(mainWindowID: mainWindowID, autoScroller: autoScroller) else {
                        return .none
                    }
                    Self.postSyntheticClick(at: match.center, button: .left)
                    return .clipboardCopy
                }
            }
        }

        // Tier 2: ScreenCaptureKit + Apple Vision OCR strictly on the nearest newly appeared popup menu window.
        // Never OCR static chat canvas (prevents untrusted chat messages reading "复制"/"打开方式" from being clicked!).
        let popupWins = Self.newPopupWindows(for: ownerPID, excluding: preWindowIDs, near: clickPoint)
        guard let popup = popupWins.first,
              let captured = try? await recognizer.captureAnyWindowImage(windowID: popup.id) else {
            return .none
        }

        let visualCandidates = await Task.detached(priority: .userInitiated) {
            Self.recognizeMenuCandidates(in: captured.image, screenFrame: captured.windowFrame)
        }.value

        // Fast Path A: Direct read-only copy verb (`复制链接` / `复制图片` / `复制` / `拷贝*`)
        if allowClipboardCopy,
           let chosen = RichMediaMenuPolicy.selectBestMenuItem(candidates: visualCandidates, for: kind)
        {
            guard Self.canSendSyntheticInput(mainWindowID: mainWindowID, autoScroller: autoScroller),
                  let livePopupFrame = Self.windowFrameIfOnScreen(windowID: popup.id, ownerPID: ownerPID),
                  livePopupFrame.insetBy(dx: -2, dy: -2).contains(chosen.screenPoint) else {
                return .none
            }

            autoScroller.ensureMonitoringUserIntervention(at: chosen.screenPoint, suppressDuration: 0.35)
            Self.postSyntheticMove(to: chosen.screenPoint)
            try? await Task.sleep(nanoseconds: 25_000_000)
            guard Self.canSendSyntheticInput(mainWindowID: mainWindowID, autoScroller: autoScroller),
                  let liveFrameAgain = Self.windowFrameIfOnScreen(windowID: popup.id, ownerPID: ownerPID),
                  liveFrameAgain.insetBy(dx: -2, dy: -2).contains(chosen.screenPoint) else {
                return .none
            }
            Self.postSyntheticClick(at: chosen.screenPoint, button: .left)
            return .clipboardCopy
        }

        // Fast Path B (macOS WeChat 4.2.1 link cards have no "复制", only "打开方式 >"):
        // Hover `打开方式 >` and click ONLY `WeChat for Agent` so LaunchServices delivers the exact URL
        // directly to our background accessory app with zero browser window flash.
        if kind == .linkCard,
           let openWith = RichMediaMenuPolicy.selectOpenWithTrigger(candidates: visualCandidates)
        {
            if let url = await triggerOpenWithSubmenu(
                openWith: openWith,
                parentPopupID: popup.id,
                ownerPID: ownerPID,
                mainWindowID: mainWindowID,
                autoScroller: autoScroller,
                recognizer: recognizer
            ) {
                return .directURL(url)
            }
        }

        return .none
    }

    private func triggerOpenWithSubmenu(
        openWith: RichMediaMenuPolicy.MenuCandidate,
        parentPopupID: CGWindowID,
        ownerPID: pid_t,
        mainWindowID: CGWindowID,
        autoScroller: AutoScroller,
        recognizer: WeChatFrameRecognizer
    ) async -> String? {
        guard Self.canSendSyntheticInput(mainWindowID: mainWindowID, autoScroller: autoScroller),
              let liveParent = Self.windowFrameIfOnScreen(windowID: parentPopupID, ownerPID: ownerPID),
              liveParent.insetBy(dx: -2, dy: -2).contains(openWith.screenPoint) else {
            return nil
        }

        let preSubmenuIDs = Self.currentWindowIDs(for: ownerPID)
        autoScroller.ensureMonitoringUserIntervention(at: openWith.screenPoint, suppressDuration: 0.60)
        Self.postSyntheticMove(to: openWith.screenPoint)

        // Poll up to 390ms for Qt 6's cascading `打开方式 >` submenu window to open on hover.
        var submenuPopup: (id: CGWindowID, frame: CGRect)? = nil
        for tick in 0..<13 {
            try? await Task.sleep(nanoseconds: 30_000_000)
            guard Self.canSendSyntheticInput(mainWindowID: mainWindowID, autoScroller: autoScroller) else {
                return nil
            }
            if let found = Self.newPopupWindows(for: ownerPID, excluding: preSubmenuIDs, near: openWith.screenPoint).first {
                submenuPopup = found
                break
            }
            if tick == 5, let curParent = Self.windowFrameIfOnScreen(windowID: parentPopupID, ownerPID: ownerPID) {
                let nudgedX = min(curParent.maxX - 6, openWith.screenPoint.x + 8)
                let nudged = CGPoint(x: nudgedX, y: openWith.screenPoint.y)
                if curParent.insetBy(dx: -2, dy: -2).contains(nudged) {
                    autoScroller.ensureMonitoringUserIntervention(at: nudged, suppressDuration: 0.45)
                    Self.postSyntheticMove(to: nudged)
                }
            }
        }

        guard let submenu = submenuPopup else { return nil }
        try? await Task.sleep(nanoseconds: 45_000_000)

        guard Self.canSendSyntheticInput(mainWindowID: mainWindowID, autoScroller: autoScroller),
              let capturedSub = try? await recognizer.captureAnyWindowImage(windowID: submenu.id) else {
            return nil
        }

        let subCandidates = await Task.detached(priority: .userInitiated) {
            Self.recognizeMenuCandidates(in: capturedSub.image, screenFrame: capturedSub.windowFrame)
        }.value

        // Strict target allowlist: ONLY click our registered receiver app (never Safari/Chrome/Arc/etc.).
        guard let appTarget = RichMediaMenuPolicy.selectOpenWithAppTarget(
            candidates: subCandidates,
            targetNormalizedName: openWithTargetName
        ) else {
            return nil
        }

        guard Self.canSendSyntheticInput(mainWindowID: mainWindowID, autoScroller: autoScroller),
              !linkReceiver.isInLateCallbackQuarantine,
              let liveSub = Self.windowFrameIfOnScreen(windowID: submenu.id, ownerPID: ownerPID),
              Self.framesMatch(liveSub, capturedSub.windowFrame),
              liveSub.insetBy(dx: -2, dy: -2).contains(appTarget.screenPoint) else {
            return nil
        }

        let token = linkReceiver.armCaptureWindow()
        var didPostClick = false
        var receivedURL: String? = nil
        defer {
            linkReceiver.disarmCaptureWindow(token: token)
            if didPostClick && receivedURL == nil {
                // Prevent a delayed LaunchServices `openURL` from falling through to manual clipboard copy.
                linkReceiver.suppressManualDelivery(forNanoseconds: 3_000_000_000)
            }
        }

        autoScroller.ensureMonitoringUserIntervention(at: appTarget.screenPoint, suppressDuration: 0.45)
        Self.postSyntheticMove(to: appTarget.screenPoint)
        try? await Task.sleep(nanoseconds: 25_000_000)

        guard Self.canSendSyntheticInput(mainWindowID: mainWindowID, autoScroller: autoScroller),
              let liveSubAgain = Self.windowFrameIfOnScreen(windowID: submenu.id, ownerPID: ownerPID),
              Self.framesMatch(liveSubAgain, capturedSub.windowFrame),
              liveSubAgain.insetBy(dx: -2, dy: -2).contains(appTarget.screenPoint) else {
            return nil
        }

        didPostClick = true
        Self.postSyntheticClick(at: appTarget.screenPoint, button: .left)

        receivedURL = await linkReceiver.awaitArmedURL(
            token: token,
            timeoutNanoseconds: 1_500_000_000,
            shouldCancel: { autoScroller.isCancelled || autoScroller.didUserIntervene }
        )

        // If LaunchServices briefly focused *our own* process (especially for `.regular` desktop apps
        // like WeChat Vault) when delivering `openURL`, cooperatively yield activation back to WeChat
        // and wait up to 450ms for WeChat to return frontmost (NEVER if the user switched to a third app!).
        let myPID = ProcessInfo.processInfo.processIdentifier
        if !autoScroller.isCancelled && !autoScroller.didUserIntervene,
           NSWorkspace.shared.frontmostApplication?.processIdentifier == myPID,
           let targetApp = NSRunningApplication(processIdentifier: ownerPID)
        {
            if #available(macOS 14.0, *) {
                NSApp.yieldActivation(to: targetApp)
            }
            targetApp.activate(options: [.activateAllWindows])
            for _ in 0..<15 {
                if autoScroller.isCancelled || autoScroller.didUserIntervene { break }
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == ownerPID {
                    break
                }
                try? await Task.sleep(nanoseconds: 30_000_000)
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }

        return receivedURL
    }

    // MARK: - AX & Vision Helpers

    private struct AXMenuCandidate {
        let label: String
        let center: CGPoint
        let element: AXUIElement
    }

    private static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, max(0, point.x - rect.maxX))
        let dy = max(rect.minY - point.y, max(0, point.y - rect.maxY))
        return hypot(dx, dy)
    }

    private static func collectAXMenuCandidates(ownerPID: pid_t, near clickPoint: CGPoint) -> [AXMenuCandidate] {
        let appAX = AXUIElementCreateApplication(ownerPID)
        var out: [AXMenuCandidate] = []
        var visited = 0

        func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
            var val: AnyObject?
            return AXUIElementCopyAttributeValue(el, name as CFString, &val) == .success ? val : nil
        }

        func elementRect(_ el: AXUIElement) -> CGRect? {
            var pos = CGPoint.zero
            var sz = CGSize.zero
            guard let pVal = attr(el, kAXPositionAttribute as String), CFGetTypeID(pVal) == AXValueGetTypeID(),
                  let sVal = attr(el, kAXSizeAttribute as String), CFGetTypeID(sVal) == AXValueGetTypeID() else {
                return nil
            }
            AXValueGetValue(pVal as! AXValue, .cgPoint, &pos)
            AXValueGetValue(sVal as! AXValue, .cgSize, &sz)
            guard pos.x.isFinite, pos.y.isFinite, sz.width >= 16, sz.height >= 12 else { return nil }
            return CGRect(origin: pos, size: sz)
        }

        func walk(_ el: AXUIElement, depth: Int, inMenu: Bool) {
            guard depth <= 6, visited < 240, out.count < 40 else { return }
            visited += 1
            let role = (attr(el, kAXRoleAttribute as String) as? String) ?? ""
            let isMenuContainer = inMenu || role == (kAXMenuRole as String) || role == "AXMenu"
            if role == (kAXMenuItemRole as String) || role == "AXMenuItem" || (isMenuContainer && role == "AXButton") {
                if let enabled = attr(el, kAXEnabledAttribute as String) as? Bool, !enabled {
                    return
                }
                guard let rect = elementRect(el),
                      Self.distance(from: clickPoint, to: rect) <= Self.maxPopupDistancePt else {
                    return
                }
                let title = ((attr(el, kAXTitleAttribute as String) as? String)
                    ?? (attr(el, kAXDescriptionAttribute as String) as? String)
                    ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !title.isEmpty && title.count <= 40 {
                    out.append(AXMenuCandidate(
                        label: title,
                        center: CGPoint(x: rect.midX, y: rect.midY),
                        element: el
                    ))
                }
                return
            }
            if let children = attr(el, kAXChildrenAttribute as String) as? [AXUIElement] {
                for c in children {
                    walk(c, depth: depth + 1, inMenu: isMenuContainer)
                }
            }
        }

        if let windows = attr(appAX, kAXWindowsAttribute as String) as? [AXUIElement] {
            for win in windows {
                walk(win, depth: 0, inMenu: false)
            }
        }
        if let children = attr(appAX, kAXChildrenAttribute as String) as? [AXUIElement] {
            for child in children {
                let role = (attr(child, kAXRoleAttribute as String) as? String) ?? ""
                if role == (kAXMenuRole as String) || role == "AXMenu" || role == "AXWindow" {
                    walk(child, depth: 0, inMenu: role == (kAXMenuRole as String))
                }
            }
        }
        return out
    }

    private nonisolated static func recognizeMenuCandidates(
        in image: CGImage,
        screenFrame: CGRect
    ) -> [RichMediaMenuPolicy.MenuCandidate] {
        var resultsOut: [RichMediaMenuPolicy.MenuCandidate] = []
        let req = VNRecognizeTextRequest { r, _ in
            guard let obs = r.results as? [VNRecognizedTextObservation] else { return }
            for o in obs {
                guard let top = o.topCandidates(1).first, top.confidence >= 0.45 else { continue }
                let text = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, text.count <= 40 else { continue }
                let bb = o.boundingBox
                // Convert Vision bottom-left [0..1] bbox to Quartz top-left global screen point.
                let cx = screenFrame.minX + bb.midX * screenFrame.width
                let cy = screenFrame.minY + (1.0 - bb.midY) * screenFrame.height
                resultsOut.append(RichMediaMenuPolicy.MenuCandidate(label: text, screenPoint: CGPoint(x: cx, y: cy)))
            }
        }
        req.recognitionLevel = .accurate
        req.recognitionLanguages = ["zh-Hans", "en-US"]
        req.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([req])
        return resultsOut
    }

    private static func currentWindowIDs(for ownerPID: pid_t) -> Set<CGWindowID> {
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        var ids = Set<CGWindowID>()
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == ownerPID,
                  let wid = w[kCGWindowNumber as String] as? CGWindowID else { continue }
            ids.insert(wid)
        }
        return ids
    }

    private static func windowFrameIfOnScreen(windowID: CGWindowID, ownerPID: pid_t) -> CGRect? {
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == ownerPID,
                  (w[kCGWindowNumber as String] as? CGWindowID) == windowID,
                  let dict = w[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict) else { continue }
            return rect
        }
        return nil
    }

    private static func newPopupWindows(
        for ownerPID: pid_t,
        excluding preIDs: Set<CGWindowID>,
        near clickPoint: CGPoint
    ) -> [(id: CGWindowID, frame: CGRect)] {
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        var found: [(id: CGWindowID, frame: CGRect, dist: CGFloat)] = []
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == ownerPID,
                  let wid = w[kCGWindowNumber as String] as? CGWindowID,
                  !preIDs.contains(wid),
                  let dict = w[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict),
                  rect.width >= 60 && rect.width <= 440,
                  rect.height >= 36 && rect.height <= 680 else { continue }
            let d = Self.distance(from: clickPoint, to: rect)
            guard d <= Self.maxPopupDistancePt else { continue }
            found.append((wid, rect, d))
        }
        found.sort { $0.dist < $1.dist }
        return found.map { ($0.id, $0.frame) }
    }

    // MARK: - Tagged Synthetic CGEvent Helpers

    private static func postSyntheticMove(to point: CGPoint) {
        if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            move.setIntegerValueField(.eventSourceUserData, value: AutoScroller.syntheticEventTag)
            move.post(tap: .cghidEventTap)
        }
    }

    private static func postSyntheticClick(at point: CGPoint, button: CGMouseButton) {
        let downType: CGEventType = (button == .right) ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = (button == .right) ? .rightMouseUp : .leftMouseUp
        if let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: point, mouseButton: button) {
            down.setIntegerValueField(.eventSourceUserData, value: AutoScroller.syntheticEventTag)
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: point, mouseButton: button) {
            up.setIntegerValueField(.eventSourceUserData, value: AutoScroller.syntheticEventTag)
            up.post(tap: .cghidEventTap)
        }
    }

    private static func postSyntheticEscape() {
        if let down = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true) {
            down.setIntegerValueField(.eventSourceUserData, value: AutoScroller.syntheticEventTag)
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: false) {
            up.setIntegerValueField(.eventSourceUserData, value: AutoScroller.syntheticEventTag)
            up.post(tap: .cghidEventTap)
        }
    }
}
