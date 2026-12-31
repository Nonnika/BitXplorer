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

    /// 解析 `git show --name-status -z` 的输出为改动文件列表。
    /// `-z` 用 NUL 分隔字段、路径不做 C 引号转义（含引号/反斜杠/制表符的路径才拿得到真实值）；
    /// 记录形如 `M\0path\0`，重命名/复制多一段原路径 `R100\0old\0new\0`。
    /// 取两段还是三段由状态首字母（R/C）决定，不按字段数猜——路径里带制表符时按列数猜会当成重命名。
    static func parseChangedFiles(_ output: String) -> [ChangedFile] {
        let fields = output.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var files: [ChangedFile] = []
        var index = 0
        while index + 1 < fields.count {
            // `--pretty=format:` 留出的空字段（某些 git 版本会在首条记录前补一个 NUL）
            if fields[index].isEmpty {
                index += 1
                continue
            }
            guard let status = fields[index].first else { break }
            let hasOldPath = status == "R" || status == "C"
            if hasOldPath {
                guard index + 2 < fields.count else { break }
                let oldPath = fields[index + 1]
                let newPath = fields[index + 2]
                index += 3
                guard !oldPath.isEmpty, !newPath.isEmpty else { continue }
                files.append(ChangedFile(status: String(status), path: newPath, oldPath: oldPath))
            } else {
                let path = fields[index + 1]
                index += 2
                guard !path.isEmpty else { continue }
                files.append(ChangedFile(status: String(status), path: path, oldPath: nil))
            }
        }
        return files
    }

    // MARK: - 执行

    /// git 可执行文件；git 不存在时 `Process.run` 抛错，由调用方降级为空状态
    private static let gitPath = "/usr/bin/git"

    /// 提交图加载结果：把「不在仓库 / git 失败 / 超时 / 取消」分开；
    /// `loaded` 且 `rows` 为空表示仓库还没有提交（空仓库），不是失败。
    enum LoadResult: Equatable, Sendable {
        case loaded(Repository)
        case notRepository
        case timedOut
        case cancelled
        case failed
    }

    /// 目录所属仓库的根（`rev-parse --show-toplevel`）；不在仓库中或 git 不可用返回 nil
    static func repositoryRoot(for directory: URL) -> URL? {
        guard case .root(let url) = rootOutcome(for: directory) else { return nil }
        return url
    }

    /// 仓库根解析结果：区分「不在仓库」与其它失败
    private enum RootOutcome {
        case root(URL)
        case notRepository
        case timedOut
        case cancelled
        case failed
    }

    private static func rootOutcome(for directory: URL) -> RootOutcome {
        switch run(["rev-parse", "--show-toplevel"], at: directory) {
        case .success(let output):
            let path = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return path.isEmpty ? .failed : .root(URL(fileURLWithPath: path))
        case .exit(let code):
            // 非仓库里 rev-parse 以 128 退出是正常路径，不是 git 坏了
            return code == 128 ? .notRepository : .failed
        case .timedOut: return .timedOut
        case .cancelled: return .cancelled
        }
    }

    /// 加载目录所属仓库的提交图；不在仓库中或 git 失败返回 nil（只关心有没有图的调用方用这个）。
    /// 需要区分「不在仓库 / 超时 / 失败 / 空仓库」时用 `loadRepositoryResult`。
    static func loadRepository(at directory: URL, limit: Int = 300) -> Repository? {
        if case .loaded(let repository) = loadRepositoryResult(at: directory, limit: limit) { return repository }
        return nil
    }

    /// 加载目录所属仓库的提交图，并把失败原因分开返回。
    /// 仓库还没有任何提交时算成功（`loaded` + 空 rows），与「不在仓库」「git 失败」不再混为一谈。
    static func loadRepositoryResult(at directory: URL, limit: Int = 300) -> LoadResult {
        let root: URL
        switch rootOutcome(for: directory) {
        case .root(let url): root = url
        case .notRepository: return .notRepository
        case .timedOut: return .timedOut
        case .cancelled: return .cancelled
        case .failed: return .failed
        }
        let arguments = ["log", "--graph", "--all", "--decorate", "--date=relative",
                         "--pretty=format:\(logFormat)", "-n", String(limit)]
        switch run(arguments, at: root) {
        case .success(let output):
            return .loaded(Repository(root: root, rows: parseLog(output)))
        case .exit:
            // 有的 git 版本在空仓库里 `log --all` 也会以 128 失败（本机 2.56 退出 0）：
            // `rev-parse --verify -q HEAD` 退出 1 说明连 HEAD 都没有，按空仓库算；其余失败照实返回
            if case .exit(1) = run(["rev-parse", "--verify", "-q", "HEAD"], at: root) {
                return .loaded(Repository(root: root, rows: []))
            }
            return .failed
        case .timedOut: return .timedOut
        case .cancelled: return .cancelled
        }
    }

    /// 加载单个提交的改动文件；失败返回空列表。
    /// `--diff-merges=first-parent`：merge 提交默认不输出改动，加上后按第一父提交给出它带入的文件。
    static func loadChangedFiles(commit: String, in root: URL) -> [ChangedFile] {
        let arguments = ["show", "--name-status", "-z", "--pretty=format:",
                         "--diff-merges=first-parent", commit]
        guard case .success(let output) = run(arguments, at: root) else { return [] }
        return parseChangedFiles(output)
    }

    /// git 子命令执行结果
    private enum CommandOutcome {
        /// 退出码 0，附标准输出
        case success(String)
        /// 非零退出或被信号终止（不是本服务超时造成的）；启动失败记为 -1
        case exit(Int32)
        /// 超过 timeout：已终止（必要时 SIGKILL）
        case timedOut
        /// 调用方任务已取消：放弃等待
        case cancelled
    }

    /// 进程收尾盒子：`Process` 不是 Sendable，包一层只让后台队列读 `isRunning` 并发信号
    private final class Watchdog: @unchecked Sendable {
        let process: Process
        init(_ process: Process) { self.process = process }

        /// 先 SIGTERM，宽限期后仍在跑就 SIGKILL ——
        /// 忽略 SIGTERM 或阻塞在写管道上的 git 不能一直挂着
        func terminate(grace: TimeInterval = 0.5) {
            guard process.isRunning else { return }
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + grace) { [self] in
                // 只在还是同一个活进程时补刀：已回收的 pid 可能被复用，isRunning 是唯一护栏
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
    }

    /// 同步执行 git 子命令并读取标准输出；启动失败、超时、非零退出分别返回。
    /// 读管道用分段 `poll` 轮询而不是 `readDataToEndOfFile()`：后者在孙进程仍持有写端时不会返回，
    /// 超时看门狗杀不掉阻塞中的读。这里把整个等待限制在 timeout（超时收尾最多再等 0.5s 宽限）内，
    /// 任务取消能在 0.2s 内生效。
    /// ponytail: 仍是同步阻塞调用（上限 timeout + 宽限）；调用方负责放到后台任务里并丢弃过期结果。
    private static func run(_ arguments: [String], at directory: URL, timeout: TimeInterval = 5) -> CommandOutcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: gitPath)
        // core.quotepath=false：中文等非 ASCII 路径原样输出，不转成 \344\270\255
        process.arguments = ["-C", directory.path, "-c", "core.quotepath=false"] + arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        // 从终端启动时会继承 stdin，git 可能读走终端输入或等输入
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            print("[BitXplore] git \(arguments.first ?? "") 无法执行：\(error.localizedDescription)")
            return .exit(-1)
        }

        let watchdog = Watchdog(process)
        let read = readAll(from: pipe.fileHandleForReading.fileDescriptor,
                           deadline: Date().addingTimeInterval(timeout))
        if read.timedOut || read.cancelled {
            watchdog.terminate()
            // 关掉读端：孙进程握着写端也不会再拖住收尾
            try? pipe.fileHandleForReading.close()
        }
        process.waitUntilExit()
        if read.timedOut {
            print("[BitXplore] git \(arguments.first ?? "") 超时（\(Int(timeout))s）已终止")
            return .timedOut
        }
        if read.cancelled { return .cancelled }
        guard process.terminationReason == .exit else {
            print("[BitXplore] git \(arguments.first ?? "") 被信号终止（\(process.terminationStatus)）")
            return .exit(-1)
        }
        guard process.terminationStatus == 0 else {
            // 非 git 目录里 rev-parse 以 128 退出是正常路径，由调用方按退出码判断，这里不刷诊断
            return .exit(process.terminationStatus)
        }
        return .success(String(decoding: read.data, as: UTF8.self))
    }

    /// 在 deadline 之前把管道读到 EOF：分段 `poll` 轮询，既不会像 `readDataToEndOfFile()` 那样
    /// 在写端未关闭时永远阻塞，也能让任务取消在 0.2s 内被看到。
    /// 返回已读数据、是否因超时放弃、是否因任务取消放弃——后两者为 true 时数据不完整，应丢弃。
    /// ponytail: 每 0.2s 醒一次看取消与截止时间；git 输出远达不到能让这个轮询变慢的量级。
    static func readAll(from descriptor: Int32, deadline: Date) -> (data: Data, timedOut: Bool, cancelled: Bool) {
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            if Task.isCancelled { return (output, false, true) }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return (output, true, false) }
            var pollDescriptor = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pollDescriptor, 1, Int32(min(remaining, 0.2) * 1000) + 1)
            if ready < 0 {
                if errno == EINTR { continue }
                return (output, false, false)
            }
            if ready == 0 { continue }
            let count = read(descriptor, &buffer, buffer.count)
            if count > 0 {
                output.append(contentsOf: buffer[0..<count])
            } else if count == 0 {
                return (output, false, false)  // 写端关闭：git 已结束
            } else if errno != EINTR {
                return (output, false, false)
            }
        }
    }
}
