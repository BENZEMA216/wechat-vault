import Darwin
import Foundation

/// A Scene Prompt wrapper prepended to WeChat context before handing it to Codex / Claude Code.
public struct ScenePreset: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var icon: String
    public var prompt: String
    public var isBuiltIn: Bool

    public init(id: String, name: String, icon: String, prompt: String, isBuiltIn: Bool = false) {
        self.id = id
        self.name = name
        self.icon = icon
        self.prompt = prompt
        self.isBuiltIn = isBuiltIn
    }

    /// Returns `bodyOrFileRef` untouched for empty prompts, else `"<prompt>\n\n<bodyOrFileRef>"`.
    public func composePrompt(for bodyOrFileRef: String) -> String {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else { return bodyOrFileRef }
        return "\(trimmedPrompt)\n\n\(bodyOrFileRef)"
    }

    public static let plainID = "plain"

    public static let defaults: [ScenePreset] = [
        ScenePreset(id: "plain", name: "纯聊天记录", icon: "text.bubble", prompt: "", isBuiltIn: true),
        ScenePreset(
            id: "summary", name: "总结与待办", icon: "checklist",
            prompt: "请基于以下微信聊天记录，提炼核心结论、未决分歧与明确待办（标注责任人与时间点，仅依据原文事实，不臆测）：",
            isBuiltIn: true
        ),
        ScenePreset(
            id: "prd", name: "拆解产品需求", icon: "list.bullet.rectangle",
            prompt: "请从以下微信讨论中提取产品需求、用户痛点、边界条件和待确认问题，整理成结构化需求清单：",
            isBuiltIn: true
        ),
        ScenePreset(
            id: "debug", name: "排查 Bug / 技术问题", icon: "ladybug",
            prompt: "请结合以下微信聊天记录与附带截图/日志，定位问题根因并给出排查步骤与修复建议：",
            isBuiltIn: true
        ),
        ScenePreset(
            id: "minutes", name: "生成会议纪要", icon: "doc.text",
            prompt: "请将以下微信聊天记录整理为简洁的会议纪要（背景、讨论要点、最终决策、下一步行动）：",
            isBuiltIn: true
        ),
    ]

    public static var builtInIDs: Set<String> { Set(defaults.map(\.id)) }
}

/// Persists user-added and user-edited Scene presets atomically (`scenes.json`, 0o600 in a 0o700 dir).
/// Corrupt files are backed up as `scenes.json.corrupt-<ts>` and built-in defaults are always preserved.
public final class ScenePresetStore: @unchecked Sendable {
    public let fileURL: URL
    private let lock = NSLock()

    private struct Payload: Codable {
        var version: Int
        var presets: [ScenePreset]
    }

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
            self.fileURL = appSupport
                .appendingPathComponent("WeChatForAgent", isDirectory: true)
                .appendingPathComponent("scenes.json")
        }
    }

    /// Built-ins (with any user edits applied, in default order) followed by custom presets in saved order.
    public func load() -> [ScenePreset] {
        lock.withLock { Self.merge(stored: loadStoredUnlocked()) }
    }

    public func preset(id: String) -> ScenePreset? {
        load().first { $0.id == id }
    }

    /// Persists the full list; only customs and edited built-ins are written to disk.
    public func save(_ presets: [ScenePreset]) throws {
        try lock.withLock { try writeUnlocked(Self.diffAgainstDefaults(presets)) }
    }

    /// Adds or replaces a preset (editing a built-in keeps `isBuiltIn = true`).
    @discardableResult
    public func upsert(_ preset: ScenePreset) throws -> [ScenePreset] {
        try lock.withLock {
            var all = Self.merge(stored: loadStoredUnlocked())
            var item = preset
            item.isBuiltIn = ScenePreset.builtInIDs.contains(item.id)
            if item.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                item.id = "custom_" + UUID().uuidString.lowercased().prefix(8)
            }
            if let idx = all.firstIndex(where: { $0.id == item.id }) {
                all[idx] = item
            } else {
                all.append(item)
            }
            try writeUnlocked(Self.diffAgainstDefaults(all))
            return all
        }
    }

    /// Deletes a custom preset; deleting a built-in resets it to its default.
    @discardableResult
    public func delete(id: String) throws -> [ScenePreset] {
        try lock.withLock {
            let all = Self.merge(stored: loadStoredUnlocked())
            var kept: [ScenePreset] = []
            for p in all where p.id != id { kept.append(p) }
            if let builtIn = ScenePreset.defaults.first(where: { $0.id == id }) { kept.append(builtIn) }
            try writeUnlocked(Self.diffAgainstDefaults(kept))
            return Self.merge(stored: Self.diffAgainstDefaults(kept))
        }
    }

    public func resetToDefaults() throws {
        try lock.withLock { try writeUnlocked([]) }
    }

    // MARK: - Internals

    static func merge(stored: [ScenePreset]) -> [ScenePreset] {
        var result = ScenePreset.defaults
        for item in stored {
            if let idx = result.firstIndex(where: { $0.id == item.id }) {
                var edited = item
                edited.isBuiltIn = result[idx].isBuiltIn
                result[idx] = edited
            } else if !item.id.isEmpty {
                var custom = item
                custom.isBuiltIn = false
                result.append(custom)
            }
        }
        return result
    }

    static func diffAgainstDefaults(_ presets: [ScenePreset]) -> [ScenePreset] {
        var seen = Set<String>()
        return presets.compactMap { p in
            guard !p.id.isEmpty, !seen.contains(p.id) else { return nil }
            seen.insert(p.id)
            if let builtIn = ScenePreset.defaults.first(where: { $0.id == p.id }) {
                var normalized = p
                normalized.isBuiltIn = true
                return normalized == builtIn ? nil : normalized
            }
            var custom = p
            custom.isBuiltIn = false
            return custom
        }
    }

    private func loadStoredUnlocked() -> [ScenePreset] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return [] }
        do {
            let data = try Data(contentsOf: fileURL)
            return try JSONDecoder().decode(Payload.self, from: data).presets
        } catch {
            // Fail closed: keep the unreadable file for inspection and fall back to built-in defaults.
            let ts = Int(Date().timeIntervalSince1970)
            let backup = fileURL.deletingLastPathComponent().appendingPathComponent("scenes.json.corrupt-\(ts)")
            try? fm.moveItem(at: fileURL, to: backup)
            return []
        }
    }

    private func writeUnlocked(_ stored: [ScenePreset]) throws {
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(Payload(version: 1, presets: stored))
        let tmp = dir.appendingPathComponent(".scenes.json.tmp.\(UUID().uuidString)")
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        _ = chmod(tmp.path, 0o600)
        guard Darwin.rename(tmp.path, fileURL.path) == 0 else {
            try? fm.removeItem(at: tmp)
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
