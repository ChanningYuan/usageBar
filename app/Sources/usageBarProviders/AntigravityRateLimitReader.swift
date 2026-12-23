import Foundation
import usageBarCore

/// 反重力额度：运行官方命令 `agy usage --json`（agy 1.5.22 起提供），登录由 agy 自己管，usageBar 不碰凭证。
///
/// 为什么不直接问反重力的本机服务或 Google 接口：那条路要拿它内部的校验串或用户的 Google 登录，
/// Google 的条款限制第三方这么用，竞品 CodexBar 也已改走这条官方命令。
///
/// ⚠️ 先查版本再跑：老版本不认识 `usage`，会当成普通启动、进入交互界面甚至弹浏览器登录。
/// 只装了桌面版、没有 `agy` 命令的用户查不到额度，用量不受影响。
public struct AntigravityRateLimitReader: Sendable {
    public static let providerId = "antigravity"
    static let minimumVersion = [1, 5, 22]

    private let binaries: [String]
    private let timeout: TimeInterval

    public init() {
        let home = UsageRuntime.sourceHomeDirectory.path
        self.init(binaries: ["\(home)/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"], timeout: 60)
    }

    init(binaries: [String], timeout: TimeInterval) {
        self.binaries = binaries
        self.timeout = timeout
    }

    public func read(now: Date = Date()) async -> RateLimitSnapshot {
        await Task.detached(priority: .utility) { readBlocking(now: now) }.value
    }

    func readBlocking(now: Date) -> RateLimitSnapshot {
        guard let binary = binaries.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return Self.fail(.binaryNotFound, now: now)
        }
        guard let version = Self.run(binary, ["--version"], timeout: 10), version.status == 0 else {
            return Self.fail(.network, now: now)
        }
        guard Self.isSupported(version: version.output) else { return Self.fail(.versionTooOld, now: now) }
        guard let result = Self.run(binary, ["usage", "--json"], timeout: timeout) else {
            return Self.fail(.network, now: now)
        }
        return Self.snapshot(output: result.output, now: now)
    }

    static func fail(_ error: RateLimitError, now: Date) -> RateLimitSnapshot {
        RateLimitSnapshot(providerId: providerId, windows: [], capturedAt: now, error: error,
                          sourceLabel: "Antigravity")
    }

    // MARK: - 解析（纯函数，可测）

    static func isSupported(version text: String) -> Bool {
        guard let range = text.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression) else { return false }
        let parts = text[range].split(separator: ".").compactMap { Int($0) }
        return !parts.lexicographicallyPrecedes(minimumVersion)
    }

    static func snapshot(output: String, now: Date) -> RateLimitSnapshot {
        let lower = output.lowercased()
        if lower.contains("select login method") || lower.contains("not logged into antigravity") {
            return fail(.notLoggedIn, now: now)
        }
        guard let start = output.firstIndex(of: "{"),
              let root = try? JSONSerialization.jsonObject(with: Data(output[start...].utf8)) as? [String: Any]
        else { return fail(.network, now: now) }
        let data = (root["command"] as? [String: Any])?["data"] as? [String: Any] ?? root
        var windows: [RateLimitWindow] = []
        for group in data["groups"] as? [[String: Any]] ?? [] {
            let name = shortName(group["name"] as? String ?? "")
            let found = (group["buckets"] as? [[String: Any]] ?? []).compactMap { window($0, group: name) }
            windows += found.sorted { ($0.windowMinutes ?? .max) < ($1.windowMinutes ?? .max) }
        }
        guard !windows.isEmpty else { return fail(.noQuotaData, now: now) }
        return RateLimitSnapshot(providerId: providerId, windows: windows, capturedAt: now,
                                 sourceLabel: "Antigravity")
    }

    private static func window(_ bucket: [String: Any], group: String) -> RateLimitWindow? {
        // 停用的、没给剩余比例的不显示：当成 0% 或 100% 都是编的
        guard bucket["disabled"] as? Bool != true,
              let left = (bucket["remaining_fraction"] ?? bucket["remainingFraction"]) as? NSNumber,
              (0...1).contains(left.doubleValue) else { return nil }
        let id = bucket["id"] as? String ?? ""
        let span = bucket["window"] as? String ?? ""
        let minutes: Int? = span == "weekly" || id.hasSuffix("weekly") ? 10_080
            : span == "5h" || id.hasSuffix("5h") ? 300 : nil
        let label = minutes.map { RateLimitWindow.label(forWindowMinutes: $0) } ?? span
        let reset = CodexRateLimitReader.epochDate(bucket["reset_time"] ?? bucket["resetTime"])
        return RateLimitWindow(kind: "antigravity_" + (id.isEmpty ? "\(group)_\(span)" : id),
                               label: "\(group) \(label)".trimmingCharacters(in: .whitespaces),
                               windowMinutes: minutes, usedPercent: (1 - left.doubleValue) * 100,
                               resetsAt: reset.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil })
    }

    /// "Gemini Models" → "Gemini"；"Claude and GPT models" → "Claude/GPT"
    static func shortName(_ name: String) -> String {
        name.replacingOccurrences(of: #"\s+models?$"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: " and ", with: "/")
    }

    // MARK: - 运行 agy

    /// 在一个用完即删的空目录里运行；输出写文件（最多读 1 MB），输入关闭，挡住它自动更新和弹浏览器。
    /// 超时返回 nil。
    static func run(_ binary: String, _ arguments: [String], timeout: TimeInterval) -> (status: Int32, output: String)? {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("usagebar-agy-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: dir) }
        do {
            let shims = dir.appendingPathComponent("bin"), work = dir.appendingPathComponent("work")
            for d in [shims, work] {
                try fm.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            let open = shims.appendingPathComponent("open")
            try Data("#!/bin/sh\nexit 1\n".utf8).write(to: open)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: open.path)
            let outURL = dir.appendingPathComponent("out")
            fm.createFile(atPath: outURL.path, contents: nil)
            let out = try FileHandle(forWritingTo: outURL)
            defer { try? out.close() }

            let p = Process()
            p.executableURL = URL(fileURLWithPath: binary)
            p.arguments = arguments
            p.currentDirectoryURL = work
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "\(shims.path):\(env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")"
            env["BROWSER"] = open.path
            env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
            p.environment = env
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = out
            p.standardError = out
            try p.run()
            let deadline = Date().addingTimeInterval(timeout)
            while p.isRunning && Date() < deadline { usleep(50_000) }
            if p.isRunning {
                p.terminate()
                usleep(500_000)
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
                return nil
            }
            let handle = try FileHandle(forReadingFrom: outURL)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: 1 << 20) ?? Data()
            return (p.terminationStatus, String(decoding: data, as: UTF8.self))
        } catch {
            return nil
        }
    }
}
