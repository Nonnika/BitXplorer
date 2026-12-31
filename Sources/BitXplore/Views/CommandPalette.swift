import SwiftUI

/// 命令面板（⌘⌥P / Vim `:`）：`>> <路径>` 回车前往；`/名称[/范围][/类型]` 在当前目录下搜索（语法见 FileSearch）；
/// `%s/路径/目标/替换` 批量替换文件名中的文字即改名（语法见 TextReplace），先预览，回车执行
struct CommandPalette: View {
    /// 面板显隐；回车执行完或按 Esc 时置 false
    @Binding var isPresented: Bool
    /// 相对路径与文件搜索的基准目录（活动栏当前目录）
    let currentURL: URL
    /// 打开时预填的内容（`/` 直接进入文件搜索）
    var initialText = ""
    /// 确认路径或选中搜索结果后回调目标 URL
    let onOpen: (URL) -> Void

    // MARK: - 状态

    @State private var text = ""
    /// 输入框焦点：面板一出现就抢焦点
    @State private var isFocused = true
    @State private var matches: [URL] = []
    @State private var highlighted = 0
    /// 搜索或改名预览是否进行中（决定提示文案，并挡住重复提交）
    @State private var isSearching = false
    /// 批量改名：预览（或执行后）的结果、执行出错信息、是否已执行
    @State private var changes: [TextReplace.Change] = []
    @State private var replaceIssue: String?
    @State private var hasReplaced = false
    /// 一次输入解析的全部结果：text 变化时算一次，body 反复求值不再重复 parse / 编译正则
    @State private var parsed = PaletteInput()
    /// 正在执行的落盘改名任务：输入变化 / 切目录 / 面板关闭时取消，旧结果不覆盖新状态
    @State private var applyTask: Task<Void, Never>?
    /// 是否正在落盘改名（与搜索/预览的 isSearching 分开，避免旧任务回落污染）
    @State private var isApplying = false

    /// 搜索结果上限：只展示前 N 条，避免大目录全量渲染
    private nonisolated static let maxMatches = 50
    /// `$(命令)` 内嵌搜索最多取用的匹配数：上限避免宽泛模式在 home 下全量物化/排序
    private nonisolated static let maxCommandMatches = 1000

    // MARK: - 派生解析结果

    /// 去空白后的全部输入，空则整个提示区不显示
    private var trimmed: String { parsed.trimmed }
    /// `>>` 后的目标路径（尚未解析成 URL）
    private var targetPath: String? { parsed.targetPath }
    /// 目标路径解析出的 URL，解析不出则为 nil
    private var resolved: URL? { parsed.resolved }
    /// 文件搜索的解析结果（含语法错误）
    private var query: Result<FileSearch, FileSearch.ParseError>? { parsed.query }
    /// 批量改名的解析结果（含语法错误）
    private var replace: Result<TextReplace, TextReplace.ParseError>? { parsed.replace }
    /// 语法合法、可执行的改名操作
    private var replaceOp: TextReplace? { parsed.replaceOp }
    /// 语法合法、可执行的搜索条件
    private var search: FileSearch? { parsed.search }

    // MARK: - 输入解析

    /// `>> <路径>` 提取目标路径（不含前缀 `>>` 与两侧空白）
    nonisolated static func goPath(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(">>") else { return nil }
        return trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
    }

    /// `/…` 解析为文件搜索条件（去掉前导 `/`）；不是搜索语法时返回 nil
    nonisolated static func searchQuery(_ text: String) -> Result<FileSearch, FileSearch.ParseError>? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return nil }
        return FileSearch.parse(trimmed.dropFirst())
    }

    /// `$(命令)` 内嵌命令的结果：文件搜索取前若干匹配（有上限，避免全量物化），路径取其本身
    nonisolated static func files(for command: String, base: URL) throws(TextReplace.ParseError) -> [URL] {
        switch searchQuery(command) {
        case .success(let search)?:
            return search.find(in: base, limit: Self.maxCommandMatches)
        case .failure(let error)?:
            throw .invalid(error.message)
        case nil:
            let path = goPath(from: command) ?? command
            guard let url = FileSystemService.resolve(path, relativeTo: base) else {
                throw .invalid("找不到「\(command)」")
            }
            return [url]
        }
    }

    // MARK: - 界面

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: inputIconName)
                    .foregroundStyle(.secondary)
                HighlightedField(
                    text: $text,
                    prompt: "轻触输入",
                    font: .preferredFont(forTextStyle: .title3),
                    isFocused: $isFocused,
                    tokens: { CommandSyntax.tokens($0) },
                    onSubmit: submit,
                    onArrow: { delta in
                        guard search != nil, !matches.isEmpty else { return false }
                        highlighted = min(max(highlighted + delta, 0), matches.count - 1)
                        return true
                    },
                    onCancel: closePalette
                )
            }
            .padding(14)

            // 空输入时只显示输入框
            if !trimmed.isEmpty {
                Divider()

                if search != nil, !matches.isEmpty {
                    results
                } else if replaceOp != nil, !changes.isEmpty {
                    changeList
                } else {
                    hint
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(width: 560)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .shadow(color: .black.opacity(0.15), radius: 20, y: 8)
        .onAppear {
            text = initialText
            isFocused = true
            parsed = PaletteInput(text: text, base: currentURL)
        }
        .onExitCommand { closePalette() }
        .onChange(of: text) {
            cancelApply()
            hasReplaced = false
            parsed = PaletteInput(text: text, base: currentURL)
        }
        .onChange(of: currentURL) {
            cancelApply()
            hasReplaced = false
            parsed = PaletteInput(text: text, base: currentURL)
        }
        .onDisappear { cancelApply() }
        .task(id: search) { await runSearch() }
        .task(id: replaceOp) { await runPreview() }
    }

    /// 输入框左侧图标：按当前输入属于改名 / 搜索 / 前往 / 普通指令切换
    private var inputIconName: String {
        if replace != nil { return "arrow.left.arrow.right" }
        if query != nil { return "magnifyingglass" }
        if targetPath != nil { return "arrow.right.circle" }
        return "command"
    }

    /// 搜索结果列表，选中项自动滚入可视区
    private var results: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(Array(matches.enumerated()), id: \.element) { index, url in
                        resultRow(url, isHighlighted: index == highlighted)
                            .id(url)
                            .onTapGesture {
                                highlighted = index
                                submit()
                            }
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: 320)
            .onChange(of: highlighted) {
                if matches.indices.contains(highlighted) { proxy.scrollTo(matches[highlighted]) }
            }
        }
    }

    /// 改名结果列表：未执行时显示预览与冲突原因，已执行时显示改名后的名称
    private var changeList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(changes, id: \.url) { change in
                        if hasReplaced, change.problem == nil {
                            resultRow(
                                change.url.deletingLastPathComponent().appendingPathComponent(change.newName),
                                isHighlighted: false,
                                detail: "已改名"
                            )
                        } else {
                            resultRow(
                                change.url,
                                isHighlighted: false,
                                detail: change.problem ?? "→ \(change.newName)"
                            )
                        }
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: 280)
            Divider()
            Text(replaceSummary)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
        }
    }

    /// 改名列表底部的状态行
    private var replaceSummary: String {
        let skipped = changes.count { $0.problem != nil }
        let ok = changes.count - skipped
        let skipNote = skipped == 0 ? "" : "，\(skipped) 个跳过"
        if hasReplaced { return "已重命名 \(ok) 个文件\(skipNote)，回车关闭" }
        if isApplying || isSearching { return "正在改名…" }
        return ok == 0 ? "没有可改名的文件" : "回车重命名 \(ok) 个文件\(skipNote)"
    }

    /// 单条结果的通用行：文件图标 + 名称 + 相对路径，右侧可挂一段说明
    private func resultRow(_ url: URL, isHighlighted: Bool, detail: String? = nil) -> some View {
        HStack(spacing: 8) {
            Image(nsImage: IconCache.icon(path: url.path, fileExtension: url.pathExtension))
                .resizable()
                .frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(url.lastPathComponent)
                    .lineLimit(1)
                Text(relativePath(url))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isHighlighted ? Color.accentColor.opacity(0.25) : .clear, in: .rect(cornerRadius: 8))
        .contentShape(Rectangle())
    }

    /// 结果所在目录，相对当前目录显示
    private func relativePath(_ url: URL) -> String {
        let parent = url.deletingLastPathComponent().path
        let base = currentURL.standardizedFileURL.path
        guard parent.hasPrefix(base) else { return parent }
        let rest = parent.dropFirst(base.count).drop { $0 == "/" }
        return rest.isEmpty ? "当前目录" : String(rest)
    }

    /// 结果区为空时的提示：语法说明、解析/执行错误，或前往路径的预览
    @ViewBuilder
    private var hint: some View {
        if let replace {
            switch replace {
            case .failure(.incomplete):
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "%s/<路径 | $(命令)>/<目标>/<替换>")
                    Text(verbatim: "目标：文字  *  $REGX(正则)    变量：$FILENAME  $SUFFIX  $DATETIME(yy/mm/dd)    转义：\\/  \\$  \\*  \\\\")
                        .font(.caption)
                }
                .foregroundStyle(.secondary)
            case .failure(let error):
                Label(error.message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.secondary)
            case .success:
                if let replaceIssue {
                    Label(replaceIssue, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.secondary)
                } else {
                    Text(isSearching ? "正在查找…" : "文件名中没有要替换的文字")
                        .foregroundStyle(.secondary)
                }
            }
        } else if let query {
            switch query {
            case .failure(let error):
                Label(error.message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.secondary)
            case .success where search == nil:
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "/<名称>[/g | d:N][/f | d]")
                    Text(verbatim: "名称：文字  *  \\*  $REGX(正则)")
                        .font(.caption)
                }
                .foregroundStyle(.secondary)
            case .success:
                Text(isSearching ? "正在搜索…" : "没有找到匹配的项目")
                    .foregroundStyle(.secondary)
            }
        } else if let path = targetPath {
            if path.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: ">> <路径>")
                    Text(verbatim: "支持绝对路径、~、相对路径、引号、file://、终端转义")
                        .font(.caption)
                }
                .foregroundStyle(.secondary)
            } else if let url = resolved {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("前往「\(url.path == "/" ? "Macintosh HD" : url.lastPathComponent)」")
                        Text(url.path)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                } icon: {
                    Image(systemName: "arrow.right.circle.fill")
                        .foregroundStyle(.tint)
                }
            } else {
                Label("找不到「\(path)」", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.secondary)
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text("没有匹配的指令")
                Text(verbatim: ">> <路径>    /<名称>[/g | d:N][/f | d]    %s/<路径>/<目标>/<替换>")
                    .font(.caption)
            }
            .foregroundStyle(.secondary)
        }
    }

    // MARK: - 搜索与改名

    /// 输入变化即取消上一轮；停顿 80ms 后流式接收结果
    private func runSearch() async {
        highlighted = 0
        guard let search else {
            matches = []
            return
        }
        isSearching = true
        defer { isSearching = false }
        try? await Task.sleep(for: .milliseconds(80))
        guard !Task.isCancelled else { return }
        matches = []
        for await batch in search.stream(in: currentURL, limit: Self.maxMatches) {
            guard !Task.isCancelled else { return }
            let room = Self.maxMatches - matches.count
            guard room > 0 else { break }
            matches.append(contentsOf: batch.prefix(room))
        }
    }

    /// 预览：输入停顿 250ms 后在后台找出要改的文件，不写入
    private func runPreview() async {
        changes = []
        replaceIssue = nil
        hasReplaced = false
        guard let op = replaceOp else { return }
        isSearching = true
        defer { isSearching = false }
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        let result = await replaceResult(op, write: false)
        guard !Task.isCancelled else { return }
        show(result)
    }

    /// 在后台线程跑改名；`write = false` 只出预览，`true` 才真正落盘。取消会传给后台任务，批内剩余文件不再改
    private func replaceResult(
        _ op: TextReplace,
        write: Bool
    ) async -> Result<[TextReplace.Change], TextReplace.ParseError> {
        let base = currentURL
        let worker = Task.detached(priority: .userInitiated) {
            Result { () throws(TextReplace.ParseError) in
                try op.run(
                    write: write,
                    command: { cmd throws(TextReplace.ParseError) in try Self.files(for: cmd, base: base) },
                    resolve: { FileSystemService.resolve($0, relativeTo: base) }
                )
            }
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    /// 取消进行中的落盘改名（输入变化、切目录或面板关闭时调用）
    private func cancelApply() {
        guard let task = applyTask else { return }
        task.cancel()
        applyTask = nil
        isApplying = false
    }

    /// 关闭面板：落盘改名进行中时不静默关闭，等结果展示后再关
    private func closePalette() {
        guard !isApplying else {
            NSSound.beep()
            return
        }
        isPresented = false
    }

    /// 把改名结果落到状态里：成功写列表，失败写错误信息
    private func show(_ result: Result<[TextReplace.Change], TextReplace.ParseError>) {
        switch result {
        case .success(let found): changes = found
        case .failure(let error): replaceIssue = error.message
        }
    }

    /// 回车：改名模式执行改名（改完再回车关闭）、搜索模式打开命中项、否则前往路径
    private func submit() {
        if replace != nil {
            if hasReplaced {
                isPresented = false
                return
            }
            guard let op = replaceOp, changes.contains(where: { $0.problem == nil }),
                  !isSearching, !isApplying else {
                NSSound.beep()
                return
            }
            applyTask?.cancel()
            isApplying = true
            applyTask = Task {
                let result = await replaceResult(op, write: true)
                guard !Task.isCancelled, applyTask != nil else { return }
                applyTask = nil
                isApplying = false
                hasReplaced = true
                show(result)
            }
            return
        }
        if query != nil {
            guard search != nil, matches.indices.contains(highlighted) else {
                NSSound.beep()
                return
            }
            isPresented = false
            onOpen(matches[highlighted])
            return
        }
        guard let url = resolved else {
            NSSound.beep()
            return
        }
        isPresented = false
        onOpen(url)
    }
}

/// 命令面板输入的解析结果集合（在 text 变化时一次算好）
private struct PaletteInput: Equatable {
    var trimmed = ""
    var query: Result<FileSearch, FileSearch.ParseError>?
    var search: FileSearch?
    var replace: Result<TextReplace, TextReplace.ParseError>?
    var replaceOp: TextReplace?
    var targetPath: String?
    var resolved: URL?

    /// 空的初始解析结果（面板尚未输入任何内容）
    init() {}

    /// 一次性解析输入：搜索条件、改名操作与目标路径各自独立，可同时存在
    init(text: String, base: URL) {
        trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        query = CommandPalette.searchQuery(text)
        if case .success(let search)? = query, search != FileSearch(parts: [""]) {
            self.search = search
        }
        // `%s/` 开头为批量改名；只去掉开头空白，替换文本末尾的空格要保留
        let input = text.drop { $0.isWhitespace }
        if input.hasPrefix("%s/") {
            let parsedReplace = TextReplace.parse(input.dropFirst(3))
            replace = parsedReplace
            replaceOp = try? parsedReplace.get()
        }
        targetPath = CommandPalette.goPath(from: text)
        if let path = targetPath, !path.isEmpty {
            resolved = FileSystemService.resolve(path, relativeTo: base)
        }
    }
}
