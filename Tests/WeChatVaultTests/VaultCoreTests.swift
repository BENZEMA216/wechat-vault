#if canImport(Testing)
import CoreGraphics
import Darwin
import Foundation
import Testing
import WeChatCaptureEngine
import WeChatForAgentCore
import WeChatVaultCore

@Suite("WeChatVaultCore & Compliance Suite")
struct VaultCoreTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WeChatVaultTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("SidebarSessionClassifier separates DMs, groups, File Transfer, system accounts, and exclusions")
    func testSidebarClassifier() {
        #expect(SidebarSessionClassifier.classify(rawTitle: "产品研发群 (18)") == .chat)
        #expect(SidebarSessionClassifier.classify(rawTitle: "张三") == .chat)
        #expect(SidebarSessionClassifier.classify(rawTitle: "") == .chat) // pure-emoji fallback stays exportable
        #expect(SidebarSessionClassifier.classify(rawTitle: "文件传输助手") == .fileTransfer)
        #expect(SidebarSessionClassifier.classify(rawTitle: "File Transfer") == .fileTransfer)
        #expect(SidebarSessionClassifier.classify(rawTitle: "微信支付") == .systemAccount)
        #expect(SidebarSessionClassifier.classify(rawTitle: "服务通知") == .systemAccount)
        #expect(SidebarSessionClassifier.classify(rawTitle: "订阅号消息") == .systemAccount)
        #expect(SidebarSessionClassifier.classify(rawTitle: "微信运动") == .systemAccount)
        #expect(SidebarSessionClassifier.classify(rawTitle: "折叠的群聊") == .systemAccount)

        var settings = VaultSettings()
        #expect(settings.enablePlanBEnrichment == true)
        #expect(settings.skipSystemAccounts == true)
        #expect(settings.includeFileTransferHelper == true)

        #expect(SidebarSessionClassifier.shouldExport(title: "张三", settings: settings) == true)
        #expect(SidebarSessionClassifier.shouldExport(title: "文件传输助手", settings: settings) == true)
        #expect(SidebarSessionClassifier.shouldExport(title: "微信支付", settings: settings) == false)

        settings.skipSystemAccounts = false
        #expect(SidebarSessionClassifier.shouldExport(title: "微信支付", settings: settings) == true)

        settings.includeFileTransferHelper = false
        #expect(SidebarSessionClassifier.shouldExport(title: "文件传输助手", settings: settings) == false)

        // Exclude by raw title AND opaque sessionKey
        settings.excludedTitles = ["私密好友"]
        #expect(SidebarSessionClassifier.shouldExport(title: "私密好友", settings: settings) == false)

        let secretKey = MarkdownExporter.computeSessionKey(forRawTitle: "机密项目群")
        settings.excludedSessionKeys = [secretKey]
        #expect(SidebarSessionClassifier.shouldExport(title: "机密项目群", settings: settings) == false)
        #expect(SidebarSessionClassifier.shouldExport(title: "[EMAIL_1]", sessionKey: secretKey, settings: settings) == false)
    }

    @Test("IncrementalOverlapDetector stops early only on verified contiguous strong overlap")
    func testIncrementalOverlapDetector() {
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

        // Must NOT stop early if chat never reached top before.
        let notTop = IncrementalOverlapDetector.evaluate(
            freshMessages: freshBridged,
            archivedMessages: archived,
            previouslyReachedTop: false
        )
        #expect(notTop.shouldStopEarly == false)

        // MUST stop early once 3 contiguous messages including strong anchors match.
        let bridged = IncrementalOverlapDetector.evaluate(
            freshMessages: freshBridged,
            archivedMessages: archived,
            previouslyReachedTop: true
        )
        #expect(bridged.shouldStopEarly == true)
        #expect(bridged.matchedCount >= 3)

        // Must NOT false-trigger on repeated short low-entropy replies ("好", "嗯", "ok").
        let shortArchived = [
            ChatMessage(sender: "小王", side: .peer, text: "好"),
            ChatMessage(sender: "小王", side: .peer, text: "嗯"),
            ChatMessage(sender: "小王", side: .peer, text: "ok"),
            ChatMessage(sender: "小王", side: .peer, text: "收到"),
        ]
        let shortFresh = [
            ChatMessage(sender: "小王", side: .peer, text: "好"),
            ChatMessage(sender: "小王", side: .peer, text: "嗯"),
            ChatMessage(sender: "小王", side: .peer, text: "ok"),
        ]
        let shortEval = IncrementalOverlapDetector.evaluate(
            freshMessages: shortFresh,
            archivedMessages: shortArchived,
            previouslyReachedTop: true
        )
        #expect(shortEval.shouldStopEarly == false)

        // Unbridged gap in freshMessages after the overlap must block early stop!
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
        #expect(gapEval.shouldStopEarly == false)
    }

    @Test("JSONLExporter writes 0600 round-trip archive with confined attachment SHA-256 and rejects symlinks")
    func testJSONLExporterAndSymlinkSafety() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Save a private attachment inside <tmp>/attachments/
        let imgBytes = Data("synthetic-png-bytes-12345".utf8)
        let savedImg = try #require(MediaAttachmentStore.savePrivateImage(
            data: imgBytes,
            prefix: "orig",
            fileExtension: "png",
            rootDir: tmp
        ))
        let imgText = MediaAttachmentStore.formatImageBubbleText(fileURL: savedImg)

        let draft = ChatSessionDraft(
            title: "测试项目群",
            isGroup: true,
            source: .ocrAutoScroll,
            messages: [
                ChatMessage(sender: "Alice", side: .peer, text: "看下这个原型设计图", timeLabel: "2026-12-22 10:00"),
                ChatMessage(sender: "我", side: .selfUser, text: imgText, timeLabel: "2026-12-22 10:01"),
                ChatMessage(
                    sender: "Alice",
                    side: .peer,
                    text: "项目文档\nhttps://example.com/spec",
                    timeLabel: "2026-12-22 10:02",
                    sharedURL: "https://example.com/spec"
                ),
            ]
        )

        let mdExporter = MarkdownExporter()
        let mdResult = try mdExporter.export(draft: draft, to: tmp, redaction: .disabled, mergeExisting: false)
        let jsonlExporter = JSONLExporter()
        let outcome = try jsonlExporter.writeJSONL(for: mdResult, rootDir: tmp, reachedTop: true)

        #expect(outcome.relativePath.hasPrefix("jsonl/"))
        #expect(outcome.messageCount == 3)
        #expect(outcome.sha256.count == 64)

        // Verify strict 0o600 permissions on JSONL file
        var st = stat()
        #expect(lstat(outcome.fileURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        // Round-trip read & verify attachment SHA-256 matches
        let (meta, msgs) = try jsonlExporter.readJSONL(at: outcome.fileURL)
        #expect(meta.title == "测试项目群")
        #expect(meta.reachedTop == true)
        #expect(meta.isGroup == true)
        #expect(msgs.count == 3)
        #expect(msgs[1].mediaSHA256 == JSONLExporter.sha256Hex(imgBytes))
        #expect(msgs[1].mediaPath?.hasPrefix("attachments/") == true)
        #expect(msgs[2].sharedURL == "https://example.com/spec")

        // Symlinked jsonl/ directory must be rejected fail-closed
        let evilRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: evilRoot) }
        let outside = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(
            at: evilRoot.appendingPathComponent("jsonl"),
            withDestinationURL: outside
        )
        #expect(throws: Error.self) {
            _ = try jsonlExporter.writeJSONL(for: mdResult, rootDir: evilRoot, reachedTop: true)
        }
    }

    @Test("VaultCheckpointStore, MANIFEST SHA-256 audit, tamper detection, and permission tightening")
    func testCheckpointManifestAndIntegrityAudit() async throws {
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

        // Save checkpoint and backfill JSONL + rebuild MANIFEST.json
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
        #expect(loadedCP?.sessions.count == 1)
        #expect(loadedCP?.sessions.first?.reachedTop == true)

        let manifest = try await store.backfillJSONLAndRebuildManifest(in: tmp, checkpoint: cp)
        #expect(manifest.totalSessions == 1)
        #expect(manifest.reachedTopSessions == 1)
        #expect(manifest.entries.first?.jsonlRelativePath != nil)

        // Tighten permissions -> audit MUST be 100% healthy with 0 errors and 0 warnings
        _ = VaultIntegrityAuditor.tightenPermissions(in: tmp)
        let cleanReport = VaultIntegrityAuditor.audit(rootDir: tmp)
        #expect(cleanReport.isHealthy == true)
        #expect(cleanReport.errorCount == 0)
        #expect(cleanReport.warningCount == 0)
        #expect(cleanReport.checkedMarkdownFiles == 1)
        #expect(cleanReport.checkedJSONLFiles == 1)

        // Loosen permissions -> warning flagged -> tighten fixes it cleanly
        _ = chmod(mdRes.summary.fileURL.path, 0o644)
        let looseReport = VaultIntegrityAuditor.audit(rootDir: tmp)
        #expect(looseReport.warningCount >= 1)
        #expect(looseReport.issues.contains { $0.code == "loose_permissions" })
        #expect(VaultIntegrityAuditor.tightenPermissions(in: tmp) >= 1)

        // Tamper Markdown bytes -> SHA-256 mismatch error MUST be caught!
        let tampered = try Data(contentsOf: mdRes.summary.fileURL) + Data("\n<!-- tampered -->\n".utf8)
        try tampered.write(to: mdRes.summary.fileURL)
        let tamperReport = VaultIntegrityAuditor.audit(rootDir: tmp)
        #expect(tamperReport.isHealthy == false)
        #expect(tamperReport.issues.contains { $0.code == "markdown_hash_mismatch" })
    }

    @Test("VaultSettingsStore persists safely and backs up corrupt JSON fail-closed")
    func testSettingsStoreCorruptRecovery() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fileURL = tmp.appendingPathComponent("settings.json")
        let store = VaultSettingsStore(fileURL: fileURL)

        var custom = VaultSettings()
        custom.enablePlanBEnrichment = true
        custom.maxPlanBActionsPerSession = 3000
        custom.excludedTitles = ["测试屏蔽"]
        try store.save(custom)

        let reloaded = store.load()
        #expect(reloaded.maxPlanBActionsPerSession == 3000)
        #expect(reloaded.excludedTitles == ["测试屏蔽"])

        // Corrupt the JSON file -> must back up as .corrupt-<hash> and return fail-closed defaults
        try Data("{corrupt-json".utf8).write(to: fileURL)
        let recovered = store.load()
        #expect(recovered.redaction == .allEnabled)
        #expect(recovered.enablePlanBEnrichment == false)
        #expect(recovered.excludedTitles.isEmpty)

        let backups = try FileManager.default.contentsOfDirectory(atPath: tmp.path)
            .filter { $0.hasPrefix("settings.json.corrupt-") }
        #expect(backups.count == 1)
    }

    @Test("RichMediaMenuPolicy strictly selects WeChat Vault in Open-With submenu and ignores browsers")
    func testRichMediaOpenWithTargetForWeChatVault() {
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
        #expect(chosen?.label == "WeChat Vault (0.1.0)")

        let onlyBrowsers: [RichMediaMenuPolicy.MenuCandidate] = [
            .init(label: "Safari", screenPoint: CGPoint(x: 100, y: 100)),
            .init(label: "ego lite.app", screenPoint: CGPoint(x: 100, y: 124)),
        ]
        let none = RichMediaMenuPolicy.selectOpenWithAppTarget(
            candidates: onlyBrowsers,
            targetNormalizedName: "wechatvault"
        )
        #expect(none == nil)
    }

    @Test("WeChatSidebarRecognizer detects sidebar geometry and avatar bands on synthetic WeChat 4.2.1 window")
    func testSidebarGeometryAndAvatarRowDetection() throws {
        // Build a synthetic 1000x700 Light-Mode WeChat window:
        // - [0..60] dark icon rail (#2E2E2E)
        // - [60..280] light sidebar (#F7F7F7) with search bar [0..56] and 4 colored 40x40 avatars spaced by 64pt
        // - [280..1000] chat canvas (#FAFAFA) separated by 1px vertical hairline at x=280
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
            Issue.record("Failed to create synthetic CGContext")
            return
        }

        // Flip to top-left origin for convenient drawing
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)

        // Chat canvas
        ctx.setFillColor(red: 0.98, green: 0.98, blue: 0.98, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Sidebar background
        ctx.setFillColor(red: 0.96, green: 0.96, blue: 0.96, alpha: 1.0)
        ctx.fill(CGRect(x: 60, y: 0, width: 220, height: height))

        // Dark left nav rail
        ctx.setFillColor(red: 0.18, green: 0.18, blue: 0.18, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 60, height: height))

        // Vertical hairline divider at x=280
        ctx.setFillColor(red: 0.85, green: 0.85, blue: 0.85, alpha: 1.0)
        ctx.fill(CGRect(x: 280, y: 0, width: 2, height: height))

        // Draw 4 distinct colorful avatar squares inside the sidebar list below search bar (y=58)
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
            // Add asymmetric inner diagonal contrast so perceptual dHash has strong entropy
            ctx.setFillColor(red: 0.98, green: 0.98, blue: 0.98, alpha: 1.0)
            ctx.fill(CGRect(x: 78 + (i * 5), y: y + 8, width: 14, height: 22))
        }

        let image = try #require(ctx.makeImage())
        let sideRec = WeChatSidebarRecognizer()
        let snap = try sideRec.recognizeSidebar(
            cgImage: image,
            paneLeft: 0.28,
            headerBottom: 0.08,
            windowFrameWidth: 1000,
            windowFrameHeight: 700
        )

        #expect(snap.geometry.hasSidebar == true)
        #expect(snap.geometry.sidebarLeft >= 0.05 && snap.geometry.sidebarLeft <= 0.08)
        #expect(snap.geometry.sidebarRight >= 0.27 && snap.geometry.sidebarRight <= 0.29)
        #expect(!snap.sidebarHash.isEmpty)
        // Even with zero OCR text (simulating 4 pure-emoji contacts!), avatar-band clustering MUST detect all 4 rows!
        #expect(snap.rows.count == 4)
        #expect(snap.rows.allSatisfy { $0.isPureEmojiOrUntexted })

        // Standalone popout chat window (paneLeft = 0.02) MUST report hasSidebar == false
        let noSidebarGeo = sideRec.detectSidebarGeometry(
            cgImage: image,
            paneLeft: 0.02,
            headerBottom: 0.08,
            windowFrameWidth: 600,
            windowFrameHeight: 700
        )
        #expect(noSidebarGeo.hasSidebar == false)
    }

    @Test("RawMemoryBridge emits Hub-aligned device_id, content_hash, recalled, and verified reply_to_id")
    func testRawMemoryBridgeSchemaAlignment() throws {
        #expect(
            RawMemoryBridge.defaultDeviceID(environment: ["CONTEXT_HUB_DEVICE_ID": "vault-mac"], hostName: "other.local")
                == "vault-mac"
        )
        #expect(RawMemoryBridge.defaultDeviceID(environment: [:], hostName: "mbp.local") == "mbp")
        #expect(RawMemoryBridge.defaultDeviceID(environment: [:], hostName: "") == "mac-local")

        #expect(RawMemoryBridge.sanitizedReplyToID("srv_1001") == "srv_1001")
        #expect(RawMemoryBridge.sanitizedReplyToID("0") == nil)
        #expect(RawMemoryBridge.sanitizedReplyToID("true") == nil)
        #expect(RawMemoryBridge.sanitizedReplyToID("bad/id") == nil)

        let draft = ChatSessionDraft(
            title: "项目同步群",
            isGroup: true,
            source: .fileImport,
            messages: [
                ChatMessage(
                    id: "srv_1001",
                    sender: "Alice",
                    side: .peer,
                    text: "请确认今天发布窗口",
                    timestampMs: 1_791_111_111_000,
                    quoteText: "无原生ID的引用"
                ),
                ChatMessage(
                    id: "srv_1002",
                    sender: "我",
                    side: .selfUser,
                    text: "确认，走 21:00 窗口",
                    timestampMs: 1_791_111_112_000,
                    sharedURL: "https://example.com/release",
                    replyToId: "srv_1001"
                ),
                ChatMessage(
                    id: "srv_1003",
                    sender: "Alice",
                    side: .peer,
                    text: "Alice 撤回了一条消息",
                    timestampMs: 1_791_111_113_000,
                    sharedURL: "https://example.com/hidden",
                    replyToId: "srv_1001",
                    recalled: true
                ),
                ChatMessage(sender: "系统", side: .system, text: "--- gap ---", isGapMarker: true),
            ],
            exportedAt: Date(timeIntervalSince1970: 1_791_111_100)
        )

        let events = RawMemoryBridge.buildEvents(draft: draft, deviceID: "vault-bench")
        #expect(events.count == 3)
        #expect(JSONSerialization.isValidJSONObject(["events": events]))

        let ctx0 = try #require(events[0]["context"] as? [String: Any])
        #expect(events[0]["device_id"] as? String == "vault-bench")
        #expect(ctx0["recalled"] as? Bool == false)
        #expect(ctx0["message_state"] as? String == "active")
        #expect(ctx0["reply_to_id"] == nil)
        let prov0 = try #require(events[0]["provenance"] as? [String: Any])
        let hash0 = try #require(prov0["content_hash"] as? String)
        #expect(hash0.count == 16)

        let ctx1 = try #require(events[1]["context"] as? [String: Any])
        #expect(ctx1["reply_to_id"] as? String == "srv_1001")
        #expect(ctx1["recalled"] as? Bool == false)
        let prov1 = try #require(events[1]["provenance"] as? [String: Any])
        let hash1 = try #require(prov1["content_hash"] as? String)
        #expect(hash1.count == 16 && hash1 != hash0)

        let ctx2 = try #require(events[2]["context"] as? [String: Any])
        #expect(ctx2["recalled"] as? Bool == true)
        #expect(ctx2["message_state"] as? String == "recalled")
        #expect(ctx2["reply_to_id"] == nil)
        let content2 = try #require(events[2]["content"] as? [String: Any])
        #expect(content2["url"] == nil)
        let priv2 = try #require(events[2]["privacy"] as? [String: Any])
        #expect(priv2["tier"] as? String == "local_only")
        #expect(priv2["locked"] as? Bool == true)

        // Legacy Codable payload without replyToId/recalled decodes cleanly
        let legacyJSON = #"{"id":"msg_legacy","sender":"Alice","side":"peer","text":"hello","isGapMarker":false}"#
        let decoded = try JSONDecoder().decode(ChatMessage.self, from: Data(legacyJSON.utf8))
        #expect(decoded.replyToId == nil && decoded.recalled == false)
    }
}
#endif
