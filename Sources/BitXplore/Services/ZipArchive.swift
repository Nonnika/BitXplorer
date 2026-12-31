import Compression
import Foundation

/// 只读浏览 zip：把 `/a/b.zip/sub/` 这种“穿过 zip 文件”的虚拟路径映射到包内条目。
/// 直接解析中央目录（含 ZIP64），不解压整包；打开包内文件时只解出该条目到临时目录。
enum ZipArchive {
    /// 中央目录里的一条条目记录；字段均保持磁盘原始值，不预解码名字与时间
    struct Entry {
        let name: String
        let method: Int
        let flags: Int
        let compressedSize: Int
        let size: Int
        let localHeaderOffset: Int
        let dosTime: Int
        let dosDate: Int

        /// 惰性转换：中央目录解析时不再为每个条目（包括未展示的）构造 Date
        var date: Date? { ZipArchive.dosDate(time: dosTime, date: dosDate) }
    }

    /// 解析/解压/写入过程中的失败原因；`writeFailed` 携带外部 zip 进程的退出码
    enum ZipError: Error, Equatable { case malformed, encrypted, unsupportedMethod(Int), writeFailed(Int32) }

    /// 中央目录解析结果缓存：按 (zip 路径, mtime, size) 失效
    private final class EntriesBox: NSObject {
        let entries: [Entry]
        init(_ entries: [Entry]) { self.entries = entries }
    }

    // NSCache 本身线程安全；Swift 6 并发检查需要显式声明
    private nonisolated(unsafe) static let entriesCache: NSCache<NSString, EntriesBox> = {
        let cache = NSCache<NSString, EntriesBox>()
        cache.countLimit = 32
        return cache
    }()

    /// 已解出到临时目录的文件/目录：按 (zip 路径, mtime, size, inner) 复用
    private nonisolated(unsafe) static let extractCache: NSCache<NSString, NSURL> = {
        let cache = NSCache<NSString, NSURL>()
        cache.countLimit = 128
        return cache
    }()

    /// 是否 .zip 扩展名（只按后缀判断，不检查文件是否存在）
    static func isZip(_ url: URL) -> Bool { url.pathExtension.lowercased() == "zip" }

    /// 路径中第一个真实存在的 .zip 文件及其包内路径（"" 表示 zip 根目录）；普通路径返回 nil
    static func split(_ url: URL) -> (zip: URL, inner: String)? {
        let parts = url.standardizedFileURL.pathComponents
        guard parts.contains(where: { $0.lowercased().hasSuffix(".zip") }) else { return nil }
        var path = URL(fileURLWithPath: "/")
        for (i, part) in parts.enumerated().dropFirst() {
            path.appendPathComponent(part)
            var isDir: ObjCBool = false
            if isZip(path), FileManager.default.fileExists(atPath: path.path, isDirectory: &isDir), !isDir.boolValue {
                return (path, parts[(i + 1)...].joined(separator: "/"))
            }
        }
        return nil
    }

    /// 列出包内某目录的直接子项。zip 常省略目录条目，所以目录从文件路径前缀推导
    static func list(zip: URL, inner: String, showHidden: Bool) throws -> [FileItem] {
        let prefix = inner.isEmpty ? "" : inner + "/"
        var children: [String: FileItem] = [:]
        for entry in try entries(of: zip) where entry.name.hasPrefix(prefix) {
            let rest = entry.name.dropFirst(prefix.count)
            guard let first = rest.split(separator: "/").first.map(String.init) else { continue }
            if !showHidden && (first.hasPrefix(".") || first == "__MACOSX") { continue }
            let isDir = rest.count > first.count  // 后面还有 "/"：是目录
            let url = zip.appendingPathComponent(prefix + first, isDirectory: isDir)
            if isDir {
                if children[first] == nil {
                    children[first] = FileItem(url: url,
                                               isDirectory: true,
                                               size: nil,
                                               modificationDate: entry.date)
                }
            } else {
                children[first] = FileItem(url: url,
                                           isDirectory: false,
                                           size: Int64(entry.size),
                                           modificationDate: entry.date)
            }
        }
        return Array(children.values)
    }

    /// 解出包内文件或整个目录到临时目录，返回其 URL（同一 zip 版本与条目的结果会复用）
    static func extract(zip: URL, inner: String) throws -> URL {
        let key = fingerprint(of: zip).map { "\(zip.path)|\($0)|\(inner)" as NSString }
        if let key, let hit = extractCache.object(forKey: key) {
            let url = hit as URL
            if FileManager.default.fileExists(atPath: url.path) { return url }
            extractCache.removeObject(forKey: key)
        }

        let all = try entries(of: zip)
        let handle = try FileHandle(forReadingFrom: zip)
        defer { try? handle.close() }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BitXplore-zip/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent((inner as NSString).lastPathComponent)

        if let entry = all.first(where: { $0.name == inner }) {
            try writeContents(of: entry, handle: handle, to: dest)
            if let key { extractCache.setObject(dest as NSURL, forKey: key) }
            pruneExtracted(keeping: dir)
            return dest
        }

        // 目录：解出所有以 inner/ 开头的条目
        let prefix = inner + "/"
        let children = all.filter { $0.name.hasPrefix(prefix) }
        guard !children.isEmpty else { throw ZipError.malformed }
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        for entry in children {
            let rel = String(entry.name.dropFirst(prefix.count))
            // zip slip：条目名不可信，含 .. 的跳过，防止写到目标目录之外
            guard !rel.isEmpty, !rel.split(separator: "/").contains("..") else { continue }
            let target = dest.appendingPathComponent(rel)
            if entry.name.hasSuffix("/") {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            } else {
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try writeContents(of: entry, handle: handle, to: target)
            }
        }
        if let key { extractCache.setObject(dest as NSURL, forKey: key) }
        pruneExtracted(keeping: dir)
        return dest
    }

    /// zip 文件身份指纹（mtime + size）：文件被改写后缓存自动失效
    private static func fingerprint(of zip: URL) -> String? {
        guard let values = try? zip.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let date = values.contentModificationDate, let size = values.fileSize else { return nil }
        return "\(Int(date.timeIntervalSince1970 * 1_000_000_000)):\(size)"
    }

    /// 机会性清理 24 小时前的临时解出目录，避免 BitXplore-zip 无限增长
    private static func pruneExtracted(keeping current: URL) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("BitXplore-zip", isDirectory: true)
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])
        else { return }
        let cutoff = Date(timeIntervalSinceNow: -24 * 3600)
        for dir in dirs where dir.path != current.path {
            let created = (try? dir.resourceValues(forKeys: [.creationDateKey]))?.creationDate
            if let created, created < cutoff { try? fm.removeItem(at: dir) }
        }
    }

    /// 把磁盘上的文件/文件夹加入压缩包的 inner 目录（同名条目被替换）。
    /// 写 zip 交给系统自带的 /usr/bin/zip：先按包内路径在临时目录摆好，再在该目录下执行 zip -r
    static func add(_ urls: [URL], to zip: URL, inner: String) throws {
        let stage = FileManager.default.temporaryDirectory
            .appendingPathComponent("BitXplore-zip-add/\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stage) }
        let base = inner.isEmpty ? stage : stage.appendingPathComponent(inner, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

        var paths: [String] = []
        for url in urls {
            try FileManager.default.copyItem(at: url, to: base.appendingPathComponent(url.lastPathComponent))
            paths.append(inner.isEmpty ? url.lastPathComponent : inner + "/" + url.lastPathComponent)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = stage
        // -y 保留符号链接本身；-- 之后都是文件名（防止以 - 开头的名字被当成选项）
        process.arguments = ["-r", "-y", "-q", zip.path, "--"] + paths
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ZipError.writeFailed(process.terminationStatus) }
        // zip 被改写：旧的中央目录缓存与已解出结果全部失效
        entriesCache.removeAllObjects()
        extractCache.removeAllObjects()
    }

    /// 读取并解压单个条目，流式写到目标文件（不再整块读进内存）
    private static func writeContents(of entry: Entry, handle: FileHandle, to dest: URL) throws {
        guard entry.flags & 1 == 0 else { throw ZipError.encrypted }
        try handle.seek(toOffset: UInt64(entry.localHeaderOffset))
        let header = try handle.read(upToCount: 30) ?? Data()
        guard try le(header, 0, 4) == 0x04034b50 else { throw ZipError.malformed }
        let dataStart = entry.localHeaderOffset + 30 + (try le(header, 26, 2)) + (try le(header, 28, 2))
        try handle.seek(toOffset: UInt64(dataStart))

        guard FileManager.default.createFile(atPath: dest.path, contents: nil) else {
            throw ZipError.writeFailed(-1)
        }
        let output = try FileHandle(forWritingTo: dest)
        defer { try? output.close() }

        switch entry.method {
        case 0:
            try copyChunks(from: handle, count: entry.compressedSize, to: output)
        case 8 where entry.size == 0:  // 空文件
            break
        case 8:
            try inflate(from: handle, compressedSize: entry.compressedSize, expectedSize: entry.size, to: output)
        default:
            throw ZipError.unsupportedMethod(entry.method)
        }
    }

    /// stored（不压缩）条目：按固定块从输入移到输出，不整块进内存
    private static func copyChunks(from input: FileHandle, count: Int, to output: FileHandle) throws {
        var remaining = count
        let chunkSize = 64 * 1024
        while remaining > 0 {
            guard let chunk = try input.read(upToCount: min(remaining, chunkSize)), !chunk.isEmpty else {
                throw ZipError.malformed
            }
            try output.write(contentsOf: chunk)
            remaining -= chunk.count
        }
    }

    /// deflate：Compression 的 ZLIB 即原始 DEFLATE；用 stream 边解边写盘，内存只占固定块
    private static func inflate(from input: FileHandle,
                                compressedSize: Int,
                                expectedSize: Int,
                                to output: FileHandle) throws {
        let chunkSize = 64 * 1024
        let dummyDst = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        let dummySrc = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummyDst.deallocate(); dummySrc.deallocate() }
        var stream = compression_stream(dst_ptr: dummyDst,
                                        dst_size: 0,
                                        src_ptr: UnsafePointer(dummySrc),
                                        src_size: 0,
                                        state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK
        else { throw ZipError.malformed }
        defer { compression_stream_destroy(&stream) }

        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        let srcBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { dstBuffer.deallocate(); srcBuffer.deallocate() }

        var remaining = compressedSize
        var written = 0
        func refill() throws {
            let want = min(remaining, chunkSize)
            guard want > 0 else { return }
            guard let data = try input.read(upToCount: want), data.count == want else { throw ZipError.malformed }
            remaining -= want
            data.copyBytes(to: srcBuffer, count: want)
            stream.src_ptr = UnsafePointer(srcBuffer)
            stream.src_size = want
        }
        try refill()

        var finished = false
        var stalledFinalize = 0
        while !finished {
            stream.dst_ptr = dstBuffer
            stream.dst_size = chunkSize
            let finalizing = remaining == 0 && stream.src_size == 0
            let status = compression_stream_process(&stream,
                                                     finalizing ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
            let produced = chunkSize - stream.dst_size
            if produced > 0 {
                try output.write(contentsOf: Data(bytes: dstBuffer, count: produced))
                written += produced
            }
            switch status {
            case COMPRESSION_STATUS_END:
                finished = true
            case COMPRESSION_STATUS_OK:
                if stream.src_size == 0 && remaining > 0 {
                    try refill()
                    stalledFinalize = 0
                } else if finalizing && produced == 0 {
                    stalledFinalize += 1
                    if stalledFinalize > 2 { throw ZipError.malformed }  // 防损坏数据导致死循环
                }
            default:
                throw ZipError.malformed
            }
        }
        guard written == expectedSize else { throw ZipError.malformed }
    }

    // MARK: - 中央目录解析（输入不可信：所有读取都做越界检查）

    /// 读取整个包的条目表；结果按 zip 文件指纹缓存，供 list/extract 复用
    static func entries(of zip: URL) throws -> [Entry] {
        let key = fingerprint(of: zip).map { "\(zip.path)|\($0)" as NSString }
        if let key, let hit = entriesCache.object(forKey: key) { return hit.entries }
        let parsed = try parseEntries(of: zip)
        if let key { entriesCache.setObject(EntriesBox(parsed), forKey: key) }
        return parsed
    }

    /// 从 EOCD 反查中央目录并逐条解析（含 ZIP64 扩展字段），任何越界都抛 malformed
    private static func parseEntries(of zip: URL) throws -> [Entry] {
        let handle = try FileHandle(forReadingFrom: zip)
        defer { try? handle.close() }
        let fileSize = Int(try handle.seekToEnd())

        // EOCD 在文件尾部，后面最多跟 65535 字节注释
        let tailSize = min(fileSize, 22 + 65535)
        try handle.seek(toOffset: UInt64(fileSize - tailSize))
        let tail = try handle.read(upToCount: tailSize) ?? Data()
        guard tail.count >= 22,
              let eocd = try stride(from: tail.count - 22, through: 0, by: -1)
              .first(where: { try le(tail, $0, 4) == 0x06054b50 })
        else { throw ZipError.malformed }

        var count = try le(tail, eocd + 10, 2)
        var cdSize = try le(tail, eocd + 12, 4)
        var cdOffset = try le(tail, eocd + 16, 4)

        // ZIP64：定位器紧挨在 EOCD 之前
        if count == 0xFFFF || cdSize == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF {
            let locator = eocd - 20
            guard locator >= 0, try le(tail, locator, 4) == 0x07064b50 else { throw ZipError.malformed }
            try handle.seek(toOffset: UInt64(try le(tail, locator + 8, 8)))
            let z64 = try handle.read(upToCount: 56) ?? Data()
            guard try le(z64, 0, 4) == 0x06064b50 else { throw ZipError.malformed }
            count = try le(z64, 32, 8)
            cdSize = try le(z64, 40, 8)
            cdOffset = try le(z64, 48, 8)
        }
        guard cdOffset + cdSize <= fileSize else { throw ZipError.malformed }

        try handle.seek(toOffset: UInt64(cdOffset))
        let cd = try handle.read(upToCount: cdSize) ?? Data()
        var entries: [Entry] = []
        entries.reserveCapacity(min(count, 100_000))
        var p = 0
        for _ in 0..<count {
            guard try le(cd, p, 4) == 0x02014b50 else { throw ZipError.malformed }
            let flags = try le(cd, p + 8, 2)
            let nameLen = try le(cd, p + 28, 2)
            let extraLen = try le(cd, p + 30, 2)
            let commentLen = try le(cd, p + 32, 2)
            var compressed = try le(cd, p + 20, 4)
            var size = try le(cd, p + 24, 4)
            var offset = try le(cd, p + 42, 4)
            let nameStart = p + 46
            guard nameStart + nameLen + extraLen <= cd.count else { throw ZipError.malformed }
            let nameData = cd.subdata(in: cd.startIndex + nameStart ..< cd.startIndex + nameStart + nameLen)

            // ZIP64 扩展字段（0x0001）：只包含被置为 0xFFFFFFFF 的那些值，按固定顺序
            var e = nameStart + nameLen
            let extraEnd = e + extraLen
            while e + 4 <= extraEnd {
                let id = try le(cd, e, 2), len = try le(cd, e + 2, 2)
                if id == 0x0001 {
                    var q = e + 4
                    if size == 0xFFFFFFFF { size = try le(cd, q, 8); q += 8 }
                    if compressed == 0xFFFFFFFF { compressed = try le(cd, q, 8); q += 8 }
                    if offset == 0xFFFFFFFF { offset = try le(cd, q, 8) }
                }
                e += 4 + len
            }

            let dosTime = try le(cd, p + 12, 2)
            let dosDate = try le(cd, p + 14, 2)
            entries.append(Entry(
                name: decodeName(nameData, utf8Flag: flags & 0x800 != 0),
                method: try le(cd, p + 10, 2),
                flags: flags,
                compressedSize: compressed,
                size: size,
                localHeaderOffset: offset,
                dosTime: dosTime,
                dosDate: dosDate
            ))
            p = extraEnd + commentLen
        }
        return entries
    }

    /// 小端整数读取，越界抛错而不是崩溃
    private static func le(_ d: Data, _ offset: Int, _ n: Int) throws -> Int {
        guard offset >= 0, offset + n <= d.count else { throw ZipError.malformed }
        var v = 0
        for i in (0..<n).reversed() { v = v << 8 | Int(d[d.startIndex + offset + i]) }
        return v
    }

    /// 未标 UTF-8 的文件名：先试 UTF-8，再试 GB18030（Windows 中文压缩包常见），最后 DOS 拉丁
    private static func decodeName(_ data: Data, utf8Flag: Bool) -> String {
        if utf8Flag || String(data: data, encoding: .utf8) != nil {
            return String(decoding: data, as: UTF8.self)
        }
        for cf in [CFStringEncodings.GB_18030_2000, .dosLatinUS] {
            let cfEncoding = CFStringEncoding(cf.rawValue)
            let enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
            if let s = String(data: data, encoding: enc) { return s }
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// DOS 日期时间（2 字节打包）转 Date；用当前日历，只用于列表展示
    private static func dosDate(time: Int, date: Int) -> Date? {
        DateComponents(calendar: .current,
                       year: (date >> 9) + 1980, month: (date >> 5) & 0xF, day: date & 0x1F,
                       hour: time >> 11, minute: (time >> 5) & 0x3F, second: (time & 0x1F) * 2).date
    }
}
