// 性能基准自检：20000 个文件的目录列举、名称排序与 BFS 搜索耗时；见 run.sh
// 夹具在传入的临时目录里现场生成（20000 个 `file_NNNNN.txt` 普通文件），跑完自行清理
import Darwin
import Foundation

/// 断言失败时打印原因并以非零码退出
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok {
        print("FAIL line \(line): \(what)")
        exit(1)
    }
}

/// 单调时钟纳秒：只测墙钟间隔，不受系统时间调整影响
func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

/// 跑 `rounds` 次取最小值（毫秒）：最小值最接近被测代码自身的开销，避开调度抖动
func measure<T>(_ rounds: Int = 3, _ body: () -> T) -> (result: T, bestMs: Double) {
    var bestResult: T!
    var best = Double.infinity
    for _ in 0..<rounds {
        let start = now()
        let value = body()
        let ms = Double(now() - start) / 1e6
        if ms < best {
            best = ms
            bestResult = value
        }
    }
    return (bestResult, best)
}

/// 毫秒数格式化（保留两位小数，0.6ms 级别的搜索也看得见）
func ms(_ value: Double) -> String { String(format: "%.2f", value) }

/// 夹具根目录（由 run.sh 的 mktemp -d 传入）
let root = URL(fileURLWithPath: CommandLine.arguments[1])
/// 大目录里的条目数
let count = 20000
/// 大目录路径
let bigDir = root.appendingPathComponent("big", isDirectory: true)
/// 唯一带内容的文件：用来断言列举出的 size 确实读自磁盘
let sizedName = "file_00000.txt"
let sizedData = Data("hello".utf8)

// 构造夹具：file_ 开头的普通文件，不会被当成隐藏文件
try FileManager.default.createDirectory(at: bigDir, withIntermediateDirectories: true)
for i in 0..<count {
    let path = bigDir.appendingPathComponent(String(format: "file_%05d.txt", i)).path
    let fd = open(path, O_CREAT | O_WRONLY, 0o644)
    check(fd >= 0, "创建夹具文件失败：\(path)")
    if path.hasSuffix(sizedName) {
        let written = sizedData.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        check(written == sizedData.count, "写入夹具内容失败：\(path)")
    }
    close(fd)
}

print("基准：20000 个条目，各跑 3 次取最小值（毫秒）")

let service = FileSystemService()

// 1) 目录列举
let (items, listMs) = measure { try! service.listDirectory(at: bigDir) }
print("listDirectory(20000): \(ms(listMs)) ms")
check(items.count == count, "listDirectory 应返回 \(count) 项，实际 \(items.count)")
check(Set(items.map(\.name)).count == count, "列举结果名字应互不重复")
check(items.allSatisfy { !$0.name.hasPrefix(".") }, "夹具文件名不应是隐藏文件")
let sample = items.first { $0.name == sizedName }
check(sample != nil, "列举结果应包含 \(sizedName)")
check(sample?.isDirectory == false, "\(sizedName) 不应被当成目录")
check(sample?.size == Int64(sizedData.count),
      "\(sizedName) 大小应为 \(sizedData.count)，实际 \(sample?.size.map(String.init) ?? "nil")")
check(sample?.url.lastPathComponent == sizedName, "url 应与名字一致")

// 2) 名称排序：与逐项 localizedStandardCompare 的朴素写法比对（全是文件，目录优先规则不影响）
// 计时走视图实际调用的入口（fastSorted 优先，不可用时回落 sorted(using:)）
let sortOrder = [FileSortComparator(.name)]
let (sorted, sortMs) = measure {
    FileSortComparator.fastSorted(items, order: sortOrder) ?? items.sorted(using: sortOrder)
}
print("sort(20000): \(ms(sortMs)) ms")
let expected = items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
check(sorted.count == count, "排序不应丢失条目，实际 \(sorted.count)")
check(sorted.map(\.name) == expected.map(\.name), "排序结果应与朴素名字排序一致")
check(FileSortComparator.fastSorted(items, order: sortOrder)?.map(\.url) == items.sorted(using: sortOrder).map(\.url),
      "fastSorted 结果应与 sorted(using:) 完全一致")

// 3) BFS 搜索：临时目录未入 Spotlight 索引，`file_1/f` 会走 getattrlistbulk 的按层 BFS
let search = try! FileSearch.parse("file_1/f").get()
let (found, searchMs) = measure { search.find(in: bigDir, limit: 50) }
print("search BFS(20000): \(ms(searchMs)) ms")
check(!found.isEmpty, "搜索应有结果")
check(found.count <= 50, "搜索不应超过 limit=50，实际 \(found.count)")

// 阈值留足余量防抖动，但能区分优化前基线（listDirectory ≈ 143ms、sort ≈ 260ms）
check(listMs < 100, "listDirectory(\(count)) \(ms(listMs)) ms 应 < 100 ms")
check(sortMs < 80, "sort(\(count)) \(ms(sortMs)) ms 应 < 80 ms")
check(searchMs < 200, "search BFS(\(count)) \(ms(searchMs)) ms 应 < 200 ms")

try? FileManager.default.removeItem(at: bigDir)
print("perf_check OK")
