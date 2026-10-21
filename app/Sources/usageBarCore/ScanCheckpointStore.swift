import Foundation
import CryptoKit

/// Completed parse output, separate from the historical ledger. A damaged checkpoint only
/// causes its source to be reread; it can never delete or replace confirmed usage history.
///
/// 解析结果按读之前取的文件状态（修改时间 + 大小 + 文件编号）存取：读的过程中文件被写了，下一轮状态对不上
/// 自然重读，不用在这里校验、更不能因此让整次读取失败（0.3.49，见 `JSONLReader.forEachLine`）。
/// 存不进去只是下次多读一遍，记一条提醒、不影响本次读取。
public struct ScanCheckpointStore: Sendable {
    private let directory: URL?

    public init(directory: URL?) { self.directory = directory }

    private struct Envelope<Value: Codable>: Codable {
        let version: Int
        let snapshot: ScanFileSnapshot
        let value: Value
    }

    private func location(kind: String, source: URL) -> URL? {
        guard let directory else { return nil }
        let key = kind + "\u{0}" + source.standardizedFileURL.path
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(hash + ".json")
    }

    public func load<Value: Codable>(kind: String, source: URL, snapshot: ScanFileSnapshot,
                                     version: Int, as type: Value.Type) throws -> Value? {
        try ScanContext.checkCancellation()
        guard let url = location(kind: kind, source: source) else { return nil }
        do {
            let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
            try ScanContext.checkCancellation()
            let envelope = try JSONDecoder().decode(Envelope<Value>.self, from: bytes)
            try ScanContext.checkCancellation()
            guard envelope.version == version, envelope.snapshot == snapshot else { return nil }
            ScanContext.current?.cacheHit()
            return envelope.value
        } catch {
            let failure = ScanFailure.classify(error)
            if failure == .cancelled { throw failure }
            if failure != .sourceMissing { ScanContext.current?.recordWarning(.cacheUnreadable) }
            return nil
        }
    }

    public func save<Value: Codable>(_ value: Value, kind: String, source: URL,
                                     snapshot: ScanFileSnapshot, version: Int) throws {
        try ScanContext.checkCancellation()
        // 这次读取里有错被吞掉了（读了一半）：别把半成品存成解析结果
        if let context = ScanContext.current, !context.canCommitCurrentRead { return }
        guard let url = location(kind: kind, source: source), let directory else { return }
        let bytes: Data
        do { bytes = try JSONEncoder().encode(Envelope(version: version, snapshot: snapshot, value: value)) }
        catch { ScanContext.current?.recordWarning(.saveFailed); return }
        try ScanContext.checkCancellation()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            try bytes.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            ScanContext.current?.recordWarning(.saveFailed)
        }
    }
}
