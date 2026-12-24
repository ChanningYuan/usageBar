import Foundation
import usageBarCore

/// Lightweight existence checks only: no log parsing, credentials, or configuration writes.
public enum ProviderPresence {
    public static func isPresent(_ providerID: String) -> Bool {
        let home = UsageRuntime.sourceHomeDirectory
        let paths: [String]
        let apps: [String]
        switch providerID {
        case "claude-code": paths = [".claude/projects"]; apps = []
        case "cowork": paths = ["Library/Application Support/Claude/local-agent-mode-sessions"]; apps = ["Claude.app"]
        case "qoder-cli": paths = [".qoder/projects", ".qoder/logs/sessions"]; apps = []
        case "qoder-ide": paths = ["Library/Application Support/Qoder"]; apps = ["Qoder.app"]
        case "qwen-work": paths = [".qwenworkcn"]; apps = ["QwenWorkCN.app"]
        case "doubao-work": paths = ["Library/Application Support/DoubaoWork"]; apps = ["DoubaoWork.app"]
        case "codex": paths = [".codex/sessions", ".codex/archived_sessions"]; apps = ["Codex.app", "ChatGPT.app"]
        case "workbuddy": paths = [".workbuddy/projects"]; apps = ["WorkBuddy.app"]
        case "opencode": paths = [".local/share/opencode"]; apps = ["OpenCode.app"]
        case "dsh": paths = [".dsh/sessions"]; apps = []
        case "pi": return FileManager.default.fileExists(atPath: PiProvider.sessionsDirectory.path)
        case "antigravity":
            paths = AntigravityConversation.roots.map { $0 + "/conversations" }
            apps = ["Antigravity.app"]
        default: return false
        }
        let fm = FileManager.default
        if paths.contains(where: { fm.fileExists(atPath: home.appendingPathComponent($0).path) }) { return true }
        // Synthetic homes must not pick up real installed apps and fabricate a detected source.
        let realHome = fm.homeDirectoryForCurrentUser.standardizedFileURL
        let appRoot = home.standardizedFileURL == realHome
            ? URL(fileURLWithPath: "/Applications") : home.appendingPathComponent("Applications")
        return apps.contains { fm.fileExists(atPath: appRoot.appendingPathComponent($0).path) }
    }
}
