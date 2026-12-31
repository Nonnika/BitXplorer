import SwiftUI

/// 右侧 Git 提交树面板：显示活动栏目录所属仓库的提交图（`git log --graph --all`），
/// 点击某条提交在其下方展开改动文件清单，再点一次收起
struct GitTreePanel: View {
    /// 活动栏当前目录；变化即重新解析仓库并刷新提交图
    let directory: URL

    /// 仓库快照；nil 表示不在 git 仓库中
    @State private var repository: GitTreeService.Repository?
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
        // 换目录/切活动栏：旧任务自动取消，结果丢弃
        .task(id: directory) { await reload() }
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
            emptyState("当前目录不在 Git 仓库中")
        }
    }

    /// 空状态（非 git 仓库、空仓库）：安静提示，不报错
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

    /// 解析目录所属仓库并加载提交图；换目录时本任务已被取消，结果直接丢弃
    private func reload() async {
        filesTask?.cancel()
        filesTask = nil
        expandedHash = nil
        changedFiles = []
        isLoadingFiles = false
        isLoading = true
        let url = directory
        let loaded = await Task.detached(priority: .utility) { GitTreeService.loadRepository(at: url) }.value
        guard !Task.isCancelled else { return }
        repository = loaded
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
            let files = await Task.detached(priority: .userInitiated) {
                GitTreeService.loadChangedFiles(commit: hash, in: root)
            }.value
            guard !Task.isCancelled, expandedHash == hash else { return }
            changedFiles = files
            isLoadingFiles = false
        }
    }
}
