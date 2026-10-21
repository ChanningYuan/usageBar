import Foundation
import CZstd

/// JSONL 流式读取辅助。
///
/// 用法：
/// ```swift
/// try JSONLReader.forEachLine(at: url) { obj in
///     guard let ts = obj["timestamp"] as? String else { return }
///     // ...
/// }
/// ```
public enum JSONLReader {

    /// 逐行读 JSONL 文件，把每行 parse 成 `[String: Any]` 后回调。
    /// 纯解析时跳过损坏行；生产扫描会在读完文件后报告不完整，禁止部分结果覆盖历史。
    /// IO、源文件变动和停止请求必须向上传递。
    ///
    /// `lineNeedle`：字节级预筛子串（0709 spec R3）。非 nil 时，不匹配的行不进入业务回调。
    /// 无 ScanContext 的纯解析可同时跳过 JSON 校验；生产扫描仍校验整份文件，以免把截断后
    /// 丢失关键词的损坏行误认为无关内容。性能基线必须测生产上下文，不可只测纯解析。
    /// ⚠️ 判据必须满足「目标行必然包含该子串」：只允许误放行（内容里恰好含关键字 → 多解析一行，
    /// 由回调里的结构 guard 兜住，不影响口径），**绝不允许漏掉目标行**。对拍单测锁此不变量。
    public static func forEachLine(
        at url: URL,
        lineNeedle: String? = nil,
        body: (_ obj: [String: Any]) throws -> Void
    ) throws {
        let needle: [UInt8] = lineNeedle.map { Array($0.utf8) } ?? []
        let validatesSkippedLines = ScanContext.current != nil
        try forEachLineBytes(at: url) { line in
            let matches = needle.isEmpty || (line.count >= needle.count && needle.withUnsafeBytes { np in
                memmem(line.baseAddress!, line.count, np.baseAddress!, needle.count) != nil
            })
            // A malformed usage record can lose its needle through truncation.
            guard matches || validatesSkippedLines else { return }
            let slice = Data(line)
            if let obj = try? JSONSerialization.jsonObject(with: slice) as? [String: Any] {
                if matches { try body(obj) }
            } else {
                ScanContext.current?.malformedLine()
            }
        }
    }

    /// Raw, nonempty line bytes, excluding only LF. In particular CR, spacing, key order,
    /// and a final line without LF are preserved for consumers with existing byte identities.
    /// Traversal does not build an array of every line before its first cancellation check.
    public static func forEachRawLine(at url: URL, body: (_ line: Data) throws -> Void) throws {
        try forEachLineBytes(at: url) { line in try body(Data(line)) }
    }

    /// Decode every line once, with a lazy check against that same line's original bytes.
    /// Two consumers can preserve different literal-prefilter semantics without decoding
    /// the whole file twice. The byte predicate is valid only during this synchronous call.
    public static func forEachDecodedLine(
        at url: URL,
        body: (_ obj: [String: Any], _ rawLineContains: (String) -> Bool) throws -> Void
    ) throws {
        try forEachLineBytes(at: url) { line in
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
                ScanContext.current?.malformedLine()
                return
            }
            try body(obj) { needle in
                let bytes = Array(needle.utf8)
                guard !bytes.isEmpty else { return true }
                return line.count >= bytes.count && bytes.withUnsafeBytes { np in
                    memmem(line.baseAddress!, line.count, np.baseAddress!, bytes.count) != nil
                }
            }
        }
    }

    private static func forEachLineBytes(
        at url: URL,
        body: (_ line: UnsafeRawBufferPointer) throws -> Void
    ) throws {
        try ScanContext.checkCancellation()
        let context = ScanContext.current
        context?.beginFile()
        let malformedBefore = context?.snapshot().malformedLines ?? 0
        do {
        let before = try ScanFileSnapshot.capture(at: url)
        if url.pathExtension == "zst" {
            context?.setStage(.parsing)
            try forEachZstdLineBytes(at: url, context: context, body: body)
        } else {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        context?.setStage(.parsing)
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            func handle(_ start: Int, _ len: Int) throws {
                try ScanContext.checkCancellation()
                guard len > 0 else { return }
                try body(UnsafeRawBufferPointer(start: base.advanced(by: start), count: len))
            }

            var lineStart = 0
            var reportedBytes = 0
            for i in 0..<data.count {
                if i - reportedBytes >= 65_536 {
                    try ScanContext.checkCancellation()
                    context?.processedBytes(i - reportedBytes)
                    reportedBytes = i
                }
                if bytes[i] == 0x0A {  // '\n'
                    try handle(lineStart, i - lineStart)
                    lineStart = i + 1
                }
            }
            // 尾行无换行
            try handle(lineStart, data.count - lineStart)
            context?.processedBytes(data.count - reportedBytes)
        }
        }
        try before.verifyUnchanged(at: url)
        // Do not change standalone parser semantics. Production scans always carry a
        // context; failing before returning prevents later files from resetting the
        // current-file guard and accidentally committing a tainted combined result.
        if let context, context.snapshot().malformedLines > malformedBefore { throw ScanFailure.malformedData }
        context?.finishedFile()
        } catch let stop as StopReading {
            throw stop   // 调用方读够了主动停，不算读取失败
        } catch {
            let failure = ScanFailure.classify(error)
            ScanContext.current?.recordFailure(failure)
            throw failure
        }
    }

    /// 回调里抛它 = 提前停（只读文件头几行时用，压缩文件不必整份解压）。调用方用 `try?` 吞掉即可。
    public struct StopReading: Error { public init() {} }

    /// 压缩文件坏了或没写完（最后一帧不完整）。调用方应当成「这次读不了」，别拿读了一半的数入账。
    public struct CorruptCompressedFile: Error {}

    /// `.jsonl.zst`（zstd 压缩的 JSONL）：Codex 桌面版 2026-10-16 起把旧对话日志压成这样（本机 209 个，
    /// 压缩后 474 MB、解压后 1.46 GB）。边解压边按行交出，不把整份解压结果放进内存；
    /// 预筛 / 解析 / 回调与未压缩文件完全一致（v0.3.48）。进度按读过的压缩字节算，与发现阶段的文件大小同一口径。
    private static func forEachZstdLineBytes(
        at url: URL, context: ScanContext?, body: (_ line: UnsafeRawBufferPointer) throws -> Void
    ) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let dctx = ZSTD_createDCtx() else { throw CorruptCompressedFile() }
        defer { ZSTD_freeDCtx(dctx) }

        var out = [UInt8](repeating: 0, count: ZSTD_DStreamOutSize())
        var pending: [UInt8] = []
        var searchFrom = 0          // pending 里已确认没有换行的前缀长度（长行跨很多块时不重复扫）
        var lastResult = 0          // 0 = 一帧刚好解完；非 0 = 帧还没完

        func emit(_ line: ArraySlice<UInt8>) throws {
            try ScanContext.checkCancellation()
            guard !line.isEmpty else { return }
            try line.withUnsafeBytes { try body($0) }
        }
        /// 解一次，把新吐出的字节按换行切给回调；返回这次吐出了多少
        func decodeStep(_ input: inout ZSTD_inBuffer) throws -> Int {
            let produced = try out.withUnsafeMutableBytes { ob -> Int in
                var output = ZSTD_outBuffer(dst: ob.baseAddress, size: ob.count, pos: 0)
                let rc = ZSTD_decompressStream(dctx, &output, &input)
                if ZSTD_isError(rc) != 0 { throw CorruptCompressedFile() }
                lastResult = rc
                return output.pos
            }
            guard produced > 0 else { return 0 }
            pending.append(contentsOf: out[0..<produced])
            var lineStart = 0
            var i = searchFrom
            while i < pending.count {
                if pending[i] == 0x0A {
                    try emit(pending[lineStart..<i])
                    lineStart = i + 1
                }
                i += 1
            }
            pending.removeSubrange(0..<lineStart)
            searchFrom = pending.count
            return produced
        }

        while let chunk = try file.read(upToCount: ZSTD_DStreamInSize()), !chunk.isEmpty {
            try ScanContext.checkCancellation()
            try chunk.withUnsafeBytes { raw in
                var input = ZSTD_inBuffer(src: raw.baseAddress, size: raw.count, pos: 0)
                while input.pos < input.size { _ = try decodeStep(&input) }
            }
            context?.processedBytes(chunk.count)
        }
        // 输入读完时解码器里可能还压着没吐出的内容（上一次输出缓冲恰好写满），吐干净再判断帧是否完整
        while lastResult != 0 {
            var input = ZSTD_inBuffer(src: nil, size: 0, pos: 0)
            guard try decodeStep(&input) > 0 else { break }
        }
        guard lastResult == 0 else { throw CorruptCompressedFile() }   // 文件在压缩途中被读到：这次不算
        try emit(pending[...])                                         // 尾行无换行
    }

    /// 对 glob 路径下所有 jsonl 文件逐行遍历。
    public static func forEachLine(
        atFiles urls: [URL],
        lineNeedle: String? = nil,
        body: (_ obj: [String: Any]) throws -> Void
    ) throws {
        for url in urls {
            try ScanContext.checkCancellation()
            try forEachLine(at: url, lineNeedle: lineNeedle, body: body)
        }
    }

    /// 简单的递归 find 实现：在 root 目录下找所有匹配 `predicate` 的文件。
    ///
    /// `includeHidden`：是否进入隐藏目录/文件。默认 false（跳过 `.xxx`）。
    /// Cowork 的 transcript 嵌在 `local_xxx/.claude/projects/...` 的隐藏 `.claude` 目录下，
    /// 必须传 true，否则枚举器不会下钻到 `.claude` 里，一个文件都找不到。
    public static func findFiles(
        under root: URL,
        includeHidden: Bool = false,
        where predicate: (URL) -> Bool
    ) throws -> [URL] {
        try ScanContext.checkCancellation()
        ScanContext.current?.setStage(.discovering)
        do {
        // An absent optional source is normal; permission errors are not an empty directory.
        do { _ = try FileManager.default.attributesOfItem(atPath: root.path) }
        catch {
            if ScanFailure.classify(error) == .sourceMissing { return [] }
            throw error
        }
        let options: FileManager.DirectoryEnumerationOptions = includeHidden ? [] : [.skipsHiddenFiles]
        var enumerationFailure: ScanFailure?
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: options,
            errorHandler: { _, error in
                enumerationFailure = ScanFailure.classify(error)
                return false
            }
        ) else { throw ScanFailure.readFailed }
        var out: [URL] = []
        for case let url as URL in enumerator {
            try ScanContext.checkCancellation()
            if predicate(url) {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values.isRegularFile == true else { continue }
                out.append(url)
                ScanContext.current?.discoveredFile(byteCount: values.fileSize ?? 0)
            }
        }
        if let enumerationFailure { throw enumerationFailure }
        return out
        } catch {
            let failure = ScanFailure.classify(error)
            ScanContext.current?.recordFailure(failure)
            throw failure
        }
    }
}

/// ISO 8601 时间戳解析（兼容 `Z` 和 `+00:00` 后缀）。
/// ISO8601DateFormatter 在 macOS 10.12+ 是线程安全的，用 nonisolated(unsafe) 标注。
public enum ISODateParser {
    nonisolated(unsafe) private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    nonisolated(unsafe) private static let formatterNoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    public static func parse(_ s: String) -> Date? {
        if let d = formatter.date(from: s) { return d }
        if let d = formatterNoFrac.date(from: s) { return d }
        return nil
    }
}
