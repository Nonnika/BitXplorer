import SwiftUI

/// 右侧 Git 提交树面板：显示活动栏目录所属仓库的提交图（`git log --graph --all`），
/// 点击某条提交在其下方展开改动文件清单，再点一次收起
struct GitTreePanel: View {
    /// 活动栏当前目录；变化时先廉价解析所属仓库根，根不变就不重跑提交图
    let directory: URL

    /// 当前目录所属仓库根；nil 表示不在仓库或尚未解析
    @State private var repoRoot: URL?
    /// 是否已完成首次仓库根解析（避免初始 nil 任务提前显示「不在 Git 仓库中」）
    @State private var hasResolvedRoot = false
    /// 仓库快照；nil 表示不在 git 仓库中或读取失败
    @State private var repository: GitTreeService.Repository?
    /// 读取失败时的提示文案（超时/其它失败）；nil 按「不在 Git 仓库中」显示
    @State private var loadMessage: String?
    /// 首次解析完成前不显示空状态，避免闪一下「不在 Git 仓库中」
    @State private var isLoading = true
    /// 展开改动文件的提交 hash（nil 为全部收起）
    @State private var expandedHash: String?
    @State private var changedFiles: [GitTreeService.ChangedFile] = []
    @State private var isLoadingFiles = false
    /// 改动文件的加载任务：切换提交/换目录时取消，旧结果不覆盖新选择
    @State private var filesTask: Task<Void, Never>?

    /// 图形前缀列宽（按最长前缀补齐），保证右侧信息纵向对齐
    private var graphWidth: Int { repository?.rows.map(\.graph.count).max() ?? 0 }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .background(.background)
        // 仅换目录：解析所属仓库根（缓存命中或仍在已知仓库内时几乎零成本）
        .task(id: directory) { await resolveRepository() }
        // 仅仓库根变化：重跑提交图；同仓库内换目录不再重跑 git log
        .task(id: repoRoot) { await loadLog() }
        .onDisappear { filesTask?.cancel() }
    }

    // MARK: - 头部

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.triangle.branch")
                .foregroundStyle(.secondary)
            Text(repository?.root.lastPathComponent ?? "Git 提交树")
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if let repository, repository.commitCount > 0 {
                Text("\(repository.commitCount) 个提交")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .layoutPriority(1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    // MARK: - 内容

    @ViewBuilder
    private var content: some View {
        if isLoading {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let repository {
            if repository.rows.isEmpty {
                emptyState("仓库暂无提交")
            } else {
                commitGraph(repository)
            }
        } else {
            emptyState(loadMessage ?? "当前目录不在 Git 仓库中")
        }
    }

    /// 空状态（非 git 仓库、空仓库、读取失败）：安静提示，不报错
    private func emptyState(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func commitGraph(_ repository: GitTreeService.Repository) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(repository.rows.enumerated()), id: \.offset) { _, row in
                    if let commit = row.commit {
                        commitRow(commit, graph: row.graph)
                    } else {
                        // 纯连线行：只画图形前缀，保持树的连续性
                        HStack(alignment: .top, spacing: 6) {
                            Text(paddedGraph(row.graph))
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.tertiary)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    /// 一条提交：左侧图形前缀（等宽、补齐宽度），右侧标题与元信息；点击展开/收起改动文件
    private func commitRow(_ commit: GitTreeService.Commit, graph: String) -> some View {
        let isExpanded = expandedHash == commit.hash
        return HStack(alignment: .top, spacing: 6) {
            Text(paddedGraph(graph))
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(isExpanded ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))

            VStack(alignment: .leading, spacing: 2) {
                // 只把标题区做成按钮：展开后的改动文件列表点上去不会误收起
                Button {
                    toggleCommit(commit.hash)
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(commit.hash)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Text(commit.subject)
                                .font(.callout)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        Text(metadata(of: commit))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isExpanded { changedFileList }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(isExpanded ? Color.accentColor.opacity(0.12) : .clear)
    }

    /// 图形前缀补空格到最长前缀的宽度：所有行的元信息从同一列起排
    private func paddedGraph(_ graph: String) -> String {
        graph + String(repeating: " ", count: max(0, graphWidth - graph.count))
    }

    /// 元信息行：装饰（分支/tag）· 作者 · 相对时间
    private func metadata(of commit: GitTreeService.Commit) -> String {
        (commit.decorations + [commit.author, commit.relativeDate]).joined(separator: " · ")
    }

    // MARK: - 改动文件

    @ViewBuilder
    private var changedFileList: some View {
        if isLoadingFiles {
            ProgressView()
                .controlSize(.mini)
                .padding(.vertical, 2)
        } else if changedFiles.isEmpty {
            Text("没有文件改动")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 2)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(changedFiles, id: \.self) { file in
                    HStack(spacing: 6) {
                        Text(file.status)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(statusColor(file.status))
                            .frame(width: 10, alignment: .leading)
                        Text(file.oldPath.map { "\($0) → \(file.path)" } ?? file.path)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(.bottom, 4)
        }
    }

    /// 状态字母配色：新增绿、修改蓝、删除红、重命名/复制紫，其余次要色
    private func statusColor(_ status: String) -> Color {
        switch status {
        case "A": .green
        case "M": .blue
        case "D": .red
        case "R", "C": .purple
        default: .secondary
        }
    }

    // MARK: - 加载

    /// 解析当前目录所属仓库根并更新 `repoRoot`：命中会话缓存时不跑 git，
    /// 只有根变化才会触发 `loadLog` 重跑提交图
    private func resolveRepository() async {
        let url = directory
        let path = url.standardizedFileURL.path
        let root: URL?
        if let cached = RepositoryRootCache.entries[path] {
            switch cached {
            case .repo(let cachedRoot): root = cachedRoot
            case .notRepository: root = nil
            }
        } else {
            let worker = Task.detached(priority: .utility) { Self.rootSync(for: url) }
            let found = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else { return }
            let entry = found.map { RepositoryRootCache.Entry.repo($0) } ?? .notRepository
            RepositoryRootCache.entries[path] = entry
            root = found
        }
        guard !Task.isCancelled else { return }
        hasResolvedRoot = true
        if root != repoRoot {
            repoRoot = root
        } else if root == nil {
            // 初始或再次解析到「不在仓库」，直接收尾避免停在转圈
            repository = nil
            loadMessage = nil
            isLoading = false
        }
    }

    /// 同步解析仓库根（供后台任务调用；外层 worker 取消时 git 子进程随之终止）
    private nonisolated static func rootSync(for url: URL) -> URL? {
        GitTreeService.repositoryRoot(for: url)
    }

    /// 加载当前仓库的提交图；换仓库根时取消旧任务并清空旧显示
    private func loadLog() async {
        filesTask?.cancel()
        filesTask = nil
        expandedHash = nil
        changedFiles = []
        isLoadingFiles = false
        guard hasResolvedRoot else { return }
        guard let root = repoRoot else {
            repository = nil
            loadMessage = nil
            isLoading = false
            return
        }
        repository = nil
        loadMessage = nil
        isLoading = true
        let worker = Task.detached(priority: .utility) { GitTreeService.loadRepositoryResult(at: root) }
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled, repoRoot == root else { return }
        switch result {
        case .loaded(let loaded):
            repository = loaded
        case .notRepository:
            repository = nil
        case .timedOut:
            repository = nil
            loadMessage = "读取 Git 仓库超时"
        case .failed:
            repository = nil
            loadMessage = "无法读取 Git 仓库"
        case .cancelled:
            return
        }
        isLoading = false
    }

    /// 点击提交：展开改动文件；再点一次收起；切换提交时取消上一次加载
    private func toggleCommit(_ hash: String) {
        let collapsing = expandedHash == hash
        filesTask?.cancel()
        filesTask = nil
        changedFiles = []
        expandedHash = collapsing ? nil : hash
        guard !collapsing, let root = repository?.root else { return }
        isLoadingFiles = true
        filesTask = Task {
            let worker = Task.detached(priority: .userInitiated) {
                GitTreeService.loadChangedFiles(commit: hash, in: root)
            }
            let files = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, expandedHash == hash else { return }
            changedFiles = files
            isLoadingFiles = false
        }
    }
}

/// 目录路径 → 所属仓库根的会话缓存：同一路径只跑一次 `git rev-parse`（含「不在仓库」）
@MainActor
private enum RepositoryRootCache {
    enum Entry {
        case repo(URL)
        case notRepository
    }

    static var entries: [String: Entry] = [:]
}
