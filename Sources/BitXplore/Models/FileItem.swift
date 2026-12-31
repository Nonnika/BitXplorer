import Foundation

/// 文件/文件夹的数据模型
struct FileItem: Identifiable, Hashable, Sendable {
    /// 以 URL 作为行身份：刷新后按 URL 复用行，滚动位置与选区不重置
    var id: URL { url }

    let url: URL
    let name: String
    let isDirectory: Bool
    let size: Int64?
    let modificationDate: Date?
    let fileExtension: String
    /// 预计算的类型描述：排序比较器每次比较都直接读取，不再现场分配字符串
    let fileTypeDisplay: String
    /// 预计算的排序键：名字是纯可打印 ASCII（不超过 48 字节、数字段不超过 18 位）时为它的 UTF-8 字节，
    /// 否则为 nil —— 比较时只要有一方为 nil，双方就都回落到 ICU 的 `localizedStandardCompare`
    let sortKey: SortKey?

    /// 从磁盘读取元数据；读取失败时回落到 URL 自身的属性（`hasDirectoryPath` 等）
    init(url: URL) {
        let resourceValues = try? url.resourceValues(forKeys: [
            .fileSizeKey,
            .contentModificationDateKey,
            .isDirectoryKey
        ])

        self.init(
            url: url,
            name: url.lastPathComponent,
            isDirectory: resourceValues?.isDirectory ?? url.hasDirectoryPath,
            size: resourceValues?.fileSize.map(Int64.init),
            modificationDate: resourceValues?.contentModificationDate
        )
    }

    /// 不在磁盘上的条目（zip 包内）
    init(url: URL, isDirectory: Bool, size: Int64?, modificationDate: Date?) {
        self.init(
            url: url,
            name: url.lastPathComponent,
            isDirectory: isDirectory,
            size: size,
            modificationDate: modificationDate
        )
    }

    /// 批量目录枚举专用（`getattrlistbulk` 直接给出名字字节，省掉逐项回查 URL）：
    /// 扩展名与类型描述都由 `name` 推导，与 `url.pathExtension` 的结果一致
    /// （隐藏文件、以点结尾、连续多个点、尾部空格等边界都已和 URL 的结果对齐）
    init(url: URL, name: String, isDirectory: Bool, size: Int64?, modificationDate: Date?) {
        self.url = url
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.modificationDate = modificationDate
        let ext = FileItem.pathExtension(ofName: name)
        self.fileExtension = ext
        self.fileTypeDisplay = FileItem.typeDisplay(isDirectory: isDirectory, fileExtension: ext)
        self.sortKey = FileItem.sortKey(forName: name)
    }

    /// 从名字取扩展名：沿用 Foundation 的 `NSString.pathExtension`（含 HFS 遗留规则，如忽略尾部空格），
    /// 保证与原来用 `url.pathExtension` 得到的结果逐字符相同
    private static func pathExtension(ofName name: String) -> String {
        (name as NSString).pathExtension
    }

    /// 生成排序键：只有纯可打印 ASCII 名字才建键，其余留给 ICU；
    /// 权重表没校准通过（异常语言环境）时同样不建键，直接走 ICU
    private static func sortKey(forName name: String) -> SortKey? {
        guard ASCIIFastSort.weights != nil else { return nil }
        return ASCIIFastSort.makeKey(forName: name)
    }

    /// 类型列的展示文案（「文件夹」/「文件」/「XXX 文件」），排序与显示共用
    private static func typeDisplay(isDirectory: Bool, fileExtension: String) -> String {
        if isDirectory { return "文件夹" }
        if fileExtension.isEmpty { return "文件" }
        return fileExtension.uppercased() + " 文件"
    }

    @MainActor private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    @MainActor private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    /// 格式化字节数（状态栏也复用，避免每次渲染新建 formatter）
    @MainActor
    static func bytes(_ count: Int64) -> String {
        byteFormatter.string(fromByteCount: count)
    }

    /// 格式化文件大小
    @MainActor
    var formattedSize: String {
        guard let size = size, !isDirectory else { return "--" }
        return Self.bytes(size)
    }

    /// 格式化修改日期
    @MainActor
    var formattedDate: String {
        guard let date = modificationDate else { return "--" }
        return Self.dateFormatter.string(from: date)
    }
}

/// 预计算的排序键：内联定长存储、不带引用计数，排序过程中按值搬运它没有 ARC 开销
struct SortKey: Hashable, Sendable {
    /// 能放下的最大字节数（更长的名字不建键，交给 ICU）
    static let capacity = 48

    var bytes: InlineArray<48, UInt8>
    var count: UInt8

    init() {
        bytes = InlineArray(repeating: 0)
        count = 0
    }

    static func == (lhs: SortKey, rhs: SortKey) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for index in 0..<Int(lhs.count) where lhs.bytes[index] != rhs.bytes[index] {
            return false
        }
        return true
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(count)
        for index in 0..<Int(count) { hasher.combine(bytes[index]) }
    }
}

/// ASCII 排序键的快速比较：与 ICU 的 `localizedStandardCompare`（Finder 自然序）逐对等价
///
/// 权重表在首次使用时按当前语言环境校准：拿 ICU 把可打印 ASCII 排成一条全序得到主级次序，
/// 只有「仅大小写不同」的字符才合并成同一主级，大小写次序留到三级比较。
/// 校准完再逐对复验所有单字符组合，任何不一致都让 `weights` 为 nil，比较全部回落 ICU。
private enum ASCIIFastSort {
    /// 校准后的权重表；nil 表示当前语言环境的字符次序不符合该模型
    static let weights: Weights? = Weights.calibrated()

    /// 给纯可打印 ASCII、长度与数字段都在上限内的名字建排序键；
    /// 不检查权重表是否可用（校准复验自己也要用）
    static func makeKey(forName name: String) -> SortKey? {
        let utf8 = name.utf8
        guard utf8.count <= SortKey.capacity else { return nil }
        var key = SortKey()
        var digitRun = 0
        var index = 0
        for byte in utf8 {
            guard byte >= 0x20, byte <= 0x7E else { return nil }
            if byte >= 0x30, byte <= 0x39 {
                digitRun += 1
                // ICU 只在数字能装进它自己的整数范围时按数值比，
                // 更长的数字段行为不可复现 —— 交给 ICU
                guard digitRun <= 18 else { return nil }
            } else {
                digitRun = 0
            }
            key.bytes[index] = byte
            index += 1
        }
        key.count = UInt8(index)
        return key
    }

    /// 多字符复验用的样例名字：覆盖大小写、前导零、数字段、标点与长度差异
    private static let sampleNames = [
        "a", "A", "ab", "aB", "Ab", "a1", "a01", "a001", "a2", "a10", "a2b", "a10b",
        "a1 b", "a 1", "a-b", "a.b", "a b", "a_1", "a-1", "z", "Z", "~", "!1", "1", "01", "10"
    ]

    /// 主级（大小写折叠）与三级（同一主级内的大小写次序）权重，下标为 ASCII 字节
    struct Weights {
        let primary: InlineArray<128, UInt8>
        let caseRank: InlineArray<128, UInt8>

        /// 用 ICU 排序推导权重表，并抽查模型的两个前提（字符互异、只有大小写对才同主级）；不符则返回 nil
        static func calibrated() -> Weights? {
            let bytes = Array(UInt8(0x20)...UInt8(0x7E))
            let chars = bytes.map { String(UnicodeScalar($0)) }
            let order = chars.indices.sorted {
                chars[$0].localizedStandardCompare(chars[$1]) == .orderedAscending
            }

            var primary = InlineArray<128, UInt8>(repeating: 0)
            var caseRank = InlineArray<128, UInt8>(repeating: 0)
            var group: UInt8 = 0
            for (index, slot) in order.enumerated() {
                let byte = bytes[slot]
                let char = chars[slot]
                guard index > 0 else {
                    primary[Int(byte)] = 0
                    continue
                }
                let previousSlot = order[index - 1]
                let previousByte = bytes[previousSlot]
                let previousChar = chars[previousSlot]
                // 相邻字符必须严格递增：并列说明 ICU 不把这些字符当作互异字符
                // （如可忽略标点），模型不成立
                guard previousChar.localizedStandardCompare(char) == .orderedAscending else { return nil }
                let samePrimary = previousChar.compare(char, options: .caseInsensitive) == .orderedSame
                if isCasePair(previousByte, byte) {
                    // 仅大小写不同：共用同一主级，三级次序按 ICU 排出的先后
                    guard samePrimary else { return nil }
                    caseRank[Int(byte)] = 1
                } else {
                    // 非大小写对必须主级就分出先后，
                    // 否则「主级优先、三级靠后」的模型会被打破
                    guard !samePrimary else { return nil }
                    group += 1
                }
                primary[Int(byte)] = group
            }
            let weights = Weights(primary: primary, caseRank: caseRank)
            // 模型是用单字符校准的，却要拿去比多字符名字；而「有键 vs 无键」的回退是逐对发生的，
            // 模型与 ICU 在任一多字符对上分歧都会让比较器不再是严格弱序。
            // 拿样例名逐对复验，有分歧就整个放弃快速路径（全部回落 ICU）
            let samples = sampleNames.map { ($0, ASCIIFastSort.makeKey(forName: $0)) }
            for (lName, lKey) in samples {
                for (rName, rKey) in samples {
                    guard let lKey, let rKey else { continue }
                    guard weights.compare(lKey, rKey) == lName.localizedStandardCompare(rName) else { return nil }
                }
            }
            return weights
        }

        /// 比较两个排序键：一级（大小写折叠的主级权重 + 数字段按数值）→ 三级（大小写次序、数字段前导零个数）
        func compare(_ lhs: SortKey, _ rhs: SortKey) -> ComparisonResult {
            var i = 0
            var j = 0
            let lCount = Int(lhs.count)
            let rCount = Int(rhs.count)

            // 一级：主级权重逐字符比较；两侧同时落在数字上时，把整段数字按数值比
            while i < lCount, j < rCount {
                let lByte = lhs.bytes[i]
                let rByte = rhs.bytes[j]
                if Self.isDigit(lByte), Self.isDigit(rByte) {
                    let lStart = i
                    while i < lCount, Self.isDigit(lhs.bytes[i]) { i += 1 }
                    let rStart = j
                    while j < rCount, Self.isDigit(rhs.bytes[j]) { j += 1 }
                    // 去掉前导零后：位数多的数值大，位数相同再逐位比
                    let lSignificant = Self.skippingLeadingZeros(lhs, from: lStart, to: i)
                    let rSignificant = Self.skippingLeadingZeros(rhs, from: rStart, to: j)
                    let lDigits = i - lSignificant
                    let rDigits = j - rSignificant
                    if lDigits != rDigits {
                        return lDigits < rDigits ? .orderedAscending : .orderedDescending
                    }
                    var k = 0
                    while k < lDigits {
                        let lDigit = lhs.bytes[lSignificant + k]
                        let rDigit = rhs.bytes[rSignificant + k]
                        if lDigit != rDigit {
                            return lDigit < rDigit ? .orderedAscending : .orderedDescending
                        }
                        k += 1
                    }
                    continue
                }
                let lWeight = primary[Int(lByte)]
                let rWeight = primary[Int(rByte)]
                if lWeight != rWeight {
                    return lWeight < rWeight ? .orderedAscending : .orderedDescending
                }
                i += 1
                j += 1
            }
            if i < lCount { return .orderedDescending }
            if j < rCount { return .orderedAscending }

            // 三级：一级完全相同时才轮到大小写次序与前导零个数，
            // 位置靠前的元素先定胜负
            i = 0
            j = 0
            while i < lCount, j < rCount {
                let lByte = lhs.bytes[i]
                if Self.isDigit(lByte) {
                    let lStart = i
                    while i < lCount, Self.isDigit(lhs.bytes[i]) { i += 1 }
                    let rStart = j
                    while j < rCount, Self.isDigit(rhs.bytes[j]) { j += 1 }
                    let lZeros = Self.skippingLeadingZeros(lhs, from: lStart, to: i) - lStart
                    let rZeros = Self.skippingLeadingZeros(rhs, from: rStart, to: j) - rStart
                    if lZeros != rZeros {
                        return lZeros < rZeros ? .orderedAscending : .orderedDescending
                    }
                    continue
                }
                let lRank = caseRank[Int(lByte)]
                let rRank = caseRank[Int(rhs.bytes[j])]
                if lRank != rRank {
                    return lRank < rRank ? .orderedAscending : .orderedDescending
                }
                i += 1
                j += 1
            }
            return .orderedSame
        }

        /// 跳过数字段的前导零（至少留一位），返回有效数字的起点
        private static func skippingLeadingZeros(
            _ key: SortKey,
            from start: Int,
            to end: Int
        ) -> Int {
            var index = start
            while index + 1 < end, key.bytes[index] == 0x30 { index += 1 }
            return index
        }

        /// ASCII 数字（'0'...'9'）
        private static func isDigit(_ byte: UInt8) -> Bool {
            byte >= 0x30 && byte <= 0x39
        }

        /// ASCII 字母
        private static func isLetter(_ byte: UInt8) -> Bool {
            (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
        }

        /// 两个字符是否仅大小写不同
        private static func isCasePair(_ lhs: UInt8, _ rhs: UInt8) -> Bool {
            lhs != rhs && isLetter(lhs) && isLetter(rhs) && (lhs | 0x20) == (rhs | 0x20)
        }
    }
}

/// SwiftUI Table 列排序比较器
struct FileSortComparator: SortComparator, Hashable, Sendable {
    /// 排序列
    enum Key: Hashable, Sendable {
        case name
        case date
        case kind
        case size
    }

    var key: Key
    var order: SortOrder = .forward

    init(_ key: Key, order: SortOrder = .forward) {
        self.key = key
        self.order = order
    }

    /// 按名称列时目录始终排在文件前（`order == .reverse` 也不翻转，与 `fastSortedName` 的提前返回一致）；
    /// 其余列比较相同则回落到名称，`order == .reverse` 时把结果整体反转
    func compare(_ lhs: FileItem, _ rhs: FileItem) -> ComparisonResult {
        if key == .name && lhs.isDirectory != rhs.isDirectory {
            return lhs.isDirectory ? .orderedAscending : .orderedDescending
        }

        let base: ComparisonResult
        switch key {
        case .name:
            base = Self.compareNames(lhs, rhs)
        case .date:
            let lDate = lhs.modificationDate ?? .distantPast
            let rDate = rhs.modificationDate ?? .distantPast
            if lDate != rDate {
                base = lDate < rDate ? .orderedAscending : .orderedDescending
            } else {
                base = Self.compareNames(lhs, rhs)
            }
        case .kind:
            let kindOrder = lhs.fileTypeDisplay.localizedStandardCompare(rhs.fileTypeDisplay)
            base = kindOrder != .orderedSame ? kindOrder : Self.compareNames(lhs, rhs)
        case .size:
            let lSize: Int64 = lhs.isDirectory ? -1 : (lhs.size ?? -1)
            let rSize: Int64 = rhs.isDirectory ? -1 : (rhs.size ?? -1)
            if lSize != rSize {
                base = lSize < rSize ? .orderedAscending : .orderedDescending
            } else {
                base = Self.compareNames(lhs, rhs)
            }
        }

        guard order == .reverse else { return base }
        switch base {
        case .orderedAscending: return .orderedDescending
        case .orderedDescending: return .orderedAscending
        case .orderedSame: return .orderedSame
        }
    }

    /// 名称比较：两边都有 ASCII 排序键且权重表可用时走快速路径，否则回落 ICU
    private static func compareNames(_ lhs: FileItem, _ rhs: FileItem) -> ComparisonResult {
        if let lKey = lhs.sortKey, let rKey = rhs.sortKey, let weights = ASCIIFastSort.weights {
            return weights.compare(lKey, rKey)
        }
        return lhs.name.localizedStandardCompare(rhs.name)
    }
}

// MARK: - 轻量条目排序

extension FileSortComparator {
    /// 大列表的快速排序入口：只排轻量条目（下标 + 预计算键），最后按下标取回 `FileItem`。
    /// Swift 的 `sorted(by:)` 每次比较都按值传元素，直接排 `FileItem` 会在十几万次比较里反复
    /// 搬运一串引用计数（实测 20k 项约 120ms，而比较本身只要 20ms）；换成无引用计数的条目后
    /// 比较只剩数值与字节运算。`kind` 列仍走 `sorted(using:)`（返回 nil）。
    /// 排序结果与 `sorted(using: order)` 逐项一致。
    static func fastSorted(_ items: [FileItem], order: [FileSortComparator]) -> [FileItem]? {
        guard order.count == 1, let comparator = order.first, !items.isEmpty else { return nil }
        let reverse = comparator.order == .reverse
        switch comparator.key {
        case .name:
            return fastSortedName(items, reverse: reverse)
        case .date:
            return fastSortedDate(items, reverse: reverse)
        case .size:
            return fastSortedSize(items, reverse: reverse)
        case .kind:
            return nil
        }
    }

    /// 名称列：目录优先，再按名称比较（ASCII 快速路径 / ICU 回落）
    private static func fastSortedName(_ items: [FileItem], reverse: Bool) -> [FileItem] {
        struct Entry {
            var index: Int32
            var isDirectory: Bool
            var key: SortKey?
        }
        var entries: [Entry] = []
        entries.reserveCapacity(items.count)
        for (index, item) in items.enumerated() {
            entries.append(Entry(index: Int32(index), isDirectory: item.isDirectory, key: item.sortKey))
        }
        let weights = ASCIIFastSort.weights
        entries.sort { lhs, rhs in
            // 目录优先在反序翻转之前就定下，所以正反序都是目录在前
            // （与 `compare` 的提前返回一致）
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            let base = nameCompare(lhs.key, rhs.key, lhs.index, rhs.index, items, weights)
            return reverse ? base == .orderedDescending : base == .orderedAscending
        }
        return entries.map { items[Int($0.index)] }
    }

    /// 日期列：日期不同按日期，相同回落到名称
    private static func fastSortedDate(_ items: [FileItem], reverse: Bool) -> [FileItem] {
        struct Entry {
            var index: Int32
            var time: Double
            var key: SortKey?
        }
        let distantPast = Date.distantPast.timeIntervalSinceReferenceDate
        var entries: [Entry] = []
        entries.reserveCapacity(items.count)
        for (index, item) in items.enumerated() {
            let time = item.modificationDate?.timeIntervalSinceReferenceDate ?? distantPast
            entries.append(Entry(index: Int32(index), time: time, key: item.sortKey))
        }
        let weights = ASCIIFastSort.weights
        entries.sort { lhs, rhs in
            let base: ComparisonResult
            if lhs.time != rhs.time {
                base = lhs.time < rhs.time ? .orderedAscending : .orderedDescending
            } else {
                base = nameCompare(lhs.key, rhs.key, lhs.index, rhs.index, items, weights)
            }
            return reverse ? base == .orderedDescending : base == .orderedAscending
        }
        return entries.map { items[Int($0.index)] }
    }

    /// 大小列：目录固定当 -1，其余按字节数，相同回落到名称
    private static func fastSortedSize(_ items: [FileItem], reverse: Bool) -> [FileItem] {
        struct Entry {
            var index: Int32
            var size: Int64
            var key: SortKey?
        }
        var entries: [Entry] = []
        entries.reserveCapacity(items.count)
        for (index, item) in items.enumerated() {
            let size = item.isDirectory ? -1 : (item.size ?? -1)
            entries.append(Entry(index: Int32(index), size: size, key: item.sortKey))
        }
        let weights = ASCIIFastSort.weights
        entries.sort { lhs, rhs in
            let base: ComparisonResult
            if lhs.size != rhs.size {
                base = lhs.size < rhs.size ? .orderedAscending : .orderedDescending
            } else {
                base = nameCompare(lhs.key, rhs.key, lhs.index, rhs.index, items, weights)
            }
            return reverse ? base == .orderedDescending : base == .orderedAscending
        }
        return entries.map { items[Int($0.index)] }
    }

    /// 名称回落比较：两边都有排序键且权重表可用时走 ASCII 快速路径，否则查回原数组用 ICU
    private static func nameCompare(
        _ lKey: SortKey?,
        _ rKey: SortKey?,
        _ lIndex: Int32,
        _ rIndex: Int32,
        _ items: [FileItem],
        _ weights: ASCIIFastSort.Weights?
    ) -> ComparisonResult {
        if let lKey, let rKey, let weights { return weights.compare(lKey, rKey) }
        return items[Int(lIndex)].name.localizedStandardCompare(items[Int(rIndex)].name)
    }
}
