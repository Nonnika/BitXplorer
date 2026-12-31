// 命令面板文件搜索（FileSearch）自检：见 run.sh
import Darwin
import Foundation

/// 断言失败时打印原因并以非零码退出
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok {
        print("FAIL line \(line): \(what)")
        exit(1)
    }
}

/// 解析查询串，语法有误时返回 nil
func parse(_ s: String) -> FileSearch? { try? FileSearch.parse(s).get() }
/// 把 URL 列表压成文件名集合，便于与期望结果比对
func names(_ urls: [URL]) -> Set<String> { Set(urls.map(\.lastPathComponent)) }

// 解析
check(parse("abc") == FileSearch(parts: ["abc"]), "纯名称")
check(parse("a/d:2/f")?.maxDepth == 2 && parse("a/d:2/f")?.kind == .file, "范围 + 类型")
check(parse("a/d/d:3")?.kind == .folder && parse("a/d/d:3")?.maxDepth == 3, "类型在前也可")
check(parse("a/g")?.maxDepth == nil, "g 不限层级")
check(parse("a//f")?.kind == .file, "空段忽略")
check(parse("a/x") == nil && parse("a/d:0") == nil && parse("a/f/f") == nil, "非法选项")
check(parse("a\\*b")?.parts == ["a*b"], "\\* 为字面星号")
check(parse("*.md")?.parts == ["", ".md"], "通配切段")

check(parse("$REGX(^img_\\d+)")?.regex == "^img_\\d+", "$REGX 正则")
check(parse("$REGX([)") == nil && parse("$REGX(a") == nil, "正则有误 / 缺右括号")

// 匹配
let m = { (p: String, n: String) in parse(p)!.matches(name: n) }
check(m("read", "README.md") && !m("xyz", "README.md"), "包含、不区分大小写")
check(m("*.md", "README.md") && !m("*.md", "README.md.bak"), "通配须整名匹配")
check(m("IMG_*", "img_001.jpg") && !m("IMG_*", "my IMG_1"), "前缀通配")
check(m("a*b*c", "aXbYc") && !m("a*b*c", "acb"), "中间段按顺序")
check(m("a*a", "aa") && !m("a*a", "a"), "首尾段不重叠")
check(m("*", "anything"), "单个 *")
check(m("a\\*b", "xa*by") && !m("a\\*b", "aXb"), "字面星号")
check(m("$REGX(^img_\\d+)", "IMG_001.png") && !m("$REGX(^img_\\d+)", "my img_1"),
      "正则：不区分大小写、不自动锚定")

// 遍历：层级与类型
let root = URL(fileURLWithPath: CommandLine.arguments[1])
let all = parse("*")!
check(names(all.find(in: root, limit: 99)) == ["top.md", "sub", "mid.md", "deep", "low.md", "App.app"],
      "默认全部层级，跳过隐藏与包内")
var d1 = all; d1.maxDepth = 1
check(names(d1.find(in: root, limit: 99)) == ["top.md", "sub", "App.app"], "d:1 只看当前目录")
check(names(parse("*.md/d:2")!.find(in: root, limit: 99)) == ["top.md", "mid.md"], "d:2")
check(names(parse("*/d")!.find(in: root, limit: 99)) == ["sub", "deep", "App.app"], "只要文件夹")
check(names(parse("*/f")!.find(in: root, limit: 99)) == ["top.md", "mid.md", "low.md"], "只要文件")
check(all.find(in: root, limit: 2).count == 2, "数量上限")
check(names(parse("$REGX(\\.md$)/f")!.find(in: root, limit: 99)) == ["top.md", "mid.md", "low.md"], "正则遍历")

// BFS 浅层优先
check(names(parse("*.md")!.find(in: root, limit: 1)) == ["top.md"], "BFS 浅层优先返回 top.md")

// 非 ASCII（中文）文件名匹配
let i18nRoot = URL(fileURLWithPath: CommandLine.arguments[2])
check(names(parse("测试")!.find(in: i18nRoot, limit: 99)) == ["测试文档.md"], "中文子串匹配")
check(names(parse("测试*.md")!.find(in: i18nRoot, limit: 99)) == ["测试文档.md"], "中文通配匹配")
check(names(parse("*.md")!.find(in: i18nRoot, limit: 99)) == ["README.md", "测试文档.md"],
      "ASCII 通配匹配中文文件名")

// Unicode 大小写折叠：ASCII 字面与 $REGX/非 ASCII 模式语义一致
check(parse("special")!.matches(name: "ſpecial.txt") && parse("special")!.matches(name: "SPECIAL.TXT"),
      "ASCII 字面 Unicode 折叠")
check(parse("kelvin")!.matches(name: "Kelvin.txt"), "ASCII 字面匹配 Kelvin 符号")
check(parse("$REGX(special)")!.matches(name: "ſpecial.txt"), "正则 Unicode 折叠")
check(names(parse("special")!.find(in: i18nRoot, limit: 99)).contains("ſpecial.txt"),
      "遍历：ASCII 字面匹配 Unicode 折叠文件名")
check(parse("special中")!.matches(name: "ſpecial中"), "非 ASCII 模式走 Foundation 折叠")

// 隐藏项规则：BSD UF_HIDDEN 与 Finder kIsInvisible 共用判定，遍历中都被跳过
check(FileSearch.isHidden(bsdFlags: UInt32(UF_HIDDEN), finderFlags: 0), "UF_HIDDEN 判定")
check(FileSearch.isHidden(bsdFlags: 0, finderFlags: 0x4000), "Finder kIsInvisible 判定")
check(!FileSearch.isHidden(bsdFlags: 0, finderFlags: 0x2000), "kIsAlias 不算隐藏")
check(names(all.find(in: root, limit: 99))
      == ["top.md", "sub", "mid.md", "deep", "low.md", "App.app"],
      "UF_HIDDEN / Finder 不可见项被跳过")
check(Set(parse("*.md")!.find(in: root, limit: .max).map(\.lastPathComponent))
      == ["top.md", "mid.md", "low.md"], "limit .max 返回全量匹配")

// 流式输出与 find 一致
let streamQuery = parse("*.md")!
let expectedStream = Set(streamQuery.find(in: root, limit: 99).map(\.standardizedFileURL.path))
var streamed: [URL] = []
let sem = DispatchSemaphore(value: 0)
Task {
    for await batch in streamQuery.stream(in: root, limit: 99) {
        streamed.append(contentsOf: batch)
    }
    sem.signal()
}
sem.wait()
check(Set(streamed.map(\.standardizedFileURL.path)) == expectedStream, "stream 与 find 结果一致")

print("search_check OK")
