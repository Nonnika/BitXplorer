// FileSystemService 粘贴替换/失败收集自检：见 run.sh
import Foundation

/// 断言失败时打印原因并以非零码退出
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok {
        print("FAIL line \(line): \(what)")
        exit(1)
    }
}

let root = URL(fileURLWithPath: CommandLine.arguments[1])
let fm = FileManager.default
let service = FileSystemService()

/// 建独立测试目录
func makeDir(_ name: String) -> URL {
    let url = root.appendingPathComponent(name, isDirectory: true)
    try! fm.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
/// 写文本夹具
func write(_ url: URL, _ text: String) {
    try! text.write(to: url, atomically: true, encoding: .utf8)
}
/// 读文本结果
func read(_ url: URL) -> String {
    (try? String(contentsOf: url, encoding: .utf8)) ?? ""
}
/// 目标目录里是否有临时文件残留
func leftovers(in dir: URL) -> [String] {
    ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix(".BitXplore-") }
}

// 1. 同目录「复制 → 粘贴」+ 替换：目标就是源本身，不得删除源文件
let sameDir = makeDir("same")
let sameFile = sameDir.appendingPathComponent("a.txt")
write(sameFile, "A")
let sameResult = service.executePaste([sameFile], to: sameDir, isCut: false,
                                      conflictNames: ["a.txt"], conflictAction: .replace)
check(sameResult.failures.isEmpty, "同目录替换不应产生失败: \(sameResult.failures)")
check(read(sameFile) == "A", "同目录替换不得删除/改动源文件")
check(sameResult.completed == 0, "同目录替换应跳过")

// 2. 同目录「保留两者」：生成副本，源文件保留
let keepBoth = service.executePaste([sameFile], to: sameDir, isCut: false,
                                    conflictNames: ["a.txt"], conflictAction: .keepBoth)
check(keepBoth.completed == 1 && keepBoth.failures.isEmpty, "保留两者应生成副本: \(keepBoth.failures)")
check(read(sameFile) == "A", "保留两者后源文件仍在")
check(read(sameDir.appendingPathComponent("a 副本.txt")) == "A", "副本名应为 a 副本.txt")

// 3. 剪切到原目录：跳过
let sameCut = service.executePaste([sameFile], to: sameDir, isCut: true,
                                   conflictNames: ["a.txt"], conflictAction: .skip)
check(sameCut.completed == 0 && sameCut.failures.isEmpty && read(sameFile) == "A", "剪切到原目录应跳过")

// 4. 跨目录复制 + 替换：目标被新内容替换，源文件保留，无临时文件残留
let from = makeDir("from")
let to = makeDir("to")
let src = from.appendingPathComponent("f.txt")
let dst = to.appendingPathComponent("f.txt")
write(src, "new")
write(dst, "old")
let replaced = service.executePaste([src], to: to, isCut: false,
                                    conflictNames: ["f.txt"], conflictAction: .replace)
check(replaced.failures.isEmpty && replaced.completed == 1, "跨目录替换应成功: \(replaced.failures)")
check(read(dst) == "new", "跨目录替换后目标应为新内容")
check(read(src) == "new", "复制替换不应删除源文件")
check(leftovers(in: to).isEmpty, "替换后不应残留临时项")

// 5. 跨目录剪切 + 替换：源被移走，目标为新内容
let cutSrc = from.appendingPathComponent("g.txt")
let cutDst = to.appendingPathComponent("g.txt")
write(cutSrc, "cut-new")
write(cutDst, "cut-old")
let cut = service.executePaste([cutSrc], to: to, isCut: true,
                               conflictNames: ["g.txt"], conflictAction: .replace)
check(cut.failures.isEmpty && cut.completed == 1, "剪切替换应成功: \(cut.failures)")
check(!fm.fileExists(atPath: cutSrc.path), "剪切后源应消失")
check(read(cutDst) == "cut-new", "剪切替换后目标应为新内容")
check(leftovers(in: to).isEmpty, "剪切替换后不应残留临时项")

// 6. 替换失败必须保留原目标：源已不存在（剪贴板过期）
let gone = from.appendingPathComponent("keep.txt")
let keep = to.appendingPathComponent("keep.txt")
write(keep, "precious")
let failed = service.executePaste([gone], to: to, isCut: false,
                                  conflictNames: ["keep.txt"], conflictAction: .replace)
check(failed.completed == 0 && failed.failures.count == 1, "源缺失应记为失败: \(failed.failures)")
check(failed.failures.first?.name == "keep.txt", "失败项应带名称")
check(read(keep) == "precious", "替换失败时原目标不得丢失")
check(leftovers(in: to).isEmpty, "替换失败后不应残留临时项")

// 7. 目录替换：目标目录整体换成新目录，旧内容不残留
let dirFrom = makeDir("df")
let dirTo = makeDir("dt")
let oldDocs = dirTo.appendingPathComponent("docs", isDirectory: true)
let newDocs = dirFrom.appendingPathComponent("docs", isDirectory: true)
try! fm.createDirectory(at: oldDocs, withIntermediateDirectories: true)
try! fm.createDirectory(at: newDocs, withIntermediateDirectories: true)
write(oldDocs.appendingPathComponent("old.md"), "old")
write(newDocs.appendingPathComponent("new.md"), "new")
let dirReplaced = service.executePaste([newDocs], to: dirTo, isCut: false,
                                       conflictNames: ["docs"], conflictAction: .replace)
check(dirReplaced.failures.isEmpty && dirReplaced.completed == 1, "目录替换应成功: \(dirReplaced.failures)")
check(fm.fileExists(atPath: dirTo.appendingPathComponent("docs/new.md").path), "目录替换后应有新内容")
check(!fm.fileExists(atPath: dirTo.appendingPathComponent("docs/old.md").path), "目录替换后旧内容应消失")
check(leftovers(in: dirTo).isEmpty, "目录替换后不应残留临时项")

// 8. 目标目录在源目录内部：跳过，不递归复制
let outer = makeDir("outer")
let inner = outer.appendingPathComponent("inner", isDirectory: true)
try! fm.createDirectory(at: inner, withIntermediateDirectories: true)
write(outer.appendingPathComponent("x.txt"), "x")
let recursive = service.executePaste([outer], to: inner, isCut: false,
                                     conflictNames: [], conflictAction: .skip)
check(recursive.completed == 0 && recursive.failures.isEmpty, "复制目录进自身内部应跳过")
check(!fm.fileExists(atPath: inner.appendingPathComponent("outer").path), "不得递归复制进自身")

// 9. duplicate 成功路径仍返回副本；失败路径静默收集不崩溃（提示投递到主线程）
let dupSrc = makeDir("dup").appendingPathComponent("d.txt")
write(dupSrc, "D")
let copies = service.duplicate([dupSrc])
check(copies.count == 1 && copies[0].lastPathComponent == "d 副本.txt", "duplicate 应返回副本 URL")
let noCopies = service.duplicate([root.appendingPathComponent("missing-item")])
check(noCopies.isEmpty, "duplicate 失败项不应返回 URL")

// 10. 压缩 / 解压成功路径（run 改成返回退出码后仍正常）
let zipWork = makeDir("zipwork")
let payload = zipWork.appendingPathComponent("hello.txt")
write(payload, "hi")
let archive = service.compress([payload])
check(archive?.lastPathComponent == "hello.txt.zip", "compress 应生成 hello.txt.zip")
check(service.extractZip(archive!)?.lastPathComponent == "hello 2.txt", "extractZip 应放出 hello 2.txt")

print("fs_check OK")
