// Git 提交树（GitTreeService）自检：见 run.sh
// 覆盖：git log 图形输出解析（图形前缀/装饰/字段拆分）、改动文件解析、真实仓库的仓库根与提交图加载
import Foundation

/// 断言失败时打印原因并以非零码退出
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok {
        print("FAIL line \(line): \(what)")
        exit(1)
    }
}

// MARK: - git log 输出解析

// 第一行是提交，第二行是 merge 的纯连线行 `|\`，第三行是另一条分支上的提交，第四行是 `|/`
let logOutput = "* \0abc1234\0HEAD -> main, tag: v1.0\0Kian\05 minutes ago\0feat: x\n"
    + "|\\  \n"
    + "| * \0def5678\0\0T3\02 hours ago\0other\n"
    + "|/  \n"
let rows = GitTreeService.parseLog(logOutput)
check(rows.count == 4, "四行都要保留（含纯连线行）")

let first = rows[0].commit
check(rows[0].graph == "*", "图形前缀去掉尾部空格")
check(first?.hash == "abc1234", "短 hash")
check(first?.decorations == ["HEAD -> main", "tag: v1.0"], "装饰拆分")
check(first?.author == "Kian", "作者")
check(first?.relativeDate == "5 minutes ago", "相对时间")
check(first?.subject == "feat: x", "提交标题")

check(rows[1].graph == "|\\" && rows[1].commit == nil, "纯连线行没有提交")
check(rows[2].graph == "| *" && rows[2].commit?.hash == "def5678", "带前缀的分支提交")
check(rows[2].commit?.decorations.isEmpty == true, "无装饰时为空列表")
check(rows[2].commit?.author == "T3" && rows[2].commit?.subject == "other", "第二行字段对齐")
check(rows[3].graph == "|/" && rows[3].commit == nil, "结尾连线行")

// 空输入与畸形行不产生垃圾数据
check(GitTreeService.parseLog("").isEmpty, "空输出")
check(GitTreeService.parseLog("|/\n").count == 1, "只有连线行")
check(GitTreeService.parseLog("* \0abc1234\0main\n").isEmpty, "字段不足的行丢弃")

check(GitTreeService.parseDecorations("") == [], "空装饰")
check(GitTreeService.parseDecorations("HEAD -> main, origin/main, tag: v1.4.0")
      == ["HEAD -> main", "origin/main", "tag: v1.4.0"], "多项装饰")

// MARK: - 改动文件解析

// -z 输出：字段用 NUL 分隔，路径不做引号转义；R/C 多一段原路径
let nameStatus = "M\0a.txt\0R100\0old.txt\0new.txt\0D\0gone.txt\0A\0中文.txt\0C75\0src.c\0copy.c\0T\0link\0"
let files = GitTreeService.parseChangedFiles(nameStatus)
check(files.count == 6, "空行跳过，六条改动")
check(files[0] == GitTreeService.ChangedFile(status: "M", path: "a.txt", oldPath: nil), "M 修改")
check(files[1] == GitTreeService.ChangedFile(status: "R", path: "new.txt", oldPath: "old.txt"),
      "R 取状态首字母并保留原路径")
check(files[2] == GitTreeService.ChangedFile(status: "D", path: "gone.txt", oldPath: nil), "D 删除")
check(files[3] == GitTreeService.ChangedFile(status: "A", path: "中文.txt", oldPath: nil), "A 新增（中文路径）")
check(files[4] == GitTreeService.ChangedFile(status: "C", path: "copy.c", oldPath: "src.c"), "C 复制")
check(files[5] == GitTreeService.ChangedFile(status: "T", path: "link", oldPath: nil), "T 类型变更")

// 回归：路径里的制表符/引号/反斜杠原样保留，且不会被按列数误判成重命名（#12-2）
let tricky = GitTreeService.parseChangedFiles("M\0ta\tb.txt\0A\0quo\"te.txt\0A\0back\\slash.txt\0R100\0old\0new\ttab\0")
check(tricky.count == 4, "带制表符/引号/反斜杠的四条记录")
check(tricky[0] == GitTreeService.ChangedFile(status: "M", path: "ta\tb.txt", oldPath: nil),
      "制表符路径不被当成重命名列")
check(tricky[1].path == "quo\"te.txt", "双引号路径不做 C 引号转义")
check(tricky[2].path == "back\\slash.txt", "反斜杠路径不做 C 引号转义")
check(tricky[3] == GitTreeService.ChangedFile(status: "R", path: "new\ttab", oldPath: "old"),
      "重命名的新路径可带制表符")
check(GitTreeService.parseChangedFiles("\0M\0a.txt\0").count == 1, "容忍首条记录前的空字段")
check(GitTreeService.parseChangedFiles("M\0a.txt").count == 1, "末条记录无结尾 NUL 也能解")
check(GitTreeService.parseChangedFiles("M\0a.txt\0M\0").count == 1, "缺路径的残记录丢弃")
check(GitTreeService.parseChangedFiles("").isEmpty, "空改动列表")
check(GitTreeService.parseChangedFiles("garbage\n").isEmpty, "无 NUL 分隔的行丢弃")

// MARK: - 管道读取：超时/取消不阻塞（#12-4）

// 写端一直开着：旧实现 readDataToEndOfFile() 在这里会永远阻塞
var openPipe: [Int32] = [0, 0]
pipe(&openPipe)
defer {
    close(openPipe[0])
    close(openPipe[1])
}
_ = Data("partial".utf8).withUnsafeBytes { write(openPipe[1], $0.baseAddress, $0.count) }
let readStarted = Date()
let timedOutRead = GitTreeService.readAll(from: openPipe[0], deadline: Date().addingTimeInterval(0.2))
check(timedOutRead.timedOut && !timedOutRead.cancelled, "写端未关闭：到 deadline 放弃")
check(Date().timeIntervalSince(readStarted) < 1.5, "超时返回不应明显超过 deadline")
check(String(decoding: timedOutRead.data, as: UTF8.self) == "partial", "超时前读到的数据保留")

// 取消：同样的未关闭写端，应在第一轮就放弃
let cancelledRead = await Task { () -> (timedOut: Bool, cancelled: Bool) in
    withUnsafeCurrentTask { $0?.cancel() }
    let result = GitTreeService.readAll(from: openPipe[0], deadline: Date().addingTimeInterval(2))
    return (result.timedOut, result.cancelled)
}.value
check(!cancelledRead.timedOut && cancelledRead.cancelled, "已取消的任务立刻放弃读管道")

// 正常路径：写端关闭后拿到全部输出
var closedPipe: [Int32] = [0, 0]
pipe(&closedPipe)
_ = Data("ok".utf8).withUnsafeBytes { write(closedPipe[1], $0.baseAddress, $0.count) }
close(closedPipe[1])
let doneRead = GitTreeService.readAll(from: closedPipe[0], deadline: Date().addingTimeInterval(2))
close(closedPipe[0])
check(!doneRead.timedOut && !doneRead.cancelled, "写端关闭：正常结束")
check(String(decoding: doneRead.data, as: UTF8.self) == "ok", "完整读到输出")

// MARK: - 真实仓库（run.sh 构造的夹具）

let base = URL(fileURLWithPath: CommandLine.arguments[1])
let repo = base.appendingPathComponent("repo")
let sub = repo.appendingPathComponent("sub")
let emptyRepo = base.appendingPathComponent("empty")
let outside = base.appendingPathComponent("outside")

let root = GitTreeService.repositoryRoot(for: repo)
check(root?.resolvingSymlinksInPath().path == repo.resolvingSymlinksInPath().path, "仓库根")
check(GitTreeService.repositoryRoot(for: sub)?.resolvingSymlinksInPath().path
      == repo.resolvingSymlinksInPath().path, "子目录也定位到仓库根")
check(GitTreeService.repositoryRoot(for: outside) == nil, "非 git 目录没有仓库根")
check(GitTreeService.loadRepository(at: outside) == nil, "非 git 目录返回 nil（空状态）")
check(GitTreeService.loadRepositoryResult(at: outside) == .notRepository,
      "非 git 目录是 notRepository，不是 failed")

let empty = GitTreeService.loadRepository(at: emptyRepo)
check(empty != nil, "空仓库仍算仓库")
check(empty?.rows.isEmpty == true && empty?.commitCount == 0, "空仓库没有提交图行")
// 回归：空仓库必须与「不在仓库」「git 失败」区分开（#12-3）
if case .loaded(let emptyRepository) = GitTreeService.loadRepositoryResult(at: emptyRepo) {
    check(emptyRepository.root.resolvingSymlinksInPath().path == emptyRepo.resolvingSymlinksInPath().path,
          "空仓库的 loaded 结果仍带仓库根")
    check(emptyRepository.rows.isEmpty, "空仓库 loaded 且没有提交图行")
} else {
    check(false, "空仓库应返回 loaded，不能当成 notRepository/failed")
}

// 任务已取消：立刻放弃，不跑 git
let cancelledTask = Task { () -> GitTreeService.LoadResult in
    withUnsafeCurrentTask { $0?.cancel() }
    return GitTreeService.loadRepositoryResult(at: repo)
}
check(await cancelledTask.value == .cancelled, "已取消的任务返回 cancelled")

guard let repository = GitTreeService.loadRepository(at: repo) else {
    print("FAIL: 夹具仓库加载失败")
    exit(1)
}
let commits = repository.rows.compactMap(\.commit)
check(commits.count == 7, "七条提交（--all 含 feature 分支）")
check(repository.commitCount == 7, "commitCount 不含纯连线行")
check(repository.rows.allSatisfy { !$0.graph.isEmpty }, "每行都有图形前缀")
check(repository.rows.contains { $0.commit == nil }, "合并产生纯连线行")
check(repository.rows.contains { $0.graph.contains("|") }, "图形含分支连线")
check(Set(commits.map(\.subject)) == ["first commit", "add b", "rename a", "merge feature",
                                    "remove b", "edit renamed", "add chinese name"], "提交标题齐全")
check(commits.allSatisfy { !$0.hash.isEmpty && !$0.author.isEmpty && !$0.relativeDate.isEmpty },
      "元信息字段无空缺")
check(commits.contains { $0.decorations.contains { $0.contains("main") } }, "当前分支装饰")
check(commits.contains { $0.decorations.contains("tag: v1.0") }, "tag 装饰")
check(commits.contains { $0.decorations.contains { $0.contains("feature") } }, "--all 含其他分支")

// limit 生效
check(GitTreeService.loadRepository(at: repo, limit: 2)?.commitCount ?? 0 <= 2, "limit 限制提交数")

// 单个提交的改动文件
let hashOf = { (subject: String) -> String in
    guard let commit = commits.first(where: { $0.subject == subject }) else {
        print("FAIL: 找不到提交 \(subject)")
        exit(1)
    }
    return commit.hash
}
let changed = { (subject: String) -> [GitTreeService.ChangedFile] in
    GitTreeService.loadChangedFiles(commit: hashOf(subject), in: repository.root)
}
check(changed("first commit") == [.init(status: "A", path: "a.txt", oldPath: nil)], "新增文件")
check(changed("rename a") == [.init(status: "R", path: "renamed.txt", oldPath: "a.txt")], "重命名文件")
check(changed("remove b") == [.init(status: "D", path: "b.txt", oldPath: nil)], "删除文件")
check(changed("edit renamed") == [.init(status: "M", path: "renamed.txt", oldPath: nil)], "修改文件")
// 回归：merge 提交默认不给改动，加 --diff-merges=first-parent 后能看到它带入的文件（#12-1）
check(changed("merge feature") == [.init(status: "A", path: "b.txt", oldPath: nil)],
      "merge 提交按第一父给出改动文件")
// 回归：引号/反斜杠/制表符路径不被转义（#12-2）
let weirdNames = Set(changed("add chinese name").map(\.path))
check(weirdNames == ["中文名.txt", "back\\slash.txt", "quo\"te.txt", "ta\tb.txt"],
      "中文、引号、反斜杠、制表符路径都是真实文件名")
check(GitTreeService.loadChangedFiles(commit: "0000000000000000000000000000000000000000",
                                     in: repository.root).isEmpty, "无效 hash 返回空列表")
