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

let nameStatus = "\nM\ta.txt\nR100\told.txt\tnew.txt\nD\tgone.txt\nA\t中文.txt\nC75\tsrc.c\tcopy.c\nT\tlink\n"
let files = GitTreeService.parseChangedFiles(nameStatus)
check(files.count == 6, "空行跳过，六条改动")
check(files[0] == GitTreeService.ChangedFile(status: "M", path: "a.txt", oldPath: nil), "M 修改")
check(files[1] == GitTreeService.ChangedFile(status: "R", path: "new.txt", oldPath: "old.txt"),
      "R 取状态首字母并保留原路径")
check(files[2] == GitTreeService.ChangedFile(status: "D", path: "gone.txt", oldPath: nil), "D 删除")
check(files[3] == GitTreeService.ChangedFile(status: "A", path: "中文.txt", oldPath: nil), "A 新增（中文路径）")
check(files[4] == GitTreeService.ChangedFile(status: "C", path: "copy.c", oldPath: "src.c"), "C 复制")
check(files[5] == GitTreeService.ChangedFile(status: "T", path: "link", oldPath: nil), "T 类型变更")
check(GitTreeService.parseChangedFiles("").isEmpty, "空改动列表")
check(GitTreeService.parseChangedFiles("garbage\n").isEmpty, "无制表符的行丢弃")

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

let empty = GitTreeService.loadRepository(at: emptyRepo)
check(empty != nil, "空仓库仍算仓库")
check(empty?.rows.isEmpty == true && empty?.commitCount == 0, "空仓库没有提交图行")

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
check(changed("add chinese name") == [.init(status: "A", path: "中文名.txt", oldPath: nil)],
      "中文路径不被转义")
check(GitTreeService.loadChangedFiles(commit: "0000000000000000000000000000000000000000",
                                     in: repository.root).isEmpty, "无效 hash 返回空列表")
