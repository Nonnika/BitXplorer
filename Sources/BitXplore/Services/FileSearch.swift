import CoreServices
import Darwin
import Foundation
import os
import UniformTypeIdentifiers

/// 命令面板的文件搜索：`/名称[/范围][/类型]`
/// - 名称：不含 `*` 时为「包含」；含 `*` 时整个文件名按通配匹配，`\*` 表示字面的星号。均不区分大小写
///   整段写成 `$REGX(正则)` 时按正则表达式在文件名中查找（不区分大小写，需整名匹配请自加 ^ $）；先按 `/` 切段，正则里不能有 `/`
/// - 范围：`g` 不限层级（默认）；`d:N` 最多 N 层，`d:1` 只搜当前目录
/// - 类型：`f` 只要文件，`d` 只要文件夹，默认都要。范围与类型写法互不冲突，顺序随意
struct FileSearch: Hashable, Sendable {
    /// 目标类型：`f` 只要文件、`d` 只要文件夹，默认都要
    enum Kind: Hashable, Sendable { case any, file, folder }

    /// 按未转义的 `*` 切开后的字面片段（已去掉转义符）；只有一段即无通配
    let parts: [String]
    /// 最多向下搜的层数；nil 为不限层级（`g`）
    var maxDepth: Int?
    var kind = Kind.any
    /// `$REGX(…)` 中的正则；有值时忽略 parts
    var regex: String?

    /// 名称不含 `*` 时为「包含」匹配，含 `*` 时按通配匹配
    private var hasWildcard: Bool { parts.count > 1 }

    /// 解析 `/` 之后的部分；失败时返回给用户看的错误
    static func parse(_ input: some StringProtocol) -> Result<FileSearch, ParseError> {
        let segments = input.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let name = segments.first ?? ""
        var search = FileSearch(parts: splitPattern(name))
        if name.hasPrefix("$REGX(") {
            guard name.hasSuffix(")"), name.count > 6 else { return .failure(.badRegex("缺少右括号")) }
            let pattern = String(name.dropFirst(6).dropLast())
            do { _ = try compile(pattern) } catch { return .failure(.badRegex(error.localizedDescription)) }
            search = FileSearch(parts: [""], regex: pattern)
        }
        var hasSeenScope = false, hasSeenKind = false
        for option in segments.dropFirst() where !option.isEmpty {
            switch option.lowercased() {
            case "g" where !hasSeenScope:
                hasSeenScope = true
            case let o where o.hasPrefix("d:") && !hasSeenScope:
                guard let n = Int(o.dropFirst(2)), n >= 1 else { return .failure(.badDepth(option)) }
                search.maxDepth = n
                hasSeenScope = true
            case "f" where !hasSeenKind:
                search.kind = .file
                hasSeenKind = true
            case "d" where !hasSeenKind:
                search.kind = .folder
                hasSeenKind = true
            default:
                return .failure(.unknownOption(option))
            }
        }
        return .success(search)
    }

    /// 解析失败的原因；`message` 为给用户看的提示
    enum ParseError: Error, Hashable {
        case unknownOption(String), badDepth(String), badRegex(String)

        var message: String {
            switch self {
            case .unknownOption(let o): "无法识别「\(o)」：范围用 g 或 d:层数，类型用 f 或 d"
            case .badDepth(let o): "「\(o)」的层数须为正整数，如 d:2"
            case .badRegex(let reason): "$REGX(…) 有误：\(reason)"
            }
        }
    }

    /// `\x` 转义为字面 x；未转义的 `*` 作为分隔
    private static func splitPattern(_ pattern: String) -> [String] {
        var parts = [""]
        var isEscaping = false
        for ch in pattern {
            if isEscaping {
                parts[parts.count - 1].append(ch)
                isEscaping = false
            } else if ch == "\\" {
                isEscaping = true
            } else if ch == "*" {
                parts.append("")
            } else {
                parts[parts.count - 1].append(ch)
            }
        }
        if isEscaping { parts[parts.count - 1].append("\\") }
        return parts
    }

    /// 编译 `$REGX(…)` 用的正则，统一按不区分大小写
    private static func compile(_ pattern: String) throws -> NSRegularExpression {
        try NSRegularExpression(pattern: pattern, options: .caseInsensitive)
    }

    /// `compiled`：遍历时预先编译好的正则，省得每个文件编译一次
    func matches(name: String, compiled: NSRegularExpression? = nil) -> Bool {
        if let regex {
            guard let re = compiled ?? (try? Self.compile(regex)) else { return false }
            return re.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
        }
        let options: String.CompareOptions = .caseInsensitive
        guard hasWildcard else {
            return parts[0].isEmpty || name.range(of: parts[0], options: options) != nil
        }
        // 首段贴着开头、末段贴着结尾，中间各段按顺序出现
        var rest = name[...]
        if let head = parts.first, !head.isEmpty {
            guard let r = rest.range(of: head, options: options.union(.anchored)) else { return false }
            rest = rest[r.upperBound...]
        }
        if let tail = parts.last, !tail.isEmpty {
            guard let r = rest.range(of: tail, options: options.union([.anchored, .backwards])) else { return false }
            rest = rest[..<r.lowerBound]
        }
        for part in parts.dropFirst().dropLast() where !part.isEmpty {
            guard let r = rest.range(of: part, options: options) else { return false }
            rest = rest[r.upperBound...]
        }
        return true
    }

    /// 在 `base` 下找前 `limit` 个匹配项，跳过隐藏文件与包内容（.app 等）
    /// - 常规搜索（无深度限制且非正则）优先走 Spotlight `MDQuery`
    /// - 未被 Spotlight 索引、带 `d:N` 深度限制或使用 `$REGX` 时，走 `getattrlistbulk(2)` 并行按层 BFS
    func find(in base: URL, limit: Int) -> [URL] {
        guard limit > 0, !Task.isCancelled else { return [] }
        let collected = OSAllocatedUnfairLock(initialState: [URL]())
        // 把发起搜索的 Swift Task 的取消状态带给 GCD worker（它们读不到 Task.isCancelled）
        withUnsafeCurrentTask { task in
            let cancel = CancelState(task: task)
            runSearch(in: base, limit: limit, cancel: cancel) { batch in
                collected.withLock { $0.append(contentsOf: batch) }
            }
        }
        return collected.withLock { $0 }
    }

    /// 流式搜索：边找到边按批返回，用于命令面板实时首屏出结果
    func stream(in base: URL, limit: Int) -> AsyncStream<[URL]> {
        AsyncStream { continuation in
            let cancel = CancelState()
            let worker = Task.detached(priority: .userInitiated) {
                defer { continuation.finish() }
                guard limit > 0 else { return }
                runSearch(in: base, limit: limit, cancel: cancel) { batch in
                    if !batch.isEmpty {
                        continuation.yield(batch)
                    }
                }
            }
            continuation.onTermination = { _ in
                cancel.cancel()
                worker.cancel()
            }
        }
    }

    /// 隐藏项判定：BSD UF_HIDDEN 或 Finder kIsInvisible；BFS 与 POSIX 兜底共用，Spotlight 路径也用它检查 UF_HIDDEN
    static func isHidden(bsdFlags: UInt32, finderFlags: UInt16) -> Bool {
        (bsdFlags & UInt32(UF_HIDDEN)) != 0 || (finderFlags & 0x4000) != 0
    }
}

// MARK: - 搜索引擎

private extension FileSearch {
    /// MDQuery 本身跨线程使用安全，但类型未标 Sendable，靠这层包装通过并发检查
    struct UncheckedQuery: @unchecked Sendable {
        let query: MDQuery
    }

    /// 搜索取消状态：把 Task 的取消与正在跑的 MDQuery 串起来，GCD worker 也能读到
    final class CancelState: @unchecked Sendable {
        private struct State {
            var cancelled = false
            var activeQuery: UncheckedQuery?
        }

        private let state = OSAllocatedUnfairLock(initialState: State())
        /// 发起搜索的 Task 句柄：同步搜索期间有效，让 GCD worker 也能读到取消状态
        private let task: UnsafeCurrentTask?

        init(task: UnsafeCurrentTask? = nil) { self.task = task }

        /// 已取消（含发起 Task 与当前线程的取消）
        var isCancelled: Bool {
            state.withLock { $0.cancelled } || task?.isCancelled == true || Task.isCancelled
        }

        /// 登记正在执行的查询，好让随后的 `cancel()` 能立即停掉它
        func setActiveQuery(_ query: MDQuery?) {
            let wrapped = query.map { UncheckedQuery(query: $0) }
            let alreadyCancelled = state.withLock { s -> Bool in
                s.activeQuery = wrapped
                return s.cancelled
            }
            if alreadyCancelled, let query {
                MDQueryStop(query)
            }
        }

        /// 标记取消并停掉登记中的查询（MDQuery 同步执行时只能这样中断）
        func cancel() {
            let query = state.withLock { s -> UncheckedQuery? in
                s.cancelled = true
                let q = s.activeQuery
                s.activeQuery = nil
                return q
            }
            if let query {
                MDQueryStop(query.query)
            }
        }
    }

    /// 单次搜索复用的匹配器：纯 ASCII 模式直接在 UTF-8 字节上做零分配不区分大小写匹配
    struct Matcher: Sendable {
        let search: FileSearch
        let compiledRegex: NSRegularExpression?
        let asciiParts: [[UInt8]]?

        init(search: FileSearch) {
            self.search = search
            if let regex = search.regex {
                self.compiledRegex = try? FileSearch.compile(regex)
                self.asciiParts = nil
            } else if search.parts.allSatisfy({ $0.utf8.allSatisfy { $0 < 0x80 } }) {
                self.compiledRegex = nil
                self.asciiParts = search.parts.map { part in
                    part.utf8.map { ($0 >= 65 && $0 <= 90) ? $0 &+ 32 : $0 }
                }
            } else {
                self.compiledRegex = nil
                self.asciiParts = nil
            }
        }

        /// 文件名匹配；纯 ASCII 模式且文件名也是纯 ASCII 时走字节比对，其余交给 `FileSearch.matches` 保持 Unicode 折叠一致
        func matches(name: String) -> Bool {
            if let asciiParts, name.utf8.allSatisfy({ $0 < 0x80 }) {
                var mutable = name
                return mutable.withUTF8 { buf in
                    Self.matchesASCII(buf, parts: asciiParts)
                }
            }
            return search.matches(name: name, compiled: compiledRegex)
        }

        /// `getattrlistbulk` 直接给出的 UTF-8 字节；纯 ASCII 文件名省掉构造 String，含非 ASCII 字节时走 Foundation 匹配
        func matchesUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
            if let asciiParts, bytes.allSatisfy({ $0 < 0x80 }) {
                return Self.matchesASCII(bytes, parts: asciiParts)
            }
            let name = String(decoding: bytes, as: UTF8.self)
            return search.matches(name: name, compiled: compiledRegex)
        }

        @inline(__always)
        private static func asciiLower(_ b: UInt8) -> UInt8 {
            (b >= 65 && b <= 90) ? (b &+ 32) : b
        }

        @inline(__always)
        private static func equalsASCII(_ bytes: UnsafeBufferPointer<UInt8>, at offset: Int, pattern: [UInt8]) -> Bool {
            for i in 0..<pattern.count {
                if asciiLower(bytes[offset &+ i]) != pattern[i] { return false }
            }
            return true
        }

        /// 在 `range` 里找 `pattern`（已转小写）第一次出现的位置
        private static func findASCII(
            _ bytes: UnsafeBufferPointer<UInt8>, in range: Range<Int>, pattern: [UInt8]
        ) -> Int? {
            let plen = pattern.count
            if plen == 0 { return range.lowerBound }
            let limit = range.upperBound - plen
            guard limit >= range.lowerBound else { return nil }
            let first = pattern[0]
            var i = range.lowerBound
            while i <= limit {
                if asciiLower(bytes[i]) == first {
                    var j = 1
                    while j < plen && asciiLower(bytes[i &+ j]) == pattern[j] {
                        j &+= 1
                    }
                    if j == plen { return i }
                }
                i &+= 1
            }
            return nil
        }

        private static func matchesASCII(_ bytes: UnsafeBufferPointer<UInt8>, parts: [[UInt8]]) -> Bool {
            if parts.count == 1 {
                let needle = parts[0]
                return needle.isEmpty || findASCII(bytes, in: 0..<bytes.count, pattern: needle) != nil
            }
            var lo = 0
            var hi = bytes.count
            if let head = parts.first, !head.isEmpty {
                guard hi - lo >= head.count, equalsASCII(bytes, at: lo, pattern: head) else { return false }
                lo &+= head.count
            }
            if let tail = parts.last, !tail.isEmpty {
                guard hi - lo >= tail.count,
                      equalsASCII(bytes, at: hi - tail.count, pattern: tail) else { return false }
                hi &-= tail.count
            }
            for mid in parts.dropFirst().dropLast() where !mid.isEmpty {
                guard let pos = findASCII(bytes, in: lo..<hi, pattern: mid) else { return false }
                lo = pos &+ mid.count
            }
            return true
        }
    }

    private static let packageExtensionCache = OSAllocatedUnfairLock(initialState: [String: Bool]())
    private static let spotlightIndexedCache = OSAllocatedUnfairLock(
        initialState: [String: (indexed: Bool, at: ContinuousClock.Instant)]()
    )

    /// 扩展名是否属于包（.app、.rtfd 等），结果按扩展名缓存：UTType 查询不便宜
    static func isPackageExtension(_ ext: String) -> Bool {
        let lower = ext.lowercased()
        if let cached = packageExtensionCache.withLock({ $0[lower] }) {
            return cached
        }
        let isPkg = UTType(filenameExtension: lower, conformingTo: .directory)?.conforms(to: .package) == true
        packageExtensionCache.withLock { $0[lower] = isPkg }
        return isPkg
    }

    /// 文件名是否属于包：直接看字节，省掉构造 String
    static func isPackageName(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard bytes.count > 1 else { return false }
        var dotIndex = bytes.count - 1
        while dotIndex > 0 {
            if bytes[dotIndex] == 0x2E { break }
            dotIndex &-= 1
        }
        guard dotIndex > 0, dotIndex + 1 < bytes.count else { return false }
        let ext = String(decoding: UnsafeBufferPointer(rebasing: bytes[(dotIndex + 1)...]), as: UTF8.self)
        return isPackageExtension(ext)
    }

    /// Substring 版本：仅分配扩展名子串，避免为每个路径组件生成完整 String
    static func isPackageName(_ name: Substring) -> Bool {
        guard let dot = name.lastIndex(of: "."), dot > name.startIndex else { return false }
        let extStart = name.index(after: dot)
        guard extStart < name.endIndex else { return false }
        return isPackageExtension(String(name[extStart...]))
    }

    /// 读取 FinderInfo 前 32 字节里的 Finder flags（偏移 8-9，大端）；无该 xattr 时视为 0
    static func finderFlags(atPath path: String) -> UInt16 {
        var info = [UInt8](repeating: 0, count: 32)
        let size = info.withUnsafeMutableBytes { buf in
            getxattr(path, "com.apple.FinderInfo", buf.baseAddress, buf.count, 0, 0)
        }
        guard size >= 10 else { return 0 }
        return (UInt16(info[8]) << 8) | UInt16(info[9])
    }

    /// 先试 Spotlight，拿不到结果（未索引等）再退回 BFS
    func runSearch(in base: URL, limit: Int, cancel: CancelState, onBatch: @Sendable ([URL]) -> Void) {
        let matcher = Matcher(search: self)
        if let spotlightResults = spotlightSearch(in: base, limit: limit, matcher: matcher, cancel: cancel) {
            if !cancel.isCancelled, !spotlightResults.isEmpty {
                onBatch(spotlightResults)
            }
            return
        }
        guard !cancel.isCancelled else { return }
        bfsSearch(in: base, limit: limit, matcher: matcher, cancel: cancel, onBatch: onBatch)
    }

    // MARK: - Spotlight MDQuery 路径

    /// 去掉末尾多余的 `/`（根目录 `/` 除外），Spotlight 结果与 BFS 路径才好对齐比较
    static func normalizePath(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    /// 转义 `kMDItemFSName` 查询串里的字面量（`\` `"` `*` `?`）
    static func escapeSpotlightLiteral(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for ch in text {
            switch ch {
            case "\\", "\"", "*", "?":
                out.append("\\")
                out.append(ch)
            default:
                out.append(ch)
            }
        }
        return out
    }

    /// 目录是否被 Spotlight 索引（结果缓存 30 秒）：未索引的卷直接走 BFS
    static func isSpotlightIndexed(_ basePath: String) -> Bool {
        let unindexedPrefixes = ["/tmp", "/private/tmp", "/var", "/private/var", "/dev"]
        if unindexedPrefixes.contains(where: { basePath == $0 || basePath.hasPrefix($0 + "/") }) {
            return false
        }
        let now = ContinuousClock.now
        if let cached = spotlightIndexedCache.withLock({ $0[basePath] }),
           now - cached.at < .seconds(30) {
            return cached.indexed
        }
        let indexed = probeSpotlight(basePath)
        spotlightIndexedCache.withLock { cache in
            if cache.count > 128 { cache.removeAll(keepingCapacity: true) }
            cache[basePath] = (indexed, now)
        }
        return indexed
    }

    /// 试查一条，判断该目录有没有索引
    private static func probeSpotlight(_ basePath: String) -> Bool {
        guard let probe = MDQueryCreate(kCFAllocatorDefault, "kMDItemFSName == \"*\"" as CFString, nil, nil) else {
            return false
        }
        MDQuerySetSearchScope(probe, [basePath as CFString] as CFArray, 0)
        MDQuerySetMaxCount(probe, 1)
        guard MDQueryExecute(probe, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return false }
        MDQueryDisableUpdates(probe)
        return MDQueryGetResultCount(probe) > 0
    }

    /// 走 Spotlight；返回 nil 表示这条查询用不了（未索引、结果被截断等），交给 BFS
    func spotlightSearch(in base: URL, limit: Int, matcher: Matcher, cancel: CancelState) -> [URL]? {
        guard regex == nil, maxDepth == nil, parts.contains(where: { !$0.isEmpty }), limit > 0 else {
            return nil
        }
        let basePath = Self.normalizePath(base.resolvingSymlinksInPath().path)
        guard Self.isSpotlightIndexed(basePath) else { return nil }

        let escaped = parts.map { Self.escapeSpotlightLiteral($0) }
        let pattern = hasWildcard ? escaped.joined(separator: "*") : "*\(escaped[0])*"
        var queryStr = "kMDItemFSName == \"\(pattern)\"c"
        switch kind {
        case .folder:
            queryStr += " && kMDItemContentTypeTree == \"public.directory\""
        case .file:
            queryStr += " && kMDItemContentTypeTree != \"public.directory\""
        case .any:
            break
        }

        guard let query = MDQueryCreate(kCFAllocatorDefault, queryStr as CFString, nil, nil) else {
            return nil
        }
        MDQuerySetSearchScope(query, [basePath as CFString] as CFArray, 0)
        let cap: Int? = limit < .max ? max(limit * 8, 500) : nil
        if let cap {
            MDQuerySetMaxCount(query, cap)
        }

        cancel.setActiveQuery(query)
        if cancel.isCancelled {
            cancel.setActiveQuery(nil)
            return []
        }
        let ok = MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue))
        cancel.setActiveQuery(nil)
        if cancel.isCancelled { return [] }
        guard ok else { return nil }

        MDQueryDisableUpdates(query)
        let rawCount = MDQueryGetResultCount(query)
        // 结果达到 MDQuery 上限即是截断子集，不能当完整结果返回，交给 BFS 重查
        if let cap, rawCount >= cap { return nil }
        let childPrefix = basePath == "/" ? "/" : basePath + "/"

        var st = stat()
        func match(at index: Int) -> (depth: Int, path: String, url: URL)? {
            guard let ptr = MDQueryGetResultAtIndex(query, index) else { return nil }
            let item = Unmanaged<MDItem>.fromOpaque(ptr).takeUnretainedValue()
            guard let path = MDItemCopyAttribute(item, kMDItemPath) as? String,
                  path.hasPrefix(childPrefix) else { return nil }
            let rel = path.dropFirst(childPrefix.count)
            guard !rel.isEmpty else { return nil }
            let components = rel.split(separator: "/", omittingEmptySubsequences: false)
            guard !components.isEmpty else { return nil }

            // 跳过路径任意一层是隐藏项，或上层属于包（如 .app）内部的内容
            var shouldSkip = false
            for idx in components.indices {
                let comp = components[idx]
                if comp.isEmpty || comp.first == "." {
                    shouldSkip = true
                    break
                }
                if idx < components.count - 1, Self.isPackageName(comp) {
                    shouldSkip = true
                    break
                }
            }
            if shouldSkip { return nil }

            let lastName = String(components[components.count - 1])
            guard matcher.matches(name: lastName) else { return nil }
            guard lstat(path, &st) == 0 else { return nil }
            if Self.isHidden(bsdFlags: st.st_flags, finderFlags: 0) { return nil }

            let isFolder = (st.st_mode & S_IFMT) == S_IFDIR
            guard kind == .any || (kind == .folder) == isFolder else { return nil }
            return (components.count, path, URL(fileURLWithPath: path, isDirectory: isFolder))
        }

        // 需要全量结果（命令扩展）时按原顺序直接收集，避免候选 tuple 与全量排序
        if limit == .max {
            var urls: [URL] = []
            urls.reserveCapacity(min(rawCount, 1024))
            for i in 0..<rawCount {
                if cancel.isCancelled { return [] }
                if let match = match(at: i) { urls.append(match.url) }
            }
            return urls
        }

        var candidates: [(depth: Int, path: String, url: URL)] = []
        candidates.reserveCapacity(min(rawCount, limit))
        for i in 0..<rawCount {
            if cancel.isCancelled { return [] }
            if let candidate = match(at: i) { candidates.append(candidate) }
        }
        candidates.sort {
            if $0.depth != $1.depth { return $0.depth < $1.depth }
            return $0.path < $1.path
        }
        return Array(candidates.prefix(limit).map(\.url))
    }

    // MARK: - 并行按层 BFS（getattrlistbulk）

    /// 按层 BFS：一层里的目录用 `concurrentPerform` 并行读，单目录时省掉并行的开销
    func bfsSearch(
        in base: URL, limit: Int, matcher: Matcher, cancel: CancelState, onBatch: @Sendable ([URL]) -> Void
    ) {
        let rootPath = Self.normalizePath(base.path)
        var currentLevel = [rootPath]
        var depth = 1
        var remaining = limit

        let workersCap = max(4, ProcessInfo.processInfo.activeProcessorCount)

        while !currentLevel.isEmpty, remaining > 0, !cancel.isCancelled {
            let canDescend = maxDepth.map { depth < $0 } ?? true

            if currentLevel.count == 1 {
                var nextDirs: [String] = []
                var matches: [URL] = []
                Self.readDirectory(
                    dirPath: currentLevel[0],
                    kind: kind,
                    canDescend: canDescend,
                    matcher: matcher,
                    cancel: cancel,
                    nextDirs: &nextDirs
                ) { url in
                    matches.append(url)
                    if matches.count >= 16 || matches.count >= remaining {
                        let emitCount = min(matches.count, remaining)
                        if emitCount > 0 {
                            onBatch(Array(matches.prefix(emitCount)))
                            remaining -= emitCount
                        }
                        matches.removeAll(keepingCapacity: true)
                    }
                    return remaining > 0
                }
                if !matches.isEmpty, remaining > 0 {
                    let emitCount = min(matches.count, remaining)
                    onBatch(Array(matches.prefix(emitCount)))
                    remaining -= emitCount
                }
                currentLevel = nextDirs
                depth += 1
                continue
            }

            let levelDirs = currentLevel
            let levelCount = levelDirs.count
            let workerCount = min(levelCount, workersCap)
            let sharedState = OSAllocatedUnfairLock(initialState: (cursor: 0, remaining: remaining))
            let batchLock = OSAllocatedUnfairLock(initialState: ())
            let nextDirBuckets = OSAllocatedUnfairLock(initialState: [[String]](repeating: [], count: workerCount))

            DispatchQueue.concurrentPerform(iterations: workerCount) { workerIdx in
                var localNext: [String] = []
                var localMatches: [URL] = []

                func flushMatches() {
                    guard !localMatches.isEmpty else { return }
                    let pending = localMatches
                    localMatches.removeAll(keepingCapacity: true)
                    let toEmit: [URL] = sharedState.withLock { s in
                        guard s.remaining > 0 else { return [] }
                        let take = min(pending.count, s.remaining)
                        s.remaining -= take
                        return Array(pending.prefix(take))
                    }
                    if !toEmit.isEmpty {
                        batchLock.withLock { _ in onBatch(toEmit) }
                    }
                }

                while !cancel.isCancelled {
                    let range: Range<Int>? = sharedState.withLock { s in
                        guard s.remaining > 0, s.cursor < levelCount else { return nil }
                        let start = s.cursor
                        let end = min(start + 2, levelCount)
                        s.cursor = end
                        return start..<end
                    }
                    guard let range else { break }

                    for dirIdx in range {
                        if cancel.isCancelled { break }
                        let hasBudget = sharedState.withLock { $0.remaining > 0 }
                        if !hasBudget { break }

                        Self.readDirectory(
                            dirPath: levelDirs[dirIdx],
                            kind: kind,
                            canDescend: canDescend,
                            matcher: matcher,
                            cancel: cancel,
                            nextDirs: &localNext
                        ) { url in
                            localMatches.append(url)
                            if localMatches.count >= 16 {
                                flushMatches()
                                return sharedState.withLock { $0.remaining > 0 }
                            }
                            return true
                        }
                    }
                    flushMatches()
                }

                if !localNext.isEmpty {
                    let collectedNext = localNext
                    nextDirBuckets.withLock { $0[workerIdx] = collectedNext }
                }
            }

            remaining = sharedState.withLock { $0.remaining }
            guard remaining > 0, canDescend, !cancel.isCancelled else { break }

            let buckets = nextDirBuckets.withLock { $0 }
            let totalNext = buckets.reduce(0) { $0 + $1.count }
            var nextLevel: [String] = []
            nextLevel.reserveCapacity(totalNext)
            for bucket in buckets {
                nextLevel.append(contentsOf: bucket)
            }
            currentLevel = nextLevel
            depth += 1
        }
    }

    /// 用 `getattrlistbulk(2)` 一次拿一批条目属性；不支持的文件系统退回 `readDirectoryPOSIX`
    /// - `onMatch` 返回 false 表示预算已用完或已取消，立即停止
    private static func readDirectory(
        dirPath: String,
        kind: Kind,
        canDescend: Bool,
        matcher: Matcher,
        cancel: CancelState,
        nextDirs: inout [String],
        onMatch: (URL) -> Bool
    ) {
        let fd = open(dirPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }

        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS)
            | UInt32(ATTR_CMN_NAME)
            | UInt32(ATTR_CMN_OBJTYPE)
            | UInt32(ATTR_CMN_FNDRINFO)
            | UInt32(ATTR_CMN_FLAGS)

        let bufferSize = 65536
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { buffer.deallocate() }
        guard let baseAddr = buffer.baseAddress else { return }

        let childPrefix = dirPath == "/" ? "/" : dirPath + "/"

        while !cancel.isCancelled {
            let count = getattrlistbulk(fd, &attrList, baseAddr, bufferSize, UInt64(FSOPT_NOFOLLOW))
            if count == 0 { return }
            if count < 0 {
                if errno == ENOTSUP || errno == EINVAL || errno == EOPNOTSUPP {
                    readDirectoryPOSIX(
                        dirPath: dirPath,
                        childPrefix: childPrefix,
                        kind: kind,
                        canDescend: canDescend,
                        matcher: matcher,
                        cancel: cancel,
                        nextDirs: &nextDirs,
                        onMatch: onMatch
                    )
                }
                return
            }

            var entryPtr = UnsafeRawPointer(baseAddr)
            for _ in 0..<count {
                if cancel.isCancelled { return }
                let entryLen = Int(entryPtr.loadUnaligned(as: UInt32.self))
                guard entryLen > 0 else { break }
                let nextEntryPtr = entryPtr.advanced(by: entryLen)
                defer { entryPtr = nextEntryPtr }

                var cursor = entryPtr.advanced(by: MemoryLayout<UInt32>.size)
                let returned = cursor.loadUnaligned(as: attribute_set_t.self)
                cursor = cursor.advanced(by: MemoryLayout<attribute_set_t>.size)

                var nameStart: UnsafePointer<UInt8>?
                var nameLen = 0
                if (returned.commonattr & UInt32(ATTR_CMN_NAME)) != 0 {
                    let nameRef = cursor.loadUnaligned(as: attrreference_t.self)
                    let strPtr = cursor.advanced(by: Int(nameRef.attr_dataoffset)).assumingMemoryBound(to: UInt8.self)
                    var len = Int(nameRef.attr_length)
                    while len > 0 && strPtr[len - 1] == 0 { len &-= 1 }
                    nameStart = strPtr
                    nameLen = len
                    cursor = cursor.advanced(by: MemoryLayout<attrreference_t>.size)
                }

                var isFolder = false
                if (returned.commonattr & UInt32(ATTR_CMN_OBJTYPE)) != 0 {
                    let objType = cursor.loadUnaligned(as: UInt32.self)
                    isFolder = objType == VDIR.rawValue
                    cursor = cursor.advanced(by: MemoryLayout<UInt32>.size)
                }

                var finderFlags: UInt16 = 0
                if (returned.commonattr & UInt32(ATTR_CMN_FNDRINFO)) != 0 {
                    let b0 = cursor.load(fromByteOffset: 8, as: UInt8.self)
                    let b1 = cursor.load(fromByteOffset: 9, as: UInt8.self)
                    finderFlags = (UInt16(b0) << 8) | UInt16(b1)
                    cursor = cursor.advanced(by: 32)
                }

                var bsdFlags: UInt32 = 0
                if (returned.commonattr & UInt32(ATTR_CMN_FLAGS)) != 0 {
                    bsdFlags = cursor.loadUnaligned(as: UInt32.self)
                }

                guard let namePtr = nameStart, nameLen > 0 else { continue }
                // 跳过点文件、UF_HIDDEN 与 Finder kIsInvisible (0x4000)
                if namePtr[0] == 0x2E { continue }
                if Self.isHidden(bsdFlags: bsdFlags, finderFlags: finderFlags) { continue }

                let nameBuf = UnsafeBufferPointer(start: namePtr, count: nameLen)
                let shouldMatch = (kind == .any || (kind == .folder) == isFolder) && matcher.matchesUTF8(nameBuf)
                let shouldDescend = isFolder && canDescend && (finderFlags & 0x2000) == 0 && !isPackageName(nameBuf)

                if !shouldMatch && !shouldDescend { continue }

                let name = String(decoding: nameBuf, as: UTF8.self)
                let childPath = childPrefix + name
                if shouldDescend {
                    nextDirs.append(childPath)
                }
                if shouldMatch {
                    let url = URL(fileURLWithPath: childPath, isDirectory: isFolder)
                    if !onMatch(url) { return }
                }
            }
        }
    }

    /// `readDirectory` 的兜底实现：`readdir` 拿不全类型时补一次 `lstat`
    private static func readDirectoryPOSIX(
        dirPath: String,
        childPrefix: String,
        kind: Kind,
        canDescend: Bool,
        matcher: Matcher,
        cancel: CancelState,
        nextDirs: inout [String],
        onMatch: (URL) -> Bool
    ) {
        guard let dir = opendir(dirPath) else { return }
        defer { closedir(dir) }

        var st = stat()
        while !cancel.isCancelled, let entry = readdir(dir) {
            let nameLen = Int(entry.pointee.d_namlen)
            guard nameLen > 0 else { continue }
            let continueLoop: Bool = withUnsafePointer(to: &entry.pointee.d_name) { tuplePtr in
                tuplePtr.withMemoryRebound(to: UInt8.self, capacity: nameLen) { namePtr in
                    if namePtr[0] == 0x2E { return true }
                    let nameBuf = UnsafeBufferPointer(start: namePtr, count: nameLen)
                    let name = String(decoding: nameBuf, as: UTF8.self)
                    let childPath = childPrefix + name

                    guard lstat(childPath, &st) == 0 else { return true }
                    let finderFlags = Self.finderFlags(atPath: childPath)
                    if Self.isHidden(bsdFlags: st.st_flags, finderFlags: finderFlags) { return true }
                    let isFolder = (st.st_mode & S_IFMT) == S_IFDIR

                    let shouldMatch = (kind == .any || (kind == .folder) == isFolder) && matcher.matchesUTF8(nameBuf)
                    let shouldDescend = isFolder && canDescend && !isPackageName(nameBuf)

                    if shouldDescend {
                        nextDirs.append(childPath)
                    }
                    if shouldMatch {
                        let url = URL(fileURLWithPath: childPath, isDirectory: isFolder)
                        return onMatch(url)
                    }
                    return true
                }
            }
            if !continueLoop { return }
        }
    }
}
