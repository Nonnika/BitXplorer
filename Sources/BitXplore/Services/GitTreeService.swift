import Foundation

/// Git 提交树服务：解析 `git log --graph` 的图形输出与单个提交的改动文件，供右侧面板展示。
/// 解析函数是纯函数（只吃输出文本），`load*` 入口同步阻塞地跑 git，调用方负责放到后台任务里执行
enum GitTreeService {
    // MARK: - 数据模型

    /// 提交图里的一行：图形前缀 + （可选）该行对应的提交
    struct Row: Hashable, Sendable {
        /// 图形前缀（`*`、`|\`、`|/` 等），已去掉尾部空白
        let graph: String
        /// 该行对应的提交；纯连线行（如 `|/`）为 nil
        let commit: Commit?
    }

    /// 一条提交的元信息
    struct Commit: Hashable, Sendable {
        /// 短 hash（`%h`）
        let hash: String
        /// 分支/tag 装饰（`%D` 拆开后的各项，如 `HEAD -> main`、`tag: v1.4.0`）
        let decorations: [String]
        /// 作者名（`%an`）
        let author: String
        /// 相对时间（`%ar`，由 git 生成，如 `3 days ago`）
        let relativeDate: String
        /// 提交标题（`%s`）
        let subject: String
    }

    /// 一个提交改动的文件（`git show --name-status`）
    struct ChangedFile: Hashable, Sendable {
        /// 单字母状态：A 新增 / M 修改 / D 删除 / R 重命名 / C 复制 / T 类型变更 / U 冲突
        let status: String
        /// 文件的当前路径；重命名/复制后为新路径
        let path: String
        /// 重命名/复制的原路径，其余为 nil
        let oldPath: String?
    }

    /// 仓库快照：仓库根目录 + 提交图行（按时间倒序，`--all` 含其他分支）
    struct Repository: Hashable, Sendable {
        let root: URL
        let rows: [Row]

        /// 提交条数（不含纯连线行）
        var commitCount: Int { rows.reduce(0) { $0 + ($1.commit == nil ? 0 : 1) } }
    }

    // MARK: - 解析

    /// 提交图字段格式：`%x00` 让图形前缀与元信息在前 NUL 处一刀切开
    private static let logFormat = "%x00%h%x00%D%x00%an%x00%ar%x00%s"

    /// 解析 `git log --graph --decorate --date=relative --pretty=format:<logFormat>` 的输出。
    /// 每行以图形前缀开头（`* `、`| * `、`|/`），前缀后是 NUL 分隔的 5 个字段；
    /// 不含 NUL 的行是纯连线行（merge 的 `|\`、`|/`），照样保留以维持树形
    static func parseLog(_ output: String) -> [Row] {
        output.split(separator: "\n").compactMap { line -> Row? in
            let parts = line.split(separator: "\0", maxSplits: 5, omittingEmptySubsequences: false)
            guard let head = parts.first else { return nil }
            let graph = head.trimmingCharacters(in: .whitespaces)
            // 只有前缀：纯连线行
            if parts.count == 1 { return graph.isEmpty ? nil : Row(graph: graph, commit: nil) }
            // 字段不足 5 个说明不是我们格式的行，丢弃
            guard parts.count == 6 else { return nil }
            return Row(graph: graph, commit: Commit(
                hash: String(parts[1]),
                decorations: parseDecorations(String(parts[2])),
                author: String(parts[3]),
                relativeDate: String(parts[4]),
                subject: String(parts[5])
            ))
        }
    }

    /// 拆分 `%D` 装饰串（`HEAD -> main, tag: v1.4.0, origin/main`）为各项。
    /// ponytail: 按 `", "` 切分，分支名里真带 `", "` 的极端情况会切成两项（git 自身也用这个分隔符展示）
    static func parseDecorations(_ text: String) -> [String] {
        text.isEmpty ? [] : text.components(separatedBy: ", ")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// 解析 `git show --name-status --pretty=format:` 的输出为改动文件列表。
    /// 每行形如 `M\tpath` 或 `R100\told\tnew`（状态列取首字母）
    static func parseChangedFiles(_ output: String) -> [ChangedFile] {
        output.split(separator: "\n").compactMap { line -> ChangedFile? in
            let columns = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard columns.count >= 2, let status = columns[0].first else { return nil }
            // 重命名/复制多一列原路径
            if columns.count >= 3 { return ChangedFile(status: String(status), path: columns[2], oldPath: columns[1]) }
            return ChangedFile(status: String(status), path: columns[1], oldPath: nil)
        }
    }

    // MARK: - 执行

    /// git 可执行文件；git 不存在时 `Process.run` 抛错，由调用方降级为空状态
    private static let gitPath = "/usr/bin/git"

    /// 目录所属仓库的根（`rev-parse --show-toplevel`）；不在仓库中或 git 不可用返回 nil
    static func repositoryRoot(for directory: URL) -> URL? {
        guard let output = run(["rev-parse", "--show-toplevel"], at: directory) else { return nil }
        let path = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : URL(fileURLWithPath: path)
    }

    /// 加载目录所属仓库的提交图；不在仓库中返回 nil。
    /// 仓库还没有任何提交时 git log 会失败，此时返回空的 `rows` 而不是 nil（区分「不在仓库」与「空仓库」）
    static func loadRepository(at directory: URL, limit: Int = 300) -> Repository? {
        guard let root = repositoryRoot(for: directory) else { return nil }
        let arguments = ["log", "--graph", "--all", "--decorate", "--date=relative",
                         "--pretty=format:\(logFormat)", "-n", String(limit)]
        return Repository(root: root, rows: parseLog(run(arguments, at: root) ?? ""))
    }

    /// 加载单个提交的改动文件；失败返回空列表
    static func loadChangedFiles(commit: String, in root: URL) -> [ChangedFile] {
        guard let output = run(["show", "--name-status", "--pretty=format:", commit], at: root) else { return [] }
        return parseChangedFiles(output)
    }

    /// 超时看门狗盒子：`Process` 不是 Sendable，包一层只让后台队列读 `isRunning` 并终止进程
    private final class Watchdog: @unchecked Sendable {
        let process: Process
        init(_ process: Process) { self.process = process }
    }

    /// 同步执行 git 子命令并读取标准输出；进程启动失败或非正常退出返回 nil。
    /// ponytail: 阻塞重载不响应 Swift 任务取消（要等结果或 5s 超时），调用方用取消标志丢弃旧结果
    private static func run(_ arguments: [String], at directory: URL, timeout: TimeInterval = 5) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: gitPath)
        // core.quotepath=false：中文等非 ASCII 路径原样输出，不转成 \344\270\255
        process.arguments = ["-C", directory.path, "-c", "core.quotepath=false"] + arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            print("[BitXplore] git \(arguments.first ?? "") 无法执行：\(error.localizedDescription)")
            return nil
        }
        let box = Watchdog(process)
        let watchdog = DispatchWorkItem {
            if box.process.isRunning { box.process.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        // 非 git 目录里 rev-parse 以 128 退出是正常路径，不刷诊断；只报被超时终止的情况
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            if process.terminationReason != .exit {
                print("[BitXplore] git \(arguments.first ?? "") 超时被终止")
            }
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }
}
