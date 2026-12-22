import Foundation

public enum ShareExtensionState: Equatable, Sendable {
    case enabled
    case disabled
    case notRegistered
}

public struct ShareSlotStatus: Identifiable, Equatable, Sendable {
    public var id: String
    public var actionRawValue: String
    public var displayName: String
    public var shortName: String
    public var bundleID: String
    public var state: ShareExtensionState

    public init(
        id: String,
        actionRawValue: String,
        displayName: String,
        shortName: String,
        bundleID: String,
        state: ShareExtensionState
    ) {
        self.id = id
        self.actionRawValue = actionRawValue
        self.displayName = displayName
        self.shortName = shortName
        self.bundleID = bundleID
        self.state = state
    }
}

/// Thin wrapper over `/usr/bin/pluginkit` so the unsandboxed host app can inspect, register and toggle its
/// Share Extension slots in the macOS share menu.
public final class ShareExtensionManager: Sendable {
    public static let shareServicesProtocol = "com.apple.share-services"

    public let hostBundleID: String
    public let pluginkitPath: String

    public init(hostBundleID: String = "app.rawcontext.wechat-for-agent", pluginkitPath: String = "/usr/bin/pluginkit") {
        self.hostBundleID = hostBundleID
        self.pluginkitPath = pluginkitPath
    }

    /// Runs `pluginkit -m -p com.apple.share-services` and maps each bundle ID to its election state.
    public func queryStates(for bundleIDs: [String]) -> [String: ShareExtensionState] {
        guard let result = run(["-m", "-p", Self.shareServicesProtocol]), result.status == 0 else {
            return Dictionary(uniqueKeysWithValues: Set(bundleIDs).map { ($0, ShareExtensionState.notRegistered) })
        }
        return Self.parsePluginkitOutput(result.output, bundleIDs: bundleIDs)
    }

    /// Pure parser for `pluginkit -m` output lines such as `+    com.example.share(1.0)`.
    /// `+` = enabled (elected to use), `-` = disabled (elected to ignore), ` ` (unset) / `=` (superseded) =
    /// registered but not explicitly elected, reported as `.disabled` so the UI asks the user to opt in;
    /// `!` (debug) counts as enabled; missing = `.notRegistered`. With duplicate lines, enabled > disabled.
    public static func parsePluginkitOutput(_ output: String, bundleIDs: [String]) -> [String: ShareExtensionState] {
        var found: [String: ShareExtensionState] = [:]
        let wanted = Set(bundleIDs)
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard let first = line.first else { continue }
            let statusChar: Character
            let rest: Substring
            if "+-!= ".contains(first) {
                statusChar = first
                rest = line.dropFirst()
            } else {
                statusChar = " "
                rest = Substring(line)
            }
            let trimmed = rest.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let idEnd = trimmed.firstIndex(where: { $0 == "(" || $0.isWhitespace }) ?? trimmed.endIndex
            let bundleID = String(trimmed[..<idEnd])
            guard wanted.contains(bundleID) else { continue }
            let state: ShareExtensionState = (statusChar == "+" || statusChar == "!") ? .enabled : .disabled
            if found[bundleID] != .enabled {
                found[bundleID] = state
            }
        }
        var result: [String: ShareExtensionState] = [:]
        for id in bundleIDs {
            result[id] = found[id] ?? .notRegistered
        }
        return result
    }

    /// `pluginkit -e use|ignore -i <bundleID>`; returns `true` on exit status 0.
    @discardableResult
    public func setEnabled(_ enabled: Bool, bundleID: String) -> Bool {
        guard Self.isValidBundleID(bundleID) else { return false }
        return run(["-e", enabled ? "use" : "ignore", "-i", bundleID])?.status == 0
    }

    /// Registers every `Contents/PlugIns/*.appex` with `pluginkit -a`; returns the number registered successfully.
    @discardableResult
    public func registerAppExtensions(in appBundleURL: URL) -> Int {
        let plugIns = appBundleURL.appendingPathComponent("Contents/PlugIns", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: plugIns,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var count = 0
        for appex in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where appex.pathExtension == "appex" {
            if run(["-a", appex.path])?.status == 0 { count += 1 }
        }
        return count
    }

    // MARK: - Internals

    static func isValidBundleID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 255, !id.hasPrefix("-") else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
        return id.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private func run(_ arguments: [String], timeout: TimeInterval = 10) -> (status: Int32, output: String)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: pluginkitPath)
        process.arguments = arguments
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let deadline = DispatchWorkItem { [process] in
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: deadline)
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        deadline.cancel()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
