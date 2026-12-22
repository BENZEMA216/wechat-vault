import Foundation
import WeChatForAgentCore
import WeChatVaultCore

/// Headless local inspection & integrity verification CLI for WeChat Vault (`wechat-vault-cli`).
@main
struct WeChatVaultCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let cmd = args.first, cmd != "-h", cmd != "--help" else {
            printUsage()
            return
        }

        if cmd == "--version" || cmd == "-v" {
            print("wechat-vault-cli 0.1.0")
            return
        }

        let asJSON = args.contains("--json")
        let fixPermissions = args.contains("--fix-permissions")
        let rebuildManifest = args.contains("--rebuild-manifest")
        guard let rootDir = resolveRootDir(from: args) else {
            fputs("ERROR: --root requires a valid non-flag directory path.\n", stderr)
            printUsage()
            exit(2)
        }
        let store = VaultCheckpointStore()

        switch cmd {
        case "status":
            let cp = await store.loadCheckpoint(in: rootDir)
            let manifest = await store.loadManifest(in: rootDir)
            let report = VaultIntegrityAuditor.audit(rootDir: rootDir)
            if asJSON {
                struct StatusOutput: Codable {
                    let rootDirectoryPath: String
                    let runState: String
                    let totalDiscoveredSessions: Int
                    let completedSessions: Int
                    let manifestSessions: Int
                    let manifestTotalMessages: Int
                    let integrityHealthy: Bool
                    let errorCount: Int
                    let warningCount: Int
                }
                let out = StatusOutput(
                    rootDirectoryPath: rootDir.path,
                    runState: cp?.runState.rawValue ?? "idle",
                    totalDiscoveredSessions: cp?.sessions.count ?? 0,
                    completedSessions: cp?.completedSessionCount ?? 0,
                    manifestSessions: manifest?.totalSessions ?? 0,
                    manifestTotalMessages: manifest?.totalMessages ?? 0,
                    integrityHealthy: report.isHealthy,
                    errorCount: report.errorCount,
                    warningCount: report.warningCount
                )
                printJSON(out)
            } else {
                print("WeChat Vault Status")
                print("  Root:      \(rootDir.path)")
                print("  State:     \(cp?.runState.rawValue ?? "idle")")
                print("  Queue:     \(cp?.completedSessionCount ?? 0)/\(cp?.sessions.count ?? 0) sessions")
                print("  Manifest:  \(manifest?.totalSessions ?? 0) sessions, \(manifest?.totalMessages ?? 0) messages")
                print("  Integrity: \(report.isHealthy ? "OK" : "FAILED") (\(report.errorCount) errors, \(report.warningCount) warnings)")
            }

        case "verify":
            if fixPermissions {
                _ = VaultIntegrityAuditor.tightenPermissions(in: rootDir)
            }
            if rebuildManifest {
                let cp = await store.loadCheckpoint(in: rootDir)
                do {
                    _ = try await store.backfillJSONLAndRebuildManifest(in: rootDir, checkpoint: cp)
                } catch {
                    fputs("ERROR: failed to rebuild manifest: \(error.localizedDescription)\n", stderr)
                    exit(1)
                }
            }
            let report = VaultIntegrityAuditor.audit(rootDir: rootDir)
            if asJSON {
                printJSON(report)
            } else {
                print("WeChat Vault Integrity Audit")
                print("  Root:        \(report.rootDirectoryPath)")
                print("  Manifest:    \(report.manifestPresent ? "present" : "missing")")
                print("  Markdown:    \(report.checkedMarkdownFiles)")
                print("  JSONL:       \(report.checkedJSONLFiles)")
                print("  Attachments: \(report.checkedAttachments)")
                print("  Result:      \(report.isHealthy ? "PASS" : "FAIL") (\(report.errorCount) errors, \(report.warningCount) warnings)")
                for issue in report.issues {
                    print("  [\(issue.severity.rawValue.uppercased())] \(issue.relativePath): \(issue.message)")
                }
            }
            if !report.isHealthy {
                exit(1)
            }

        case "manifest":
            if rebuildManifest {
                let cp = await store.loadCheckpoint(in: rootDir)
                do {
                    _ = try await store.backfillJSONLAndRebuildManifest(in: rootDir, checkpoint: cp)
                } catch {
                    fputs("ERROR: failed to rebuild manifest: \(error.localizedDescription)\n", stderr)
                    exit(1)
                }
            }
            guard let manifest = await store.loadManifest(in: rootDir) else {
                fputs("No MANIFEST.json found at \(rootDir.path)/vault/MANIFEST.json (pass --rebuild-manifest to generate).\n", stderr)
                exit(1)
            }
            if asJSON {
                printJSON(manifest)
            } else {
                print("WeChat Vault Manifest v\(manifest.schemaVersion) (app \(manifest.appVersion))")
                print("  Sessions: \(manifest.totalSessions) (reached top: \(manifest.reachedTopSessions))")
                print("  Messages: \(manifest.totalMessages), Images: \(manifest.totalImages), Links: \(manifest.totalEnrichedLinks)")
                for entry in manifest.entries {
                    print("  - \(entry.title) [\(entry.messageCount) msgs, top=\(entry.reachedTop)] -> \(entry.markdownRelativePath)")
                }
            }

        default:
            fputs("Unknown subcommand: \(cmd)\n", stderr)
            printUsage()
            exit(2)
        }
    }

    private static func resolveRootDir(from args: [String]) -> URL? {
        if let idx = args.firstIndex(of: "--root") {
            guard idx + 1 < args.count else { return nil }
            let val = args[idx + 1]
            guard !val.isEmpty, !val.hasPrefix("-") else { return nil }
            let expanded = (val as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        }
        return VaultSettingsStore().load().exportDirectoryURL
    }

    private static func printJSON<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(value) {
            print(String(decoding: data, as: UTF8.self))
        }
    }

    private static func printUsage() {
        print("""
        wechat-vault-cli — Local inspection & integrity audit CLI for WeChat Vault

        Usage:
          wechat-vault-cli status   [--root <dir>] [--json]
          wechat-vault-cli verify   [--root <dir>] [--fix-permissions] [--rebuild-manifest] [--json]
          wechat-vault-cli manifest [--root <dir>] [--rebuild-manifest] [--json]
          wechat-vault-cli --version
        """)
    }
}
