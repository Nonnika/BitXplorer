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

    /// 与 `repository` 一起算好的逐行图形结构与列宽：只在加载完成时算一次，重绘不再重复解析
    @State private var shapes: [GraphShape] = []
    @State private var graphColumnWidth: CGFloat = 0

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
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: 6))
            Text(repository?.root.lastPathComponent ?? "Git 提交树")
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if repoRoot != nil {
                Button {
                    Task { await loadLog() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("刷新提交图")
                .accessibilityLabel("刷新提交图")
            }
            if let repository, repository.commitCount > 0 {
                Text("\(repository.commitCount)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.07), in: Capsule())
                    .help("\(repository.commitCount) 个提交")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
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
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(Array(repository.rows.enumerated()), id: \.offset) { index, row in
                    if let commit = row.commit {
                        CommitRow(
                            commit: commit,
                            shape: shapes[index],
                            graphColumnWidth: graphColumnWidth,
                            isExpanded: expandedHash == commit.hash,
                            isLoadingFiles: isLoadingFiles,
                            changedFiles: changedFiles,
                            onToggle: { toggleCommit(commit.hash) }
                        )
                    } else {
                        // 纯连线行：只画图形前缀，保持树的连续性
                        connectorRow(shapes[index])
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    /// 纯连线行（merge 的 `|\`、`|/`）：只画图形前缀撑起整行高度
    private func connectorRow(_ shape: GraphShape) -> some View {
        Color.clear
            .frame(maxWidth: .infinity, minHeight: 14)
            .background(alignment: .leading) {
                GraphColumn(shape: shape, isCommitRow: false, isHighlighted: false, isHead: false)
                    .frame(width: graphColumnWidth)
                    .padding(.leading, 10)
            }
            .padding(.horizontal, 4)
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
            shapes = []
            graphColumnWidth = 0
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
            shapes = []
            graphColumnWidth = 0
            loadMessage = nil
            isLoading = false
            return
        }
        repository = nil
        shapes = []
        graphColumnWidth = 0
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
            shapes = GraphShape.shapes(for: loaded.rows)
            graphColumnWidth = CGFloat(loaded.rows.map(\.graph.count).max() ?? 0) * GraphColumn.cellWidth
        case .notRepository:
            repository = nil
            shapes = []
            graphColumnWidth = 0
        case .timedOut:
            repository = nil
            shapes = []
            graphColumnWidth = 0
            loadMessage = "读取 Git 仓库超时"
        case .failed:
            repository = nil
            shapes = []
            graphColumnWidth = 0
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

// MARK: - 提交行

/// 单条提交行：左侧图形列（矢量绘制），右侧标题与元信息；悬停高亮，点击展开/收起改动文件。
/// 拆成独立视图后悬停状态只影响本行，不会带着整个面板一起重绘
private struct CommitRow: View {
    let commit: GitTreeService.Commit
    let shape: GraphShape
    let graphColumnWidth: CGFloat
    let isExpanded: Bool
    let isLoadingFiles: Bool
    let changedFiles: [GitTreeService.ChangedFile]
    let onToggle: () -> Void

    @State private var isHovering = false

    private var isHead: Bool { commit.decorations.contains { $0.hasPrefix("HEAD") } }

    var body: some View {
        Button {
            withAnimation(.easeOut(duration: 0.12)) { onToggle() }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(commit.hash)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 4))
                    Text(commit.subject)
                        .font(.callout.weight(isHead ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                HStack(spacing: 4) {
                    ForEach(commit.decorations, id: \.self) { DecorationBadge(text: $0) }
                    Text(commit.author)
                        .foregroundStyle(.secondary)
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text(commit.relativeDate)
                        .foregroundStyle(.secondary)
                        .layoutPriority(1)
                    Spacer(minLength: 0)
                }
                .font(.caption2)
                .lineLimit(1)

                if isExpanded { changedFileList }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, graphColumnWidth + 16)
        .padding(.trailing, 10)
        .padding(.vertical, 5)
        .background(alignment: .leading) {
            GraphColumn(shape: shape, isCommitRow: true, isHighlighted: isExpanded, isHead: isHead)
                .frame(width: graphColumnWidth)
                .padding(.leading, 10)
        }
        .background(rowBackground, in: RoundedRectangle(cornerRadius: 6))
        .padding(.horizontal, 4)
        .onHover { isHovering = $0 }
    }

    /// 行底色：展开用强调色，悬停给一层淡灰，其余透明
    private var rowBackground: Color {
        if isExpanded { return Color.accentColor.opacity(0.10) }
        if isHovering { return Color.primary.opacity(0.05) }
        return .clear
    }

    // MARK: - 改动文件

    @ViewBuilder
    private var changedFileList: some View {
        Group {
            if isLoadingFiles {
                ProgressView()
                    .controlSize(.mini)
            } else if changedFiles.isEmpty {
                Text("没有文件改动")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(changedFiles, id: \.self) { file in
                        HStack(spacing: 6) {
                            Text(file.status)
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(statusColor(file.status))
                                .frame(width: 16, height: 16)
                                .background(statusColor(file.status).opacity(0.16),
                                            in: RoundedRectangle(cornerRadius: 4))
                            Text(file.oldPath.map { "\($0) → \(file.path)" } ?? file.path)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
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
}

// MARK: - 图形列

/// 一行的图形结构与相邻行的上下连接关系：git 的图形前缀里，泳道占偶数位、两泳道间的斜向连线占奇数位。
/// 竖线是否贯通本行要看相邻行的同泳道是否也有端点，由此线段自然收在枝梢的圆点处
private struct GraphShape {
    /// 该行原始图形前缀
    let graph: String
    /// 该行顶边接入的泳道
    let topLanes: Set<Int>
    /// 该行底边接出的泳道
    let bottomLanes: Set<Int>

    /// 逐行解析原始前缀，再按相邻行裁剪上下连接
    static func shapes(for rows: [GitTreeService.Row]) -> [GraphShape] {
        var rawTop: [Set<Int>] = []
        var rawBottom: [Set<Int>] = []
        for row in rows {
            var top: Set<Int> = []
            var bottom: Set<Int> = []
            for (index, char) in row.graph.enumerated() {
                switch char {
                case "*", "|":
                    let lane = index / 2
                    top.insert(lane)
                    bottom.insert(lane)
                case "\\":
                    // 向下分叉：上接左泳道，下接右泳道
                    let lane = (index - 1) / 2
                    top.insert(lane)
                    bottom.insert(lane + 1)
                case "/":
                    // 向下合流：上接右泳道，下接左泳道
                    let lane = (index - 1) / 2
                    top.insert(lane + 1)
                    bottom.insert(lane)
                default:
                    break
                }
            }
            rawTop.append(top)
            rawBottom.append(bottom)
        }
        return rows.indices.map { index in
            let prevBottom = index > 0 ? rawBottom[index - 1] : []
            let nextTop = index + 1 < rows.count ? rawTop[index + 1] : []
            return GraphShape(graph: rows[index].graph,
                              topLanes: rawTop[index].intersection(prevBottom),
                              bottomLanes: rawBottom[index].intersection(nextTop))
        }
    }
}

/// 提交图图形列：矢量重绘 git 的 `*` `|` `/` `\` 前缀，竖线贯通整行高度、按泳道着色
private struct GraphColumn: View {
    let shape: GraphShape
    /// 提交行：圆点对齐首行文字；纯连线行：整行垂直居中
    let isCommitRow: Bool
    /// 选中展开：整列用强调色高亮
    let isHighlighted: Bool
    /// HEAD 提交：圆点外加一圈描边
    let isHead: Bool

    /// 单个字符格宽（泳道间距 = 2 格）
    static let cellWidth: CGFloat = 5
    /// 泳道配色循环：按列索引取色，分支由此可辨
    nonisolated private static let palette: [Color] = [.blue, .green, .orange, .purple, .teal, .pink]

    var body: some View {
        Canvas { context, size in
            let lanePitch = Self.cellWidth * 2
            let height = size.height
            let dotY: CGFloat = isCommitRow ? 14.5 : height / 2
            func laneX(_ lane: Int) -> CGFloat { (CGFloat(lane) + 0.5) * lanePitch }
            func color(_ lane: Int) -> Color {
                if isHighlighted { return .accentColor }
                return Self.palette[max(0, lane) % Self.palette.count]
            }
            func stroke(_ path: Path, _ lane: Int) {
                context.stroke(path, with: .color(color(lane)),
                               style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            }

            for (index, char) in shape.graph.enumerated() {
                switch char {
                case "*", "|":
                    let lane = index / 2
                    var path = Path()
                    if shape.topLanes.contains(lane) {
                        path.move(to: CGPoint(x: laneX(lane), y: -0.5))
                        path.addLine(to: CGPoint(x: laneX(lane), y: dotY))
                    }
                    if shape.bottomLanes.contains(lane) {
                        path.move(to: CGPoint(x: laneX(lane), y: dotY))
                        path.addLine(to: CGPoint(x: laneX(lane), y: height + 0.5))
                    }
                    if !path.isEmpty { stroke(path, lane) }
                    if char == "*" {
                        let radius: CGFloat = 3.2
                        let rect = CGRect(x: laneX(lane) - radius, y: dotY - radius,
                                          width: radius * 2, height: radius * 2)
                        context.fill(Path(ellipseIn: rect), with: .color(color(lane)))
                        if isHead {
                            context.stroke(Path(ellipseIn: rect.insetBy(dx: -2, dy: -2)),
                                           with: .color(color(lane).opacity(0.45)), lineWidth: 1.2)
                        }
                    }
                case "\\":
                    let lane = (index - 1) / 2
                    var path = Path()
                    path.move(to: CGPoint(x: laneX(lane), y: -0.5))
                    path.addLine(to: CGPoint(x: laneX(lane + 1), y: height + 0.5))
                    stroke(path, lane)
                case "/":
                    let lane = (index - 1) / 2
                    var path = Path()
                    path.move(to: CGPoint(x: laneX(lane + 1), y: -0.5))
                    path.addLine(to: CGPoint(x: laneX(lane), y: height + 0.5))
                    stroke(path, lane)
                case "-", "_":
                    let lane = (index - 1) / 2
                    var path = Path()
                    path.move(to: CGPoint(x: laneX(lane), y: dotY))
                    path.addLine(to: CGPoint(x: laneX(lane + 1), y: dotY))
                    stroke(path, lane)
                default:
                    break
                }
            }
        }
    }
}

// MARK: - 装饰徽标

/// 分支 / tag 装饰的小徽标：本地分支、远端分支与 tag 各用符号与色调区分
private struct DecorationBadge: View {
    let text: String

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: symbol)
                .font(.system(size: 8, weight: .semibold))
            Text(label)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(tint)
        .padding(.horizontal, 5)
        .padding(.vertical, 1.5)
        .background(tint.opacity(0.14), in: Capsule())
    }

    /// 显示文本：`HEAD -> main` 取箭头后的分支名，`tag: v1.0` 去掉前缀
    private var label: String {
        if let range = text.range(of: " -> ") { return String(text[range.upperBound...]) }
        if text.hasPrefix("tag: ") { return String(text.dropFirst(5)) }
        return text
    }

    private var symbol: String {
        if text.contains(" -> ") { return "arrow.triangle.branch" }
        if text.hasPrefix("tag: ") { return "tag.fill" }
        if text.contains("/") { return "globe" }
        return "arrow.triangle.branch"
    }

    private var tint: Color {
        if text.hasPrefix("tag: ") { return .orange }
        if text.contains(" -> ") { return .blue }
        if text.contains("/") { return .teal }
        return .blue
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
