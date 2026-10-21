import Foundation
import CryptoKit

/// Completed parse output, separate from the historical ledger. A damaged checkpoint only
/// causes its source to be reread; it can never delete or replace confirmed usage history.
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
            try snapshot.verifyUnchanged(at: source)
            ScanContext.current?.cacheHit()
            return envelope.value
        } catch {
            let failure = ScanFailure.classify(error)
            if failure == .cancelled || failure == .sourceChanged { throw failure }
            if failure != .sourceMissing { ScanContext.current?.recordWarning(.cacheUnreadable) }
            return nil
        }
    }

    public func save<Value: Codable>(_ value: Value, kind: String, source: URL,
                                     snapshot: ScanFileSnapshot, version: Int) throws {
        try ScanContext.checkCancellation()
        if let context = ScanContext.current, !context.canCommitCurrentRead {
            throw context.snapshot().failure ?? ScanFailure.readFailed
        }
        guard let url = location(kind: kind, source: source), let directory else { return }
        // No write is attempted until the entire input has been parsed and remains unchanged.
        try snapshot.verifyUnchanged(at: source)
        let bytes: Data
        do { bytes = try JSONEncoder().encode(Envelope(version: version, snapshot: snapshot, value: value)) }
        catch { ScanContext.current?.recordWarning(.saveFailed); return }
        try ScanContext.checkCancellation()
        try snapshot.verifyUnchanged(at: source)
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
