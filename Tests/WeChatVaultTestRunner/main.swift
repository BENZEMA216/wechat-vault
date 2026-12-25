import CoreGraphics
import Darwin
import Foundation
import WeChatCaptureEngine
import WeChatForAgentCore
import WeChatVaultCore

/// Zero-dependency strict-concurrency test harness runnable on bare macOS CommandLineTools (`swift run wechat-vault-tests`).
@main
struct WeChatVaultTestRunner {
    private struct AssertionFailure: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    private static func expect(_ condition: Bool, _ message: String, file: String = #fileID, line: Int = #line) throws {
        guard condition else {
            throw AssertionFailure(message: "\(file):\(line) — \(message)")
        }
    }

    private static func expectUnwrap<T>(_ value: T?, _ message: String, file: String = #fileID, line: Int = #line) throws -> T {
        guard let value else {
            throw AssertionFailure(message: "\(file):\(line) — \(message)")
        }
        return value
    }

    private static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WeChatVaultTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func main() async {
        let tests: [(String, () async throws -> Void)] = [
            ("1. SidebarSessionClassifier (DM/Group/FileTransfer/System/Exclusions)", testSidebarClassifier),
            ("2. IncrementalOverlapDetector (Strong overlap, short-reply guard, gap guard, tiny chats)", testIncrementalOverlapDetector),
            ("3. JSONLExporter (0600 round-trip, attachment SHA-256, confinement, symlink rejection)", testJSONLExporterAndSymlinkSafety),
            ("4. Checkpoint, MANIFEST SHA-256 audit, tamper & symlink detection, safe permission tightening", testCheckpointManifestAndIntegrityAudit),
            ("5. VaultSettingsStore (0600 persistence, corrupt hash-dedup backup, symlink rejection, concurrency)", testSettingsStoreCorruptRecoveryAndConcurrency),
            ("6. RichMediaMenuPolicy (strict WeChat Vault Open-With target, never browsers)", testRichMediaOpenWithTargetForWeChatVault),
            ("7. WeChatSidebarRecognizer (Light/Dark geometry, scrollbar-insensitive hash, pure-emoji avatars)", testSidebarGeometryAndAvatarRowDetection),
            ("8. Redacted colliding-title isolation across Markdown + JSONL + MANIFEST", testRedactedMultiChatIsolation),
            ("9. Incremental merge preserves full JSONL history & redaction placeholder alignment", testIncrementalMergePreservesFullJSONL),
            ("10. Duplicate sessionKey in checkpoint never traps rebuildManifest", testDuplicateSessionKeyResilience),
            ("11. Symlink traversal defenses (tightenPermissions, deleteJSONLArchive, attachments, dangling links)", testSymlinkTraversalDefenses),
            ("12. Fail-closed corrupt settings sentinel & explicit save recovery", testFailClosedCorruptSettingsSentinel),
            ("13. Ellipsis filenames (.. / ...) and multi-level nested attachments audit & repair", testEllipsisFilenamesAndDeepNestedAttachments),
            ("14. RawMemoryBridge schema alignment (device_id, content_hash, recalled, reply_to_id)", testRawMemoryBridgeSchemaAlignment),
        ]

        var passed = 0
        var failed = 0
        for (name, body) in tests {
            do {
                try await body()
                passed += 1
                print("  PASS  \(name)")
            } catch {
                failed += 1
                fputs("  FAIL  \(name)\n        \(error)\n", stderr)
            }
        }
        print("\nWeChat Vault Test Summary: \(passed)/\(tests.count) passed, \(failed) failed.")
        if failed > 0 {
            exit(1)
        }
    }

    // MARK: - Tests

    private static func testSidebarClassifier() async throws {
        try expect(SidebarSessionClassifier.classify(rawTitle: "产品研发群 (18)") == .chat, "group chat -> .chat")
        try expect(SidebarSessionClassifier.classify(rawTitle: "张三") == .chat, "DM -> .chat")
        try expect(SidebarSessionClassifier.classify(rawTitle: "") == .chat, "pure-emoji empty OCR -> .chat")
        try expect(SidebarSessionClassifier.classify(rawTitle: "文件传输助手") == .fileTransfer, "File Transfer CN")
        try expect(SidebarSessionClassifier.classify(rawTitle: "File Transfer") == .fileTransfer, "File Transfer EN")
        for sys in ["微信支付", "WeChat Pay", "服务通知", "订阅号消息", "微信运动", "腾讯新闻", "微信团队", "折叠的群聊", "折叠置顶聊天"] {
            try expect(SidebarSessionClassifier.classify(rawTitle: sys) == .systemAccount, "system row \(sys)")
        }

        var settings = VaultSettings()
        try expect(settings.enablePlanBEnrichment == true, "Plan B default ON")
        try expect(settings.skipSystemAccounts == true, "skipSystemAccounts default ON")
        try expect(settings.includeFileTransferHelper == true, "includeFileTransferHelper default ON")

        try expect(SidebarSessionClassifier.shouldExport(title: "张三", settings: settings) == true, "DM allowed")
        try expect(SidebarSessionClassifier.shouldExport(title: "文件传输助手", settings: settings) == true, "File Transfer allowed")
        try expect(SidebarSessionClassifier.shouldExport(title: "微信支付", settings: settings) == false, "system skipped")

        settings.skipSystemAccounts = false
        try expect(SidebarSessionClassifier.shouldExport(title: "微信支付", settings: settings) == true, "system included when toggle off")

        settings.includeFileTransferHelper = false
        try expect(SidebarSessionClassifier.shouldExport(title: "文件传输助手", settings: settings) == false, "File Transfer skipped when toggle off")

        settings.excludedTitles = ["私密好友"]
        try expect(SidebarSessionClassifier.shouldExport(title: "私密好友", settings: settings) == false, "excluded title blocked")

        let secretKey = MarkdownExporter.computeSessionKey(forRawTitle: "机密项目群")
        settings.excludedSessionKeys = [secretKey]
        try expect(SidebarSessionClassifier.shouldExport(title: "机密项目群", settings: settings) == false, "excluded raw title by sessionKey")
        try expect(SidebarSessionClassifier.shouldExport(title: "[EMAIL_1]", sessionKey: secretKey, settings: settings) == false, "excluded redacted title by sessionKey")
    }

    private static func testIncrementalOverlapDetector() async throws {
        let archived: [ChatMessage] = [
            ChatMessage(sender: "我", side: .selfUser, text: "早上好，方案已经同步给研发了", timeLabel: "2026-12-20 09:00"),
            ChatMessage(sender: "小王", side: .peer, text: "收到，下午两点准时评审接口文档", timeLabel: "2026-12-20 09:05"),
            ChatMessage(sender: "我", side: .selfUser, text: "好的，会议室定在三楼大会议室", timeLabel: "2026-12-20 09:06"),
            ChatMessage(sender: "小王", side: .peer, text: "明白，我提前十分钟把演示环境准备好", timeLabel: "2026-12-20 09:10"),
        ]

        let freshBridged: [ChatMessage] = [
            archived[1],
            archived[2],
            archived[3],
            ChatMessage(sender: "我", side: .selfUser, text: "评审结论我已整理到文档里了", timeLabel: "2026-12-21 15:00"),
        ]

        let notTop = IncrementalOverlapDetector.evaluate(
            freshMessages: freshBridged,
            archivedMessages: archived,
            previouslyReachedTop: false
        )
        try expect(!notTop.shouldStopEarly, "must not early-stop if not previously reached top")

        let bridged = IncrementalOverlapDetector.evaluate(
            freshMessages: freshBridged,
            archivedMessages: archived,
            previouslyReachedTop: true
        )
        try expect(bridged.shouldStopEarly && bridged.matchedCount >= 3, "3-msg strong overlap stops early")

        // Short repeated replies MUST NOT false-trigger early stop
        let shortArchived = [
            ChatMessage(sender: "小王", side: .peer, text: "好"),
            ChatMessage(sender: "小王", side: .peer, text: "嗯"),
            ChatMessage(sender: "小王", side: .peer, text: "ok"),
            ChatMessage(sender: "小王", side: .peer, text: "收到"),
        ]
        let shortFresh = Array(shortArchived.prefix(3))
        let shortEval = IncrementalOverlapDetector.evaluate(
            freshMessages: shortFresh,
            archivedMessages: shortArchived,
            previouslyReachedTop: true
        )
        try expect(!shortEval.shouldStopEarly, "short low-entropy tokens must not trigger early stop")

        // Gap marker after overlap blocks early stop
        let gapMsg = ChatMessage(sender: "系统", side: .system, text: "（断层）", isGapMarker: true)
        let gappedFresh = [
            archived[1], archived[2], archived[3],
            gapMsg,
            ChatMessage(sender: "我", side: .selfUser, text: "这是断层之后的新消息", timeLabel: "2026-12-22 10:00"),
        ]
        let gapEval = IncrementalOverlapDetector.evaluate(
            freshMessages: gappedFresh,
            archivedMessages: archived,
            previouslyReachedTop: true
        )
        try expect(!gapEval.shouldStopEarly, "unbridged gap after overlap must block early stop")

        // Tiny 2-message archive stops only when both match
        let tinyArch = Array(archived.prefix(2))
        let tinyPartial = IncrementalOverlapDetector.evaluate(
            freshMessages: [archived[1]],
            archivedMessages: tinyArch,
            previouslyReachedTop: true
        )
        try expect(!tinyPartial.shouldStopEarly, "tiny archive partial match must not stop")
        let tinyFull = IncrementalOverlapDetector.evaluate(
            freshMessages: [archived[0], archived[1], ChatMessage(sender: "我", side: .selfUser, text: "新增消息")],
            archivedMessages: tinyArch,
            previouslyReachedTop: true
        )
        try expect(tinyFull.shouldStopEarly, "tiny archive full match stops early")

        // Timestamp mismatch (>2 min apart) must not match
        let wrongTimeFresh = [
            ChatMessage(sender: "小王", side: .peer, text: "收到，下午两点准时评审接口文档", timeLabel: "2026-12-21 19:05"),
            ChatMessage(sender: "我", side: .selfUser, text: "好的，会议室定在三楼大会议室", timeLabel: "2026-12-21 19:06"),
            ChatMessage(sender: "小王", side: .peer, text: "明白，我提前十分钟把演示环境准备好", timeLabel: "2026-12-21 19:10"),
        ]
        let wrongTimeEval = IncrementalOverlapDetector.evaluate(
            freshMessages: wrongTimeFresh,
            archivedMessages: archived,
            previouslyReachedTop: true
        )
        try expect(!wrongTimeEval.shouldStopEarly, "timestamp mismatch must block early stop")
    }

    private static func testJSONLExporterAndSymlinkSafety() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let imgBytes = Data("synthetic-png-bytes-12345".utf8)
        guard let savedImg = MediaAttachmentStore.savePrivateImage(
            data: imgBytes,
            prefix: "orig",
            fileExtension: "png",
            rootDir: tmp
        ) else {
            throw AssertionFailure(message: "failed to save synthetic attachment")
        }
        let imgText = MediaAttachmentStore.formatImageBubbleText(fileURL: savedImg)

        let draft = ChatSessionDraft(
            title: "测试项目群",
            isGroup: true,
            source: .ocrAutoScroll,
            messages: [
                ChatMessage(sender: "Alice", side: .peer, text: "看下这个原型设计图", timeLabel: "2026-12-22 10:00"),
                ChatMessage(sender: "我", side: .selfUser, text: imgText, timeLabel: "2026-12-22 10:01"),
                ChatMessage(sender: "Alice", side: .peer, text: "[图片] @/etc/hosts", timeLabel: "2026-12-22 10:02"),
                ChatMessage(
                    sender: "Alice",
                    side: .peer,
                    text: "项目文档\nhttps://example.com/spec",
                    timeLabel: "2026-12-22 10:03",
                    sharedURL: "https://example.com/spec"
                ),
            ]
        )

        let mdExporter = MarkdownExporter()
        let mdResult = try mdExporter.export(draft: draft, to: tmp, redaction: .disabled, mergeExisting: false)
        let jsonlExporter = JSONLExporter()
        let outcome = try jsonlExporter.writeJSONL(for: mdResult, rootDir: tmp, reachedTop: true)

        try expect(outcome.relativePath.hasPrefix("jsonl/"), "relative path under jsonl/")
        try expect(outcome.messageCount == 4, "messageCount == 4")
        try expect(outcome.sha256.count == 64, "valid sha256")

        var st = stat()
        try expect(lstat(outcome.fileURL.path, &st) == 0 && (st.st_mode & 0o777) == 0o600, "jsonl mode 0600")

        let (meta, msgs) = try jsonlExporter.readJSONL(at: outcome.fileURL)
        try expect(meta.title == "测试项目群" && meta.reachedTop && meta.isGroup, "meta round-trip")
        try expect(msgs.count == 4, "4 message records")
        try expect(msgs[1].mediaSHA256 == JSONLExporter.sha256Hex(imgBytes), "confined attachment SHA-256 matches")
        try expect(msgs[1].mediaPath?.hasPrefix("attachments/") == true, "confined attachment relative path")
        try expect(msgs[2].mediaSHA256 == nil && msgs[2].mediaPath == nil, "out-of-vault path /etc/hosts must NEVER be hashed!")
        try expect(msgs[3].sharedURL == "https://example.com/spec", "sharedURL preserved")

        // Symlinked jsonl/ dir must be rejected fail-closed
        let evilRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: evilRoot) }
        let outside = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(
            at: evilRoot.appendingPathComponent("jsonl"),
            withDestinationURL: outside
        )
        var threwOnSymlink = false
        do {
            _ = try jsonlExporter.writeJSONL(for: mdResult, rootDir: evilRoot, reachedTop: true)
        } catch {
            threwOnSymlink = true
        }
        try expect(threwOnSymlink, "symlinked jsonl/ directory rejected")
    }

    private static func testCheckpointManifestAndIntegrityAudit() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let draft = ChatSessionDraft(
            title: "合规审计会话",
            isGroup: false,
            source: .ocrAutoScroll,
            messages: [
                ChatMessage(sender: "对方", side: .peer, text: "第一条历史记录", timeLabel: "2026-12-01 08:30"),
                ChatMessage(sender: "我", side: .selfUser, text: "第二条历史记录", timeLabel: "2026-12-22 18:00"),
            ]
        )
        let mdExporter = MarkdownExporter()
        let mdRes = try mdExporter.export(draft: draft, to: tmp, redaction: .disabled, mergeExisting: false)
        let store = VaultCheckpointStore()

        let sk = MarkdownExporter.computeSessionKey(forRawTitle: "合规审计会话")
        let cp = VaultCheckpoint(
            rootDirectoryPath: tmp.path,
            runState: .completed,
            sessions: [
                VaultSessionProgress(
                    sessionKey: sk,
                    title: "合规审计会话",
                    status: .completed,
                    reachedTop: true,
                    messageCount: 2
                )
            ]
        )
        try await store.saveCheckpoint(cp, in: tmp)
        let loadedCP = await store.loadCheckpoint(in: tmp)
        try expect(loadedCP?.sessions.count == 1 && loadedCP?.sessions.first?.reachedTop == true, "checkpoint round-trip")

        let manifest = try await store.backfillJSONLAndRebuildManifest(in: tmp, checkpoint: cp)
        try expect(manifest.totalSessions == 1 && manifest.reachedTopSessions == 1, "manifest totals")
        try expect(manifest.entries.first?.jsonlRelativePath != nil, "JSONL mirror generated")

        // Nested per-chat attachment subdirectory (WeChat for Agent Share Extension layout) must pass audit cleanly!
        let nestedAttDir = tmp.appendingPathComponent("attachments/share-sub", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedAttDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let nestedAttFile = nestedAttDir.appendingPathComponent("photo.jpg")
        try Data("jpg-bytes".utf8).write(to: nestedAttFile)
        _ = chmod(nestedAttFile.path, 0o600)

        _ = VaultIntegrityAuditor.tightenPermissions(in: tmp)
        let clean = VaultIntegrityAuditor.audit(rootDir: tmp)
        try expect(clean.isHealthy && clean.errorCount == 0 && clean.warningCount == 0 && clean.checkedAttachments == 1, "clean vault (incl. nested attachment subdir) passes audit with 0 errors & 0 warnings")

        // Loose permissions warning + repair
        _ = chmod(mdRes.summary.fileURL.path, 0o644)
        let loose = VaultIntegrityAuditor.audit(rootDir: tmp)
        try expect(loose.issues.contains { $0.code == "loose_permissions" }, "loose permission detected")
        try expect(VaultIntegrityAuditor.tightenPermissions(in: tmp) >= 1, "tightenPermissions fixes mode")

        // Symlink placed inside chats/ MUST trigger symlink_detected error AND not be chmod-followed!
        let outsideFile = tmp.appendingPathComponent("outside_target.txt")
        try Data("outside".utf8).write(to: outsideFile)
        _ = chmod(outsideFile.path, 0o644)
        let evilLink = tmp.appendingPathComponent("chats/evil.md")
        try FileManager.default.createSymbolicLink(at: evilLink, withDestinationURL: outsideFile)
        let linkReport = VaultIntegrityAuditor.audit(rootDir: tmp)
        try expect(!linkReport.isHealthy && linkReport.issues.contains { $0.code == "symlink_detected" }, "symlink detected as error")
        _ = VaultIntegrityAuditor.tightenPermissions(in: tmp)
        var outSt = stat()
        try expect(lstat(outsideFile.path, &outSt) == 0 && (outSt.st_mode & 0o777) == 0o644, "tightenPermissions never follows symlink!")
        try FileManager.default.removeItem(at: evilLink)

        // Tamper Markdown -> SHA-256 mismatch error
        let tampered = try Data(contentsOf: mdRes.summary.fileURL) + Data("\n<!-- tampered -->\n".utf8)
        try tampered.write(to: mdRes.summary.fileURL)
        let tamperReport = VaultIntegrityAuditor.audit(rootDir: tmp)
        try expect(!tamperReport.isHealthy && tamperReport.issues.contains { $0.code == "markdown_hash_mismatch" }, "Markdown tamper caught")
    }

    private static func testSettingsStoreCorruptRecoveryAndConcurrency() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fileURL = tmp.appendingPathComponent("settings.json")
        let store = VaultSettingsStore(fileURL: fileURL)

        var custom = VaultSettings()
        custom.enablePlanBEnrichment = true
        custom.maxPlanBActionsPerSession = 3000
        custom.excludedTitles = ["测试屏蔽"]
        try store.save(custom)

        var st = stat()
        try expect(lstat(fileURL.path, &st) == 0 && (st.st_mode & 0o777) == 0o600, "settings.json mode 0600")
        let reloaded = store.load()
        try expect(reloaded.maxPlanBActionsPerSession == 3000 && reloaded.excludedTitles == ["测试屏蔽"], "settings round-trip")

        // Corrupt JSON -> 1 deduplicated backup, fail-CLOSED defaults + sentinel
        try Data("{corrupt-json".utf8).write(to: fileURL)
        let r1 = store.load()
        let r2 = store.load()
        try expect(store.hasCorruptLockSentinel, "corrupt sentinel written")
        try expect(r1.redaction == .allEnabled && !r1.enablePlanBEnrichment && !r1.enablePlanAImageCrop, "fail-closed fallback enabled")
        try expect(r2.redaction == .allEnabled, "subsequent read stays fail-closed until explicit save")
        let backups = try FileManager.default.contentsOfDirectory(atPath: tmp.path)
            .filter { $0.hasPrefix("settings.json.corrupt-") }
        try expect(backups.count == 1, "exactly 1 content-hashed corrupt backup")

        // Explicit save clears corrupt sentinel
        try store.save(VaultSettings())
        try expect(!store.hasCorruptLockSentinel, "explicit save clears corrupt sentinel")

        // Concurrent read/write stress under O_EXLOCK
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<12 {
                group.addTask {
                    var s = VaultSettings()
                    s.maxPlanBActionsPerSession = 1000 + i
                    try store.save(s)
                    _ = store.load()
                }
            }
            try await group.waitForAll()
        }
        let finalLoaded = store.load()
        try expect(finalLoaded.maxPlanBActionsPerSession >= 1000, "concurrent O_EXLOCK saves valid JSON")
    }

    private static func testRichMediaOpenWithTargetForWeChatVault() async throws {
        let submenu: [RichMediaMenuPolicy.MenuCandidate] = [
            .init(label: "Safari（默认）", screenPoint: CGPoint(x: 100, y: 100)),
            .init(label: "Google Chrome.app", screenPoint: CGPoint(x: 100, y: 124)),
            .init(label: "WeChat for Agent (0.6.2)", screenPoint: CGPoint(x: 100, y: 148)),
            .init(label: "WeChat Vault (0.1.0)", screenPoint: CGPoint(x: 100, y: 172)),
        ]
        let chosen = RichMediaMenuPolicy.selectOpenWithAppTarget(
            candidates: submenu,
            targetNormalizedName: "wechatvault"
        )
        try expect(chosen?.label == "WeChat Vault (0.1.0)", "selects WeChat Vault strictly")

        let onlyBrowsers: [RichMediaMenuPolicy.MenuCandidate] = [
            .init(label: "Safari", screenPoint: CGPoint(x: 100, y: 100)),
            .init(label: "ego lite.app", screenPoint: CGPoint(x: 100, y: 124)),
        ]
        let none = RichMediaMenuPolicy.selectOpenWithAppTarget(
            candidates: onlyBrowsers,
            targetNormalizedName: "wechatvault"
        )
        try expect(none == nil, "never selects external browsers")
    }

    private static func testSidebarGeometryAndAvatarRowDetection() async throws {
        func makeSyntheticWindow(darkMode: Bool, drawScrollbar: Bool) throws -> CGImage {
            let width = 1000
            let height = 700
            let cs = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                throw AssertionFailure(message: "failed to allocate CGContext")
            }
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: 1, y: -1)

            let canvas: CGFloat = darkMode ? 0.10 : 0.98
            let sidebar: CGFloat = darkMode ? 0.15 : 0.96
            let rail: CGFloat = darkMode ? 0.08 : 0.18
            let divider: CGFloat = darkMode ? 0.25 : 0.85

            ctx.setFillColor(red: canvas, green: canvas, blue: canvas, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

            ctx.setFillColor(red: sidebar, green: sidebar, blue: sidebar, alpha: 1.0)
            ctx.fill(CGRect(x: 60, y: 0, width: 220, height: height))

            ctx.setFillColor(red: rail, green: rail, blue: rail, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: 60, height: height))

            ctx.setFillColor(red: divider, green: divider, blue: divider, alpha: 1.0)
            ctx.fill(CGRect(x: 280, y: 0, width: 2, height: height))

            let avatarColors: [(CGFloat, CGFloat, CGFloat)] = [
                (0.20, 0.55, 0.90),
                (0.85, 0.35, 0.25),
                (0.20, 0.72, 0.42),
                (0.75, 0.45, 0.85),
            ]
            for (i, c) in avatarColors.enumerated() {
                let y = 74 + i * 68
                ctx.setFillColor(red: c.0, green: c.1, blue: c.2, alpha: 1.0)
                ctx.fill(CGRect(x: 74, y: y, width: 40, height: 40))
                ctx.setFillColor(red: 0.98, green: 0.98, blue: 0.98, alpha: 1.0)
                ctx.fill(CGRect(x: 78 + (i * 5), y: y + 8, width: 14, height: 22))
            }

            if drawScrollbar {
                // Overlay scrollbar inside rightmost 8px of sidebar (x=271..278)
                ctx.setFillColor(red: 0.55, green: 0.55, blue: 0.55, alpha: 1.0)
                ctx.fill(CGRect(x: 271, y: 80, width: 7, height: 220))
            }
            guard let img = ctx.makeImage() else {
                throw AssertionFailure(message: "makeImage failed")
            }
            return img
        }

        let sideRec = WeChatSidebarRecognizer()
        for dark in [false, true] {
            let imgNoBar = try makeSyntheticWindow(darkMode: dark, drawScrollbar: false)
            let imgWithBar = try makeSyntheticWindow(darkMode: dark, drawScrollbar: true)

            let snap1 = try sideRec.recognizeSidebar(
                cgImage: imgNoBar,
                paneLeft: 0.28,
                headerBottom: 0.08,
                windowFrameWidth: 1000,
                windowFrameHeight: 700
            )
            let snap2 = try sideRec.recognizeSidebar(
                cgImage: imgWithBar,
                paneLeft: 0.28,
                headerBottom: 0.08,
                windowFrameWidth: 1000,
                windowFrameHeight: 700
            )

            try expect(snap1.geometry.hasSidebar, "hasSidebar (dark=\(dark))")
            try expect(snap1.geometry.sidebarLeft >= 0.05 && snap1.geometry.sidebarLeft <= 0.08, "sidebarLeft accurate (dark=\(dark))")
            try expect(snap1.rows.count == 4, "all 4 pure-emoji avatar rows detected (dark=\(dark), got \(snap1.rows.count))")
            try expect(snap1.sidebarHash == snap2.sidebarHash && !snap1.sidebarHash.isEmpty, "sidebarHash ignores right scrollbar shimmer (dark=\(dark))")
            let uniqueKeys = Set(snap1.rows.map(\.sessionKey))
            try expect(uniqueKeys.count == 4, "4 distinct avatar sessionKeys (dark=\(dark))")
        }

        let popoutImg = try makeSyntheticWindow(darkMode: false, drawScrollbar: false)
        let noSide = sideRec.detectSidebarGeometry(
            cgImage: popoutImg,
            paneLeft: 0.02,
            headerBottom: 0.08,
            windowFrameWidth: 600,
            windowFrameHeight: 700
        )
        try expect(!noSide.hasSidebar, "popout chat without sidebar returns hasSidebar=false")
    }

    private static func testRedactedMultiChatIsolation() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mdExporter = MarkdownExporter()
        let jsonlExporter = JSONLExporter()
        let store = VaultCheckpointStore()

        let d1 = ChatSessionDraft(
            title: "alice@example.com",
            isGroup: false,
            source: .ocrAutoScroll,
            messages: [ChatMessage(sender: "alice@example.com", side: .peer, text: "来自 Alice 的消息", timeLabel: "2026-12-22 09:00")]
        )
        let d2 = ChatSessionDraft(
            title: "bob@example.com",
            isGroup: false,
            source: .ocrAutoScroll,
            messages: [ChatMessage(sender: "bob@example.com", side: .peer, text: "来自 Bob 的消息", timeLabel: "2026-12-22 10:00")]
        )

        let r1 = try mdExporter.export(draft: d1, to: tmp, redaction: .allEnabled, mergeExisting: false)
        let r2 = try mdExporter.export(draft: d2, to: tmp, redaction: .allEnabled, mergeExisting: false)
        try expect(r1.summary.fileURL != r2.summary.fileURL, "colliding redacted titles stay separate files")
        try expect(r1.summary.sessionKey != r2.summary.sessionKey, "distinct opaque sessionKeys")

        let j1 = try jsonlExporter.writeJSONL(for: r1, rootDir: tmp, reachedTop: true)
        let j2 = try jsonlExporter.writeJSONL(for: r2, rootDir: tmp, reachedTop: true)
        try expect(j1.fileURL != j2.fileURL, "distinct JSONL files for colliding redacted titles")

        let manifest = try await store.rebuildManifest(in: tmp)
        try expect(manifest.totalSessions == 2 && manifest.totalMessages == 2, "manifest tracks both isolated sessions")
        _ = VaultIntegrityAuditor.tightenPermissions(in: tmp)
        let report = VaultIntegrityAuditor.audit(rootDir: tmp)
        try expect(report.isHealthy && report.checkedMarkdownFiles == 2 && report.checkedJSONLFiles == 2, "audit healthy for isolated redacted chats")
    }

    private static func testIncrementalMergePreservesFullJSONL() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mdExporter = MarkdownExporter()
        let jsonlExporter = JSONLExporter()

        let initialDraft = ChatSessionDraft(
            title: "长期项目群",
            isGroup: true,
            source: .ocrAutoScroll,
            messages: [
                ChatMessage(sender: "Alice", side: .peer, text: "联系手机号 13800138000", timeLabel: "2026-12-01 09:00"),
                ChatMessage(sender: "Bob", side: .peer, text: "历史消息二：已确认方案", timeLabel: "2026-12-01 09:05"),
                ChatMessage(sender: "我", side: .selfUser, text: "历史消息三：开始开发", timeLabel: "2026-12-01 09:10"),
                ChatMessage(sender: "Alice", side: .peer, text: "历史消息四：联调完成", timeLabel: "2026-12-01 09:15"),
            ]
        )
        let r1 = try mdExporter.export(draft: initialDraft, to: tmp, redaction: .allEnabled, mergeExisting: true)
        let j1 = try jsonlExporter.writeJSONL(for: r1, rootDir: tmp, reachedTop: true)
        try expect(j1.messageCount == 4, "initial JSONL has 4 messages")

        // Incremental export with ONLY 2 newer messages (overlapping the last 1)
        let incrementalDraft = ChatSessionDraft(
            title: "长期项目群",
            isGroup: true,
            source: .ocrAutoScroll,
            messages: [
                ChatMessage(sender: "Alice", side: .peer, text: "历史消息四：联调完成", timeLabel: "2026-12-01 09:15"),
                ChatMessage(sender: "Bob", side: .peer, text: "增量消息五：联系 13900139000", timeLabel: "2026-12-22 15:00"),
            ]
        )
        let r2 = try mdExporter.export(draft: incrementalDraft, to: tmp, redaction: .allEnabled, mergeExisting: true)
        let j2 = try jsonlExporter.writeJSONL(for: r2, rootDir: tmp, reachedTop: true)
        let (meta, msgs) = try jsonlExporter.readJSONL(at: j2.fileURL)

        try expect(r2.summary.messageCount == 5, "Markdown has all 5 messages")
        try expect(j2.messageCount == 5 && meta.messageCount == 5 && msgs.count == 5, "JSONL preserves ALL 5 merged messages (zero truncation!)")
        try expect(msgs[0].text.contains("[PHONE_1]") && msgs[4].text.contains("[PHONE_2]"), "redacted placeholders align across merged JSONL")
    }

    private static func testDuplicateSessionKeyResilience() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mdExporter = MarkdownExporter()
        let draft = ChatSessionDraft(
            title: "重复键测试",
            isGroup: false,
            source: .ocrAutoScroll,
            messages: [ChatMessage(sender: "对方", side: .peer, text: "测试内容", timeLabel: "2026-12-22 11:00")]
        )
        _ = try mdExporter.export(draft: draft, to: tmp, redaction: .disabled, mergeExisting: false)
        let sk = MarkdownExporter.computeSessionKey(forRawTitle: "重复键测试")
        let older = VaultSessionProgress(
            sessionKey: sk,
            title: "重复键测试",
            status: .pending,
            reachedTop: false,
            updatedAt: Date(timeIntervalSince1970: 1000)
        )
        let newer = VaultSessionProgress(
            sessionKey: sk,
            title: "重复键测试",
            status: .completed,
            reachedTop: true,
            updatedAt: Date(timeIntervalSince1970: 2000)
        )
        let dupCP = VaultCheckpoint(rootDirectoryPath: tmp.path, sessions: [older, newer])
        let store = VaultCheckpointStore()
        let manifest = try await store.backfillJSONLAndRebuildManifest(in: tmp, checkpoint: dupCP)
        try expect(manifest.totalSessions == 1 && manifest.entries.first?.reachedTop == true, "duplicate keys safely resolved to newest without crash")
    }

    private static func testSymlinkTraversalDefenses() async throws {
        let tmp = try makeTempDir()
        let externalDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: tmp)
            try? FileManager.default.removeItem(at: externalDir)
        }

        let extFile = externalDir.appendingPathComponent("secret.jsonl")
        try Data("do-not-touch".utf8).write(to: extFile)
        _ = chmod(extFile.path, 0o644)

        // 1. Symlinked chats/ -> tightenPermissions MUST NOT enter or chmod externalDir/secret.jsonl!
        let symlinkedChats = tmp.appendingPathComponent("chats")
        try FileManager.default.createSymbolicLink(at: symlinkedChats, withDestinationURL: externalDir)
        _ = VaultIntegrityAuditor.tightenPermissions(in: tmp)
        var st = stat()
        try expect(lstat(extFile.path, &st) == 0 && (st.st_mode & 0o777) == 0o644, "tightenPermissions never enters symlinked subdir")
        let audit1 = VaultIntegrityAuditor.audit(rootDir: tmp)
        try expect(!audit1.isHealthy && audit1.issues.contains { $0.code == "symlink_detected" }, "audit flags symlinked chats/")
        try FileManager.default.removeItem(at: symlinkedChats)

        // 2. Symlinked jsonl/ -> deleteJSONLArchive MUST throw and never delete externalDir/secret.jsonl!
        let symlinkedJSONL = tmp.appendingPathComponent("jsonl")
        try FileManager.default.createSymbolicLink(at: symlinkedJSONL, withDestinationURL: externalDir)
        var deleteThrew = false
        do {
            try JSONLExporter.deleteJSONLArchive(
                fileURL: symlinkedJSONL.appendingPathComponent("secret.jsonl"),
                in: tmp,
                moveToTrash: false
            )
        } catch {
            deleteThrew = true
        }
        try expect(deleteThrew && FileManager.default.fileExists(atPath: extFile.path), "deleteJSONLArchive blocks symlinked jsonl/")
        try FileManager.default.removeItem(at: symlinkedJSONL)

        // 3. Symlinked attachments/ -> MediaAttachmentStore MUST refuse write AND JSONLExporter MUST NOT hash external file!
        let symlinkedAtt = tmp.appendingPathComponent("attachments")
        try FileManager.default.createSymbolicLink(at: symlinkedAtt, withDestinationURL: externalDir)
        let saved = MediaAttachmentStore.savePrivateImage(data: Data("img".utf8), rootDir: tmp)
        try expect(saved == nil, "MediaAttachmentStore rejects symlinked attachments/")
        try FileManager.default.removeItem(at: symlinkedAtt)

        // 4. Dangling symlink at INDEX.md -> audit MUST catch symlink_detected!
        let dangling = tmp.appendingPathComponent("INDEX.md")
        try FileManager.default.createSymbolicLink(atPath: dangling.path, withDestinationPath: "/nonexistent/dangling/target")
        let audit2 = VaultIntegrityAuditor.audit(rootDir: tmp)
        try expect(!audit2.isHealthy && audit2.issues.contains { $0.code == "symlink_detected" && $0.relativePath == "INDEX.md" }, "audit catches dangling symlink at INDEX.md")
    }

    private static func testFailClosedCorruptSettingsSentinel() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fileURL = tmp.appendingPathComponent("settings.json")
        let store = VaultSettingsStore(fileURL: fileURL)

        // Symlinked settings.json -> returns fail-closed without mutating target
        let target = tmp.appendingPathComponent("outside.json")
        try Data("original".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: fileURL, withDestinationURL: target)
        let loaded = store.load()
        try expect(loaded.redaction == .allEnabled && !loaded.enablePlanBEnrichment, "symlinked settings fails closed")
        var saveThrew = false
        do {
            try store.save(VaultSettings())
        } catch {
            saveThrew = true
        }
        try expect(saveThrew && (try String(contentsOf: target)) == "original", "save refuses symlinked settings.json")
    }

    private static func testEllipsisFilenamesAndDeepNestedAttachments() async throws {
        let tmp = try makeTempDir()
        let externalDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: tmp)
            try? FileManager.default.removeItem(at: externalDir)
        }

        // 1. Chat title containing "..." (ellipsis) must export to MD + JSONL + MANIFEST and pass audit cleanly!
        let mdExporter = MarkdownExporter()
        let ellipsisTitle = "项目讨论...方案v2.0"
        let draft = ChatSessionDraft(
            title: ellipsisTitle,
            isGroup: true,
            source: .ocrAutoScroll,
            messages: [
                ChatMessage(sender: "Alice", side: .peer, text: "这是一条包含省略号标题的测试消息", timeLabel: "2026-12-22 19:10"),
            ]
        )
        let mdRes = try mdExporter.export(draft: draft, to: tmp, redaction: .disabled, mergeExisting: false)
        try expect(mdRes.summary.fileURL.lastPathComponent.contains("..."), "slug preserves interior ellipsis")

        // 2. Multi-level nested attachments: attachments/<chatSlug>/<batchUUID>/<image.jpg> (Share Extension layout)
        let deepDir = tmp
            .appendingPathComponent("attachments", isDirectory: true)
            .appendingPathComponent("sample_chat", isDirectory: true)
            .appendingPathComponent("11111111-2222-3333-4444-555555555555", isDirectory: true)
        try FileManager.default.createDirectory(at: deepDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let deepImg1 = deepDir.appendingPathComponent("photo_1.jpg")
        let deepImg2 = deepDir.appendingPathComponent("photo_2.jpg")
        try Data("img-1".utf8).write(to: deepImg1)
        try Data("img-2".utf8).write(to: deepImg2)
        _ = chmod(deepImg1.path, 0o644)
        _ = chmod(deepImg2.path, 0o644)

        // Loose permissions on nested directory & files must be detected before tighten, then repaired cleanly.
        let beforeRepair = VaultIntegrityAuditor.audit(rootDir: tmp)
        try expect(beforeRepair.errorCount == 0, "multi-level nested attachment dirs must NOT be flagged as errors (got \(beforeRepair.issues))")
        try expect(beforeRepair.checkedAttachments == 2, "counts all deeply nested attachment files (got \(beforeRepair.checkedAttachments))")
        try expect(beforeRepair.issues.contains { $0.code == "loose_permissions" && $0.relativePath.contains("photo_1.jpg") }, "detects loose perms on depth-3 attachment file")

        let fixedCount = VaultIntegrityAuditor.tightenPermissions(in: tmp)
        try expect(fixedCount >= 3, "tightenPermissions fixes nested dir + files (fixed=\(fixedCount))")

        let store = VaultCheckpointStore()
        let manifest = try await store.backfillJSONLAndRebuildManifest(in: tmp)
        try expect(manifest.totalSessions == 1, "manifest rebuilt with ellipsis chat")
        try expect(manifest.entries.first?.jsonlRelativePath?.contains("...") == true, "JSONL mirror created for ellipsis stem")

        let cleanReport = VaultIntegrityAuditor.audit(rootDir: tmp)
        try expect(
            cleanReport.isHealthy && cleanReport.errorCount == 0 && cleanReport.warningCount == 0
                && cleanReport.checkedMarkdownFiles == 1 && cleanReport.checkedJSONLFiles == 1 && cleanReport.checkedAttachments == 2,
            "clean vault with ellipsis filename + 2-level nested attachments passes with 0 errors & 0 warnings (issues=\(cleanReport.issues))"
        )

        // 2b. When WeChat for Agent updates a .md file in place, backfill refreshes the stale .jsonl mirror too!
        let updatedDraft = ChatSessionDraft(
            title: ellipsisTitle,
            isGroup: true,
            source: .ambientOCR,
            messages: [
                ChatMessage(sender: "Alice", side: .peer, text: "这是一条包含省略号标题的测试消息", timeLabel: "2026-12-22 19:10"),
                ChatMessage(sender: "Bob", side: .peer, text: "外部追加的新消息", timeLabel: "2026-12-22 19:15"),
            ]
        )
        _ = try mdExporter.export(draft: updatedDraft, to: tmp, redaction: .disabled, mergeExisting: true)
        let futureDate = Date().addingTimeInterval(5)
        try FileManager.default.setAttributes([.modificationDate: futureDate], ofItemAtPath: mdRes.summary.fileURL.path)
        let refreshedManifest = try await store.backfillJSONLAndRebuildManifest(in: tmp)
        try expect(refreshedManifest.entries.first?.messageCount == 2, "manifest reflects updated MD messageCount")
        let refreshedJSONLURL = tmp.appendingPathComponent(try expectUnwrap(refreshedManifest.entries.first?.jsonlRelativePath, "jsonl path present"))
        let (_, refreshedMsgs) = try JSONLExporter().readJSONL(at: refreshedJSONLURL)
        try expect(refreshedMsgs.count == 2, "stale JSONL mirror refreshed when MD is newer (got \(refreshedMsgs.count))")

        // 3. True path traversal entries in MANIFEST.json MUST still be rejected with `path_escape`!
        let manifestURL = tmp.appendingPathComponent("vault/MANIFEST.json")
        let evilManifest = VaultManifest(
            rootDirectoryPath: tmp.path,
            entries: [
                VaultManifestEntry(
                    sessionKey: "evil1",
                    title: "escape",
                    isGroup: false,
                    messageCount: 1,
                    markdownRelativePath: "chats/../vault/checkpoint.json",
                    markdownSHA256: String(repeating: "0", count: 64),
                    jsonlRelativePath: "jsonl/..",
                    jsonlSHA256: String(repeating: "0", count: 64)
                ),
            ]
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(evilManifest).write(to: manifestURL)
        _ = chmod(manifestURL.path, 0o600)
        let escapeReport = VaultIntegrityAuditor.audit(rootDir: tmp)
        try expect(!escapeReport.isHealthy && escapeReport.issues.contains { $0.code == "path_escape" }, "true path traversal in MANIFEST still blocked")

        // 4. Symlink placed deep inside attachments/<chat>/<batch>/ MUST be detected and NEVER followed by tightenPermissions!
        let extFile = externalDir.appendingPathComponent("secret.jpg")
        try Data("secret".utf8).write(to: extFile)
        _ = chmod(extFile.path, 0o644)
        let deepLink = deepDir.appendingPathComponent("evil_link.jpg")
        try FileManager.default.createSymbolicLink(at: deepLink, withDestinationURL: extFile)
        let deepDirLink = deepDir.appendingPathComponent("evil_subdir")
        try FileManager.default.createSymbolicLink(at: deepDirLink, withDestinationURL: externalDir)

        let linkReport = VaultIntegrityAuditor.audit(rootDir: tmp)
        try expect(linkReport.issues.contains { $0.code == "symlink_detected" && $0.relativePath.hasSuffix("evil_link.jpg") }, "detects depth-3 file symlink")
        try expect(linkReport.issues.contains { $0.code == "symlink_detected" && $0.relativePath.hasSuffix("evil_subdir") }, "detects depth-3 dir symlink")

        _ = VaultIntegrityAuditor.tightenPermissions(in: tmp)
        var extSt = stat()
        try expect(lstat(extFile.path, &extSt) == 0 && (extSt.st_mode & 0o777) == 0o644, "tightenPermissions never follows deep symlinks inside attachments/")
    }

    private static func testRawMemoryBridgeSchemaAlignment() async throws {
        try expect(
            RawMemoryBridge.defaultDeviceID(environment: ["CONTEXT_HUB_DEVICE_ID": "vault-mac"], hostName: "other.local") == "vault-mac",
            "defaultDeviceID honors CONTEXT_HUB_DEVICE_ID"
        )
        try expect(RawMemoryBridge.defaultDeviceID(environment: [:], hostName: "mbp.local") == "mbp", "short hostname fallback")
        try expect(RawMemoryBridge.defaultDeviceID(environment: [:], hostName: "") == "mac-local", "mac-local fallback")
        try expect(RawMemoryBridge.sanitizedReplyToID("srv_1001") == "srv_1001", "valid reply_to_id passes")
        try expect(RawMemoryBridge.sanitizedReplyToID("0") == nil && RawMemoryBridge.sanitizedReplyToID("bad/id") == nil, "invalid reply_to_id rejected")

        let draft = ChatSessionDraft(
            title: "项目同步群",
            isGroup: true,
            source: .fileImport,
            messages: [
                ChatMessage(id: "srv_1001", sender: "Alice", side: .peer, text: "请确认窗口", timestampMs: 1_791_111_111_000, quoteText: "无原生ID"),
                ChatMessage(id: "srv_1002", sender: "我", side: .selfUser, text: "确认发布", timestampMs: 1_791_111_112_000, sharedURL: "https://example.com/r", replyToId: "srv_1001"),
                ChatMessage(id: "srv_1003", sender: "Alice", side: .peer, text: "Alice 撤回了一条消息", timestampMs: 1_791_111_113_000, sharedURL: "https://example.com/hidden", replyToId: "srv_1001", recalled: true),
            ],
            exportedAt: Date(timeIntervalSince1970: 1_791_111_100)
        )
        let events = RawMemoryBridge.buildEvents(draft: draft, deviceID: "vault-bench")
        try expect(events.count == 3 && JSONSerialization.isValidJSONObject(["events": events]), "3 valid JSON events")

        let ctx0 = try expectUnwrap(events[0]["context"] as? [String: Any], "ctx0")
        let prov0 = try expectUnwrap(events[0]["provenance"] as? [String: Any], "prov0")
        try expect(events[0]["device_id"] as? String == "vault-bench", "device_id present")
        try expect((prov0["content_hash"] as? String)?.count == 16, "16-char content_hash")
        try expect(ctx0["recalled"] as? Bool == false && ctx0["reply_to_id"] == nil, "no fabricated reply_to_id")

        let ctx1 = try expectUnwrap(events[1]["context"] as? [String: Any], "ctx1")
        try expect(ctx1["reply_to_id"] as? String == "srv_1001" && ctx1["recalled"] as? Bool == false, "explicit reply_to_id emitted")

        let ctx2 = try expectUnwrap(events[2]["context"] as? [String: Any], "ctx2")
        let content2 = try expectUnwrap(events[2]["content"] as? [String: Any], "content2")
        let priv2 = try expectUnwrap(events[2]["privacy"] as? [String: Any], "priv2")
        try expect(ctx2["recalled"] as? Bool == true && ctx2["message_state"] as? String == "recalled" && ctx2["reply_to_id"] == nil, "recalled state enforced")
        try expect(content2["url"] == nil && priv2["tier"] as? String == "local_only" && priv2["locked"] as? Bool == true, "recalled privacy fail-closed")

        let legacyJSON = #"{"id":"msg_legacy","sender":"Alice","side":"peer","text":"hello","isGapMarker":false}"#
        let decoded = try JSONDecoder().decode(ChatMessage.self, from: Data(legacyJSON.utf8))
        try expect(decoded.replyToId == nil && decoded.recalled == false, "legacy Codable compatibility")
    }
}
