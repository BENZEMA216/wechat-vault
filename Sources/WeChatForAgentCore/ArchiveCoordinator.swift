import Foundation

/// Single shared serialization actor coordinating ALL reads, writes, imports, and deletes
/// under `~/RawContext/WeChat/`. Prevents ambient OCR/notification writes from racing with
/// explicit user imports, excludes, or deletes (no resurrected deleted/excluded chats).
public actor ArchiveCoordinator {
    public enum CoordinatorError: Error, LocalizedError {
        case staleSessionEpoch

        public var errorDescription: String? {
            switch self {
            case .staleSessionEpoch:
                return "该会话在抓取期间已被删除或屏蔽，已中止写入"
            }
        }
    }

    private let exporter = MarkdownExporter()
    private let bridge = RawMemoryBridge()
    private var slugEpochs: [String: UInt64] = [:]

    public init() {}

    private func epochKeys(forTitle title: String, sessionKey: String? = nil) -> [String] {
        var keys: [String] = []
        // Always include ONE unified canonical `skey:` namespace so invalidating a redacted summary
        // via its `sessionKey` advances the EXACT same epoch checked by raw-title ambient/explicit writes!
        if let sessionKey, !sessionKey.isEmpty {
            keys.append("skey:\(sessionKey)")
        }
        let computedKey = MarkdownExporter.computeSessionKey(forRawTitle: title)
        if !computedKey.isEmpty {
            keys.append("skey:\(computedKey)")
        }
        let slug = TextSanitizer.safeFileSlug(for: title).lowercased()
        if !slug.isEmpty && !title.contains("[") {
            keys.append("slug:\(slug)")
        }
        return Array(Set(keys))
    }

    public func currentEpoch(forTitle title: String, sessionKey: String? = nil) -> UInt64 {
        epochKeys(forTitle: title, sessionKey: sessionKey)
            .map { slugEpochs[$0, default: 0] }
            .max() ?? 0
    }

    @discardableResult
    public func invalidate(title: String, sessionKey: String? = nil) -> UInt64 {
        let keys = epochKeys(forTitle: title, sessionKey: sessionKey)
        let next = (keys.map { slugEpochs[$0, default: 0] }.max() ?? 0) &+ 1
        for k in keys {
            slugEpochs[k] = next
        }
        return next
    }

    public func persistAmbient(
        draft: ChatSessionDraft,
        expectedEpoch: UInt64,
        settings: AppSettings
    ) -> ExportResult? {
        guard settings.allowsAmbientCapture(forTitle: draft.title) else { return nil }
        guard currentEpoch(forTitle: draft.title) == expectedEpoch else { return nil }

        guard let result = try? exporter.export(
            draft: draft,
            to: settings.exportDirectoryURL,
            redaction: settings.defaultRedaction,
            mergeExisting: true
        ) else {
            return nil
        }

        if settings.rawMemorySyncEnabled && !result.newlyAddedMessages.isEmpty {
            let deltaDraft = ChatSessionDraft(
                title: result.exportedDraft.title,
                isGroup: result.exportedDraft.isGroup,
                source: result.exportedDraft.source,
                messages: result.newlyAddedMessages,
                exportedAt: result.exportedDraft.exportedAt
            )
            let endpoint = settings.rawMemoryEndpoint
            let bridgeRef = bridge
            Task {
                _ = await bridgeRef.push(draft: deltaDraft, endpoint: endpoint)
            }
        }
        return result
    }

    public func exportExplicit(
        draft: ChatSessionDraft,
        to rootDir: URL,
        redaction: RedactionOptions,
        mergeExisting: Bool,
        pushRawMemory: Bool,
        rawMemoryEndpoint: String,
        expectedEpoch: UInt64? = nil
    ) throws -> ExportResult {
        if let expectedEpoch, currentEpoch(forTitle: draft.title, sessionKey: draft.sessionKey) != expectedEpoch {
            throw CoordinatorError.staleSessionEpoch
        }
        let result = try exporter.export(
            draft: draft,
            to: rootDir,
            redaction: redaction,
            mergeExisting: mergeExisting
        )
        if pushRawMemory {
            let deltaMessages = result.newlyAddedMessages.isEmpty && !result.mergedWithExisting
                ? result.exportedDraft.messages
                : result.newlyAddedMessages
            if !deltaMessages.isEmpty {
                let deltaDraft = ChatSessionDraft(
                    title: result.exportedDraft.title,
                    isGroup: result.exportedDraft.isGroup,
                    source: result.exportedDraft.source,
                    messages: deltaMessages,
                    exportedAt: result.exportedDraft.exportedAt
                )
                let bridgeRef = bridge
                Task {
                    _ = await bridgeRef.push(draft: deltaDraft, endpoint: rawMemoryEndpoint)
                }
            }
        }
        return result
    }

    public func deleteChat(
        title: String,
        fileURL: URL,
        in rootDir: URL,
        sessionKey: String? = nil,
        moveToTrash: Bool = false
    ) throws {
        _ = invalidate(title: title, sessionKey: sessionKey)
        if moveToTrash {
            // Enforce strict non-symlink + exact chats/ parent + resolved `.md` check before trashing!
            guard MarkdownExporter.isSafeChatArchiveFile(fileURL, in: rootDir) else {
                throw MarkdownExporter.ExportError.invalidTargetPath
            }
            let fm = FileManager.default
            let resolvedURL = fileURL.standardizedFileURL.resolvingSymlinksInPath()
            if fm.fileExists(atPath: resolvedURL.path) {
                try fm.trashItem(at: resolvedURL, resultingItemURL: nil)
            }
            try exporter.rebuildIndex(in: rootDir)
        } else {
            try exporter.deleteExportedChat(fileURL: fileURL, in: rootDir)
        }
    }

    public func listChats(in rootDir: URL) -> [ExportedChatSummary] {
        exporter.listExportedChats(in: rootDir)
    }

    public func rebuildIndex(in rootDir: URL) throws {
        try exporter.rebuildIndex(in: rootDir)
    }
}
