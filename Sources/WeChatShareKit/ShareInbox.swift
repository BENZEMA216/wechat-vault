import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - WeChatShareKit
//
// App-Extension-safe IPC contract between the sandboxed WeChat for Agent Share Extension
// (`WeChatForAgentShare*.appex`) and the unsandboxed host app (`WeChatForAgent`).
//
// Flow:
//   1. The .appex stages every shared attachment under `ShareInbox/Staging/<batchID>/items/`.
//   2. It writes `manifest.json` and atomically renames the batch into `ShareInbox/Ready/<batchID>/`.
//   3. It posts a distributed notification (`ShareInboxSignal.post()`), carrying no payload.
//   4. The host lists `Ready/`, reads each manifest, ingests it, then `markBatchProcessed(_:)`.
//
// The inbox lives at the REAL user home (`/Users/<user>/Library/Application Support/WeChatForAgent/ShareInbox`)
// in both processes. Inside the sandbox this path is reachable only through the
// `com.apple.security.temporary-exception.files.home-relative-path.read-write` entitlement.
// Nothing in this file may touch the network.

// MARK: Share slot actions

/// One Share-menu entry. Each case is packaged as its own `.appex` (same binary, different Info.plist).
public enum ShareSlotAction: String, Codable, CaseIterable, Identifiable, Sendable {
    case copyToCodex = "copy_to_codex"
    case collectBatch = "collect_batch"
    case sendToCodex = "send_to_codex"
    case archiveOnly = "archive_only"

    /// Slots actually bundled as `.appex` Share Extensions in the app.
    /// We ship ONE clean, untruncated entry in WeChat's 「其他应用」 menu.
    public static let shippedSlots: [ShareSlotAction] = [.copyToCodex]

    /// Info.plist key read by the .appex to know which slot it is.
    public static let infoPlistKey = "RCShareAction"

    public var id: String { rawValue }

    /// Name shown in the macOS / WeChat share menu.
    public var displayName: String {
        switch self {
        case .copyToCodex: return "复制给 Agent"
        case .collectBatch: return "分批收集"
        case .sendToCodex: return "带场景发给 Agent"
        case .archiveOnly: return "仅存 Context"
        }
    }

    /// Compact label for settings / toasts.
    public var shortName: String {
        switch self {
        case .copyToCodex: return "复制给 Agent"
        case .collectBatch: return "分批收集"
        case .sendToCodex: return "带场景发给 Agent"
        case .archiveOnly: return "仅存 Context"
        }
    }

    /// Suffix appended to the host bundle ID to form the extension bundle ID.
    public var bundleSuffix: String {
        switch self {
        case .copyToCodex: return "ShareCopyCodex"
        case .collectBatch: return "ShareCollectBatch"
        case .sendToCodex: return "ShareSendCodex"
        case .archiveOnly: return "ShareArchiveOnly"
        }
    }

    /// `.appex` bundle name (without extension) and its `CFBundleExecutable`.
    public var appexName: String {
        switch self {
        case .copyToCodex: return "WeChatForAgentShareCopyCodex"
        case .collectBatch: return "WeChatForAgentShareCollectBatch"
        case .sendToCodex: return "WeChatForAgentShareSendCodex"
        case .archiveOnly: return "WeChatForAgentShareArchiveOnly"
        }
    }

    public var defaultEnabled: Bool {
        switch self {
        case .copyToCodex: return true
        case .collectBatch, .sendToCodex, .archiveOnly: return false
        }
    }

    /// Reads `RCShareAction` from the bundle's Info.plist (falls back to `.copyToCodex`).
    public static func fromBundle(_ bundle: Bundle = .main) -> ShareSlotAction {
        guard let raw = bundle.object(forInfoDictionaryKey: infoPlistKey) as? String,
              let action = ShareSlotAction(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return .copyToCodex
        }
        return action
    }

    /// e.g. `app.rawcontext.wechat-for-agent.ShareCopyCodex`.
    public func extensionBundleID(hostBundleID: String = ShareInboxConstants.hostBundleID) -> String {
        "\(hostBundleID).\(bundleSuffix)"
    }
}

// MARK: Constants

public enum ShareInboxConstants {
    public static let hostBundleID = "app.rawcontext.wechat-for-agent"
    public static let notificationName = Notification.Name("app.rawcontext.wechat-for-agent.share-inbox-ready")
    /// Relative to the REAL user home directory (no leading slash).
    public static let relativeInboxSubpath = "Library/Application Support/WeChatForAgent/ShareInbox"
    public static let manifestFilename = "manifest.json"
    /// Subdirectory inside each batch directory that holds the imported attachments.
    public static let itemsDirectoryName = "items"
    /// Hard cap on bytes imported per share batch.
    public static let maxBatchBytes: Int64 = 512 * 1024 * 1024
    /// Processed batches older than this are pruned.
    public static let processedRetention: TimeInterval = 24 * 60 * 60
}

// MARK: Manifest

public struct ShareManifestItem: Codable, Equatable, Sendable {
    /// Path relative to the batch directory, e.g. `items/001-聊天记录.zip`.
    public var relativePath: String
    public var originalFilename: String
    public var typeIdentifier: String
    public var byteSize: Int64

    public init(relativePath: String, originalFilename: String, typeIdentifier: String, byteSize: Int64) {
        self.relativePath = relativePath
        self.originalFilename = originalFilename
        self.typeIdentifier = typeIdentifier
        self.byteSize = byteSize
    }
}

public struct ShareBatchManifest: Codable, Equatable, Sendable {
    public var batchID: String
    public var createdAt: Date
    public var action: ShareSlotAction
    public var items: [ShareManifestItem]
    public var sourceTitleHint: String?

    public init(
        batchID: String,
        createdAt: Date = Date(),
        action: ShareSlotAction,
        items: [ShareManifestItem],
        sourceTitleHint: String? = nil
    ) {
        self.batchID = batchID
        self.createdAt = createdAt
        self.action = action
        self.items = items
        self.sourceTitleHint = sourceTitleHint
    }

    /// Absolute URL of an item inside a committed (or staging) batch directory.
    ///
    /// UNCHECKED: the manifest is written by the sandboxed extension and is untrusted.
    /// Hosts must use `validatedURL(for:in:)` before reading any item.
    public func url(for item: ShareManifestItem, in batchDir: URL) -> URL {
        batchDir.appendingPathComponent(item.relativePath, isDirectory: false)
    }

    /// True only for `items/<filename>`: exactly two components, no leading `/`, no backslash
    /// or NUL, no `.`/`..` components, no control chars, filename not starting with `.`.
    public static func isSafeRelativeItemPath(_ path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= 1024,
              !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard components.count == 2, components[0] == ShareInboxConstants.itemsDirectoryName else { return false }
        let filename = components[1]
        guard !filename.isEmpty, filename != ".", filename != "..", !filename.hasPrefix(".") else { return false }
        return !filename.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    /// Fail-closed resolution of an item for the (unsandboxed) host.
    ///
    /// Validates the relative path, requires the standardized result to sit directly inside
    /// `batchDir/items/`, and `lstat`s the Ready root, the batch dir, `items/` and the item:
    /// no symlinks anywhere, directories must be directories, and the item must be a regular
    /// file with a single hard link.
    public func validatedURL(for item: ShareManifestItem, in batchDir: URL) throws -> URL {
        let rel = item.relativePath
        guard Self.isSafeRelativeItemPath(rel) else { throw ShareInboxError.unsafeItemPath(rel) }

        let batch = batchDir.standardizedFileURL
        let itemsDir = batch.appendingPathComponent(ShareInboxConstants.itemsDirectoryName, isDirectory: true)
        let candidate = batch.appendingPathComponent(rel, isDirectory: false).standardizedFileURL
        guard candidate.deletingLastPathComponent().standardizedFileURL.path == itemsDir.standardizedFileURL.path,
              candidate.path.hasPrefix(itemsDir.standardizedFileURL.path + "/") else {
            throw ShareInboxError.unsafeItemPath(rel)
        }

        try Self.requireNoSymlink(batch.deletingLastPathComponent(), expect: S_IFDIR, label: rel)
        try Self.requireNoSymlink(batch, expect: S_IFDIR, label: rel)
        try Self.requireNoSymlink(itemsDir, expect: S_IFDIR, label: rel)
        let st = try Self.requireNoSymlink(candidate, expect: S_IFREG, label: rel)
        guard st.st_nlink == 1 else { throw ShareInboxError.unsafeItemPath(rel) }
        return candidate
    }

    @discardableResult
    static func requireNoSymlink(_ url: URL, expect type: mode_t, label: String) throws -> stat {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            throw ShareInboxError.posix(operation: "lstat", path: url.path, code: errno)
        }
        let fileType = st.st_mode & S_IFMT
        guard fileType != S_IFLNK, fileType == type else { throw ShareInboxError.unsafeItemPath(label) }
        return st
    }
}

// MARK: Errors

public enum ShareInboxError: Error, LocalizedError, Sendable {
    case invalidBatchID(String)
    case posix(operation: String, path: String, code: Int32)
    case manifestMissing(String)
    case unsafeItemPath(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidBatchID(id):
            return "Invalid share batch ID: \(id)"
        case let .posix(operation, path, code):
            return "\(operation) failed for \(path): \(String(cString: strerror(code)))"
        case let .manifestMissing(path):
            return "Share batch manifest missing: \(path)"
        case let .unsafeItemPath(path):
            return "Unsafe share item path rejected: \(path)"
        }
    }
}

// MARK: Paths & atomic inbox operations

public struct ShareInboxPaths: Sendable {
    public let root: URL
    public var stagingRoot: URL { root.appendingPathComponent("Staging", isDirectory: true) }
    public var readyRoot: URL { root.appendingPathComponent("Ready", isDirectory: true) }
    public var processedRoot: URL { root.appendingPathComponent("Processed", isDirectory: true) }

    /// Shared inbox under the real user home (identical in sandboxed .appex and host app).
    public static var `default`: ShareInboxPaths {
        ShareInboxPaths(root: realUserHomeDirectory()
            .appendingPathComponent(ShareInboxConstants.relativeInboxSubpath, isDirectory: true))
    }

    /// Custom root (tests).
    public init(root: URL) {
        self.root = root.standardizedFileURL
    }

    /// Real home directory of the current user, even inside App Sandbox.
    ///
    /// In a sandboxed process `FileManager.homeDirectoryForCurrentUser` and `$HOME` point at
    /// `~/Library/Containers/<bundle-id>/Data`; `getpwuid(getuid())` returns `/Users/<user>`.
    public static func realUserHomeDirectory() -> URL {
        let uid = getuid()
        let initialBufSize = max(Int(sysconf(_SC_GETPW_R_SIZE_MAX)), 16384)
        var bufSize = initialBufSize
        while bufSize <= 1 << 20 {
            var pwd = passwd()
            var result: UnsafeMutablePointer<passwd>? = nil
            var buffer = [CChar](repeating: 0, count: bufSize)
            let lookup: (rc: Int32, path: String?) = buffer.withUnsafeMutableBufferPointer { ptr in
                let rc = getpwuid_r(uid, &pwd, ptr.baseAddress, bufSize, &result)
                guard rc == 0, let pw = result, let dir = pw.pointee.pw_dir else {
                    return (rc, nil)
                }
                // Copy pw_dir into a Swift String BEFORE `buffer` leaves scope (prevents lifetime-shortening UAF).
                return (0, String(cString: dir))
            }
            if lookup.rc == 0 {
                if let path = lookup.path, !path.isEmpty {
                    return URL(fileURLWithPath: path, isDirectory: true)
                }
                break
            }
            if lookup.rc == ERANGE {
                bufSize *= 2
                continue
            }
            break
        }
        // Fallback: strip a sandbox container suffix if present.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if let range = home.range(of: "/Library/Containers/") {
            return URL(fileURLWithPath: String(home[..<range.lowerBound]), isDirectory: true)
        }
        return URL(fileURLWithPath: home, isDirectory: true)
    }

    /// Creates Staging/Ready/Processed (0o700). Host should call this at launch so the
    /// sandboxed extension never needs to create directories above `ShareInbox/`.
    public func ensureDirectories() throws {
        for dir in [root, stagingRoot, readyRoot, processedRoot] {
            try Self.makeDirectory(dir)
        }
    }

    /// Creates `Staging/<batchID>/` and `Staging/<batchID>/items/` with 0o700.
    @discardableResult
    public func createStagingBatch(batchID: String = UUID().uuidString) throws -> URL {
        guard Self.isValidBatchID(batchID) else { throw ShareInboxError.invalidBatchID(batchID) }
        try ensureDirectories()
        let dir = stagingRoot.appendingPathComponent(batchID, isDirectory: true)
        try Self.makeDirectory(dir)
        try Self.makeDirectory(dir.appendingPathComponent(ShareInboxConstants.itemsDirectoryName, isDirectory: true))
        return dir
    }

    /// Writes `manifest.json` (0o600) into `stagingDir`, then atomically renames it to `Ready/<batchID>/`.
    @discardableResult
    public func commitStagingBatch(stagingDir: URL, manifest: ShareBatchManifest) throws -> URL {
        guard Self.isValidBatchID(manifest.batchID) else { throw ShareInboxError.invalidBatchID(manifest.batchID) }
        try Self.makeDirectory(readyRoot)

        let data = try Self.makeEncoder().encode(manifest)
        let manifestURL = stagingDir.appendingPathComponent(ShareInboxConstants.manifestFilename, isDirectory: false)
        let tmpURL = stagingDir.appendingPathComponent(".\(ShareInboxConstants.manifestFilename).tmp", isDirectory: false)
        _ = unlink(tmpURL.path)  // stale temp from an earlier failed attempt (O_EXCL below)
        try Self.writeFile(data, to: tmpURL, mode: 0o600)
        try Self.posixRename(tmpURL, manifestURL)

        let destination = readyRoot.appendingPathComponent(manifest.batchID, isDirectory: true)
        try Self.posixRename(stagingDir, destination)
        return destination
    }

    /// Ready batch directories containing a manifest, oldest first.
    public func listReadyBatchDirectories() -> [URL] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: readyRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let batches: [(URL, Date?)] = entries.compactMap { url in
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
            let manifestURL = url.appendingPathComponent(ShareInboxConstants.manifestFilename)
            guard fm.fileExists(atPath: manifestURL.path) else { return nil }
            return (url, try? readManifest(in: url).createdAt)
        }
        return batches.sorted { lhs, rhs in
            switch (lhs.1, rhs.1) {
            case let (l?, r?) where l != r: return l < r
            default: return lhs.0.lastPathComponent < rhs.0.lastPathComponent
            }
        }.map(\.0)
    }

    public func readManifest(in batchDir: URL) throws -> ShareBatchManifest {
        let url = batchDir.appendingPathComponent(ShareInboxConstants.manifestFilename, isDirectory: false)
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            throw ShareInboxError.manifestMissing(url.path)
        }
        // Written by the sandboxed extension: never follow a planted symlink.
        guard st.st_mode & S_IFMT == S_IFREG, st.st_size <= 16 * 1024 * 1024 else {
            throw ShareInboxError.unsafeItemPath(ShareInboxConstants.manifestFilename)
        }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ShareInboxError.posix(operation: "open", path: url.path, code: errno) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let data = try handle.readToEnd() ?? Data()
        return try Self.makeDecoder().decode(ShareBatchManifest.self, from: data)
    }

    /// Moves a ready batch into `Processed/` (or deletes it if the move fails), then prunes
    /// processed batches older than 24h.
    public func markBatchProcessed(_ batchDir: URL) {
        let fm = FileManager.default
        do {
            try Self.makeDirectory(processedRoot)
            var destination = processedRoot.appendingPathComponent(batchDir.lastPathComponent, isDirectory: true)
            if fm.fileExists(atPath: destination.path) {
                destination = processedRoot.appendingPathComponent(
                    "\(batchDir.lastPathComponent)-\(Int(Date().timeIntervalSince1970))", isDirectory: true)
            }
            try Self.posixRename(batchDir, destination)
            // Touch so pruning is based on processing time, not share time.
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: destination.path)
        } catch {
            try? fm.removeItem(at: batchDir)
        }
        pruneProcessed()
    }

    /// Deletes processed batches (and abandoned staging batches) older than `olderThan`.
    public func pruneProcessed(olderThan age: TimeInterval = ShareInboxConstants.processedRetention, now: Date = Date()) {
        let fm = FileManager.default
        for parent in [processedRoot, stagingRoot] {
            guard let entries = try? fm.contentsOfDirectory(
                at: parent,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: []
            ) else { continue }
            for url in entries {
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if now.timeIntervalSince(modified) > age {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    /// Removes an uncommitted staging batch.
    public func discardStagingBatch(_ stagingDir: URL) {
        try? FileManager.default.removeItem(at: stagingDir)
    }

    // MARK: Helpers

    /// Batch IDs become directory names: allow only `[A-Za-z0-9._-]`, no leading dot.
    public static func isValidBatchID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 128, !id.hasPrefix(".") else { return false }
        return id.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar) && scalar.isASCII || scalar == "-" || scalar == "_" || scalar == "."
        }
    }

    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func makeDirectory(_ url: URL) throws {
        var st = stat()
        if lstat(url.path, &st) == 0 {
            let fileType = st.st_mode & S_IFMT
            guard fileType == S_IFDIR else {
                throw fileType == S_IFLNK
                    ? ShareInboxError.unsafeItemPath(url.lastPathComponent)
                    : ShareInboxError.posix(operation: "mkdir", path: url.path, code: EEXIST)
            }
            if chmod(url.path, 0o700) != 0 {
                throw ShareInboxError.posix(operation: "chmod", path: url.path, code: errno)
            }
            return
        }
        let fm = FileManager.default
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if chmod(url.path, 0o700) != 0 {
            throw ShareInboxError.posix(operation: "chmod", path: url.path, code: errno)
        }
    }

    static func writeFile(_ data: Data, to url: URL, mode: mode_t) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else { throw ShareInboxError.posix(operation: "open", path: url.path, code: errno) }
        defer { close(fd) }
        try data.withUnsafeBytes { raw in
            guard var base = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                let written = write(fd, base, remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw ShareInboxError.posix(operation: "write", path: url.path, code: errno)
                }
                remaining -= written
                base = base.advanced(by: written)
            }
        }
        _ = fchmod(fd, mode)
        _ = fsync(fd)
    }

    static func posixRename(_ from: URL, _ to: URL) throws {
        if rename(from.path, to.path) != 0 {
            throw ShareInboxError.posix(operation: "rename", path: "\(from.path) -> \(to.path)", code: errno)
        }
    }
}

// MARK: Signal

/// Payload-free wake-up ping from the .appex to the host app.
public enum ShareInboxSignal {
    public static func post() {
        DistributedNotificationCenter.default().postNotificationName(
            ShareInboxConstants.notificationName,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    /// Host-side convenience: observe inbox-ready pings on `queue` (main by default).
    /// Keep the returned token alive; pass it to `DistributedNotificationCenter.default().removeObserver(_:)`.
    public static func observe(queue: OperationQueue = .main, _ handler: @escaping @Sendable () -> Void) -> NSObjectProtocol {
        DistributedNotificationCenter.default().addObserver(
            forName: ShareInboxConstants.notificationName,
            object: nil,
            queue: queue
        ) { _ in handler() }
    }
}
