import Foundation

/// Public diagnostics contain categories and counts only, never raw errors or source paths.
public enum ScanFailure: String, Error, Codable, Sendable, CaseIterable {
    case cancelled, permissionDenied, sourceMissing, sourceChanged, malformedData
    case unsupportedFormat, databaseUnavailable, networkUnavailable, notLoggedIn, readFailed
    case saveFailed, cacheIncompatible, cacheUnreadable
    /// 读取超过 `ScanContext.stallLimit` 没有任何进展（常见：在等系统授权框），已停止等待（0.3.49）
    case timedOut

    public static func classify(_ error: Error) -> ScanFailure {
        if let failure = error as? ScanFailure { return failure }
        if error is CancellationError { return .cancelled }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain {
            if [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(ns.code) { return .permissionDenied }
            if [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(ns.code) { return .sourceMissing }
        }
        if ns.domain == NSPOSIXErrorDomain {
            if [Int(EACCES), Int(EPERM)].contains(ns.code) { return .permissionDenied }
            if ns.code == Int(ENOENT) { return .sourceMissing }
        }
        if ns.domain == NSURLErrorDomain { return .networkUnavailable }
        return .readFailed
    }
}

public enum ScanStage: String, Codable, Sendable {
    case discovering, reading, parsing, networking, aggregating, saving, finished, stopping, stopped
}

public struct ScanProgress: Sendable, Equatable {
    public let providerID: String
    public let stage: ScanStage
    public let elapsedSeconds: TimeInterval
    public let totalFiles: Int
    public let completedFiles: Int
    public let committedUnits: Int
    public let cacheHits: Int
    public let bytesDiscovered: Int
    public let bytesRead: Int
    public let malformedLines: Int
    public let warnings: [ScanFailure]
    public let failure: ScanFailure?
    public let cancellationRequested: Bool
}

/// One context per provider invocation. Its lock allows synchronous parsers and SQLite callbacks
/// to observe cancellation without hopping to an actor or retaining private source data.
public final class ScanContext: @unchecked Sendable {
    @TaskLocal public static var current: ScanContext?

    private let lock = NSLock()
    private let providerID: String
    private let startedAt = Date()
    private let onUpdate: (@Sendable (ScanProgress) -> Void)?
    private var stage: ScanStage = .discovering
    private var totalFiles = 0
    private var completedFiles = 0
    private var committedUnits = 0
    private var cacheHits = 0
    private var bytesDiscovered = 0
    private var bytesRead = 0
    private var malformedLines = 0
    private var warnings: [ScanFailure] = []
    private var failure: ScanFailure?
    private var cancellationRequested = false
    private var currentReadFailed = false
    private var lastUpdateAt = Date.distantPast
    private var lastProgressAt = Date()

    /// 一个工具的读取多久没有任何进展就算「无响应」（0.3.49，spec A4）。按「没进展」算、不按总时长：
    /// 首次读取几个 GB 的日志可以很久，但一直在动；卡住的读取（比如等一个没人点的钥匙串授权框）一点不动。
    public static let stallLimit: TimeInterval = 120

    /// 距最近一次进展（阶段变化、读过的字节、完成的文件、命中缓存……）过了多久
    public var secondsSinceProgress: TimeInterval {
        lock.withLock { Date().timeIntervalSince(lastProgressAt) }
    }

    /// 只记「还在动」，不触发界面刷新：给不报字节数的长操作用（如 SQLite 查询）
    public func touch() {
        lock.withLock { lastProgressAt = Date() }
    }

    public init(providerID: String, onUpdate: (@Sendable (ScanProgress) -> Void)? = nil) {
        self.providerID = providerID
        self.onUpdate = onUpdate
    }

    /// 同一来源里某一个文件（或某一项附加信息）这次读不了——没有读权限、读的时候被删了、压缩文件坏了：
    /// 记一条提醒、跳过它，它在账本里上次的数原样保留，其余照常读完入账。用户停止读取照常抛出。
    /// 0.3.49 验收前的版本让一个文件出错就整个来源判失败、后面的文件这一轮都不读。
    public static func skipUnreadableFile(_ error: Error) throws {
        try checkCancellation()
        let failure = ScanFailure.classify(error)
        if failure == .cancelled { throw error }
        current?.discardFailedUnit(asWarning: failure)
    }

    public static func checkCancellation() throws {
        if Task.isCancelled || current?.isCancellationRequested == true {
            current?.recordFailure(.cancelled)
            throw CancellationError()
        }
    }

    public var isCancellationRequested: Bool {
        lock.withLock { cancellationRequested }
    }

    /// A swallowed read error must not turn partial output into a complete cache entry.
    public var canCommitCurrentRead: Bool {
        lock.withLock { !cancellationRequested && !currentReadFailed }
    }

    public func cancel() {
        mutate(force: true) { cancellationRequested = true; stage = .stopping }
    }

    public func setStage(_ value: ScanStage) {
        mutate(force: true) { stage = value }
    }

    public func discoveredFile(byteCount: Int) {
        mutate { totalFiles += 1; bytesDiscovered += max(0, byteCount) }
    }

    public func beginFile() {
        mutate(force: true) { currentReadFailed = false; stage = .reading }
    }

    public func processedBytes(_ count: Int) {
        mutate { bytesRead += max(0, count) }
    }

    public func finishedFile() {
        mutate(force: true) { completedFiles += 1 }
    }

    /// A complete independent accounting transaction is now visible in the shared ledger.
    public func committedUnit() {
        mutate(force: true) { committedUnits += 1; stage = .aggregating }
    }

    public func cacheHit() {
        mutate { cacheHits += 1 }
    }

    /// 文件中间有一行坏了：这一行跳过、记一条提醒，其余行照常入账（见 `JSONLReader.forEachLine`）。
    /// 不拦入账——一行坏了就整份不入账，这份文件之后的用量就永远进不来。
    public func malformedLine() {
        mutate {
            malformedLines += 1
            if !warnings.contains(.malformedData) { warnings.append(.malformedData) }
        }
    }

    public func recordWarning(_ value: ScanFailure) {
        mutate(force: true) { if !warnings.contains(value) { warnings.append(value) } }
    }

    public func recordFailure(_ value: ScanFailure) {
        mutate(force: true) {
            currentReadFailed = true
            if failure == nil || value == .cancelled { failure = value }
            if value == .cancelled { cancellationRequested = true }
        }
    }

    /// A caller has discarded an entire independent transaction, not accepted partial rows.
    /// This permits unrelated transactions to continue while preserving a visible warning.
    /// Cancellation is never recoverable and remains latched for the rest of the invocation.
    public func discardFailedUnit(asWarning value: ScanFailure) {
        mutate(force: true) {
            guard !cancellationRequested, value != .cancelled else { return }
            if !warnings.contains(value) { warnings.append(value) }
            currentReadFailed = false
            failure = nil
        }
    }

    public func snapshot() -> ScanProgress {
        lock.withLock { snapshotLocked() }
    }

    private func snapshotLocked() -> ScanProgress {
        ScanProgress(providerID: providerID, stage: stage, elapsedSeconds: Date().timeIntervalSince(startedAt),
                     totalFiles: totalFiles, completedFiles: completedFiles, committedUnits: committedUnits, cacheHits: cacheHits,
                     bytesDiscovered: bytesDiscovered, bytesRead: bytesRead, malformedLines: malformedLines,
                     warnings: warnings, failure: failure, cancellationRequested: cancellationRequested)
    }

    private func mutate(force: Bool = false, _ body: () -> Void) {
        let value: ScanProgress? = lock.withLock {
            body()
            lastProgressAt = Date()
            guard force || Date().timeIntervalSince(lastUpdateAt) >= 0.1 else { return nil }
            lastUpdateAt = Date()
            return snapshotLocked()
        }
        if let value { onUpdate?(value) }
    }
}

/// A file snapshot deliberately does not retain the path. Only complete, unchanged input can
/// be recorded under this metadata; growing or replaced files remain eligible for another read.
public struct ScanFileSnapshot: Codable, Sendable, Equatable {
    public let mtime: Date
    public let size: Int
    private let fileNumber: UInt64?

    public static func capture(at url: URL) throws -> ScanFileSnapshot {
        try ScanContext.checkCancellation()
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let mtime = attributes[.modificationDate] as? Date,
                  let size = attributes[.size] as? NSNumber else { throw ScanFailure.readFailed }
            return ScanFileSnapshot(mtime: mtime, size: size.intValue,
                                    fileNumber: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value)
        } catch {
            let failure = ScanFailure.classify(error)
            ScanContext.current?.recordFailure(failure)
            throw failure
        }
    }

    public func verifyUnchanged(at url: URL) throws {
        let after = try Self.capture(at: url)
        guard self == after else {
            ScanContext.current?.recordFailure(.sourceChanged)
            throw ScanFailure.sourceChanged
        }
    }
}
