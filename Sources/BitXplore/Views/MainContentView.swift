import AppKit
import SwiftUI

/// 主内容视图 - 整合原生工具栏、搜索，承载单栏/双栏（⌘D）文件面板
struct MainContentView: View {
    @Binding var panes: [Pane]
    @Binding var activePane: Int
    let isDualPane: Bool
    /// 双栏时左栏占比（⌘[ / ⌘] 或拖动分隔条调整）
    @Binding var splitFraction: CGFloat
    /// ⌘F 递增，聚焦工具栏搜索框
    let searchFocusTrigger: Int
    /// ⌘⌥P 递增，开/关命令面板
    let paletteTrigger: Int
    @Binding var clipboardURLs: [URL]
    @Binding var clipboardIsCut: Bool
    @Binding var showHiddenFiles: Bool
    /// 右侧 Git 提交树面板开关（⌘⌥G / 工具栏按钮）
    @Binding var showGitTree: Bool
    let fsService: FileSystemService
    /// App 级操作（粘贴/废纸篓）完成后递增，触发重新加载
    let refreshTick: Int
    let onNewFolder: () -> Void

    /// 递增即请求把键盘焦点交给 activePane 的列表（初值 1：启动时聚焦左栏）。
    /// SwiftUI 的 FocusState 无法可靠地把 AppKit 第一响应者移到 Table 上，由 PaneProbe 直接 makeFirstResponder
    @State private var focusRequest = 1
    @FocusState private var searchFocused: Bool
    @State private var showPalette = false
    /// 右侧 Git 提交树面板宽度（拖拽左边缘调整）
    @State private var gitTreeWidth: CGFloat = 320
    /// 打开命令面板时预填的内容（`/` 进入文件搜索）
    @State private var paletteSeed = ""
    /// 搜索框草稿与防抖：停止输入 ~120ms 后才写入 pane.searchText，避免逐键重建 Table
    @State private var searchDraft = ""
    @State private var searchSyncTask: Task<Void, Never>?

    private var searchBinding: Binding<String> {
        Binding(
            get: { searchDraft },
            set: { newValue in
                searchDraft = newValue
                searchSyncTask?.cancel()
                let index = activePane
                let url = panes[index].currentURL
                searchSyncTask = Task {
                    try? await Task.sleep(for: .milliseconds(120))
                    // 输入防抖期间切栏/换目录：放弃这次落盘（导航会清空搜索）
                    guard !Task.isCancelled, panes.indices.contains(index), activePane == index,
                          panes[index].currentURL == url else { return }
                    if panes[index].searchText != newValue { panes[index].searchText = newValue }
                }
            }
        )
    }

    /// 活动栏的模型引用（@Observable class：只有真正读取的视图会随其属性变化失效）
    private var active: Pane { panes[activePane] }

    private var currentFolderName: String {
        let url = active.currentURL
        return url.path == "/" ? "Macintosh HD" : url.lastPathComponent
    }

    private var ancestorURLs: [URL] {
        var result: [URL] = []
        var url = active.currentURL.standardizedFileURL
        while url.path != "/" {
            url = url.deletingLastPathComponent()
            result.append(url)
        }
        return result
    }

    var body: some View {
        GeometryReader { geo in
            // 右侧面板吃掉一部分宽度，双栏/分隔条按剩余宽度算，不与 git 面板抢位置
            let contentWidth = max(geo.size.width - (showGitTree ? gitTreeWidth : 0), 200)
            HStack(spacing: 0) {
                paneView(0)
                    .frame(width: isDualPane ? contentWidth * splitFraction : nil)
                if isDualPane {
                    Divider()
                        .overlay {
                            // 加宽的不可见拖拽区；双击恢复等分
                            Color.clear
                                .frame(width: 8)
                                .contentShape(Rectangle())
                                .pointerStyle(.columnResize)
                                .gesture(DragGesture(coordinateSpace: .named("split")).onChanged { value in
                                    splitFraction = Self.clampSplit(value.location.x / contentWidth)
                                })
                                .onTapGesture(count: 2) { withAnimation(.snappy) { splitFraction = 0.5 } }
                        }
                        .zIndex(1)  // 拖拽区盖在右栏之上，两侧各 4pt 都可抓
                    paneView(1)
                }
                if showGitTree {
                    Divider()
                        .overlay {
                            // 挂在主 HStack 最右侧：拖拽区独立，用 root 坐标换算宽度，与左栏 split 手势互不干扰
                            Color.clear
                                .frame(width: 8)
                                .contentShape(Rectangle())
                                .pointerStyle(.columnResize)
                                .gesture(DragGesture(coordinateSpace: .named("root")).onChanged { value in
                                    gitTreeWidth = Self.clampGitTreeWidth(geo.size.width - value.location.x,
                                                                         available: geo.size.width)
                                })
                        }
                        .zIndex(1)
                    GitTreePanel(directory: active.currentURL)
                        .frame(width: gitTreeWidth)
                }
            }
            .coordinateSpace(name: "split")
        }
        .coordinateSpace(name: "root")
        .navigationTitle(currentFolderName)
        .navigationDocument(active.currentURL)
        .toolbarTitleMenu {
            ForEach(ancestorURLs, id: \.self) { url in
                Button {
                    active.navigate(to: url)
                } label: {
                    Label(
                        url.path == "/" ? "Macintosh HD" : url.lastPathComponent,
                        systemImage: url.path == "/" ? "internaldrive" : "folder"
                    )
                }
            }

            if !ancestorURLs.isEmpty {
                Divider()
            }

            Button("前往文件夹…") {
                active.isEditingPath = true
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    active.goUp()
                } label: {
                    Label("上一级目录", systemImage: "chevron.left")
                }
                .disabled(!active.canGoUp)
                .help("上一级目录 (⌘↑)")

                Button {
                    active.goDown()
                } label: {
                    Label("下一级目录", systemImage: "chevron.right")
                }
                .disabled(!active.canGoDown)
                .help("下一级目录 (⌘↓)")
            }

            ToolbarItem(placement: .primaryAction) {
                Toggle(isOn: $showGitTree) {
                    Label("Git 提交树", systemImage: "arrow.triangle.branch")
                }
                .toggleStyle(.button)
                .help("Git 提交树 (⌘⌥G)")
            }

            ToolbarItem(placement: .primaryAction) {
                Button(action: onNewFolder) {
                    Label("新建文件夹", systemImage: "folder.badge.plus")
                }
                .help("新建文件夹 (⌘N)")
            }
        }
        .searchable(text: searchBinding, placement: .toolbar, prompt: "搜索")
        .searchFocused($searchFocused)
        .onChange(of: searchFocusTrigger) { searchFocused = true }
        .onChange(of: activePane) {
            searchSyncTask?.cancel()
            searchDraft = active.searchText
        }
        // 换目录会清空搜索：作废未落地的防抖任务并清空草稿
        .onChange(of: active.currentURL) {
            searchSyncTask?.cancel()
            searchDraft = ""
        }
        // 外部改动 searchText（导航清空、切栏）时同步草稿并作废未落地的防抖任务
        .onChange(of: active.searchText) { _, newValue in
            if newValue != searchDraft {
                searchSyncTask?.cancel()
                searchDraft = newValue
            }
        }
        .overlay(alignment: .top) {
            if showPalette {
                ZStack(alignment: .top) {
                    // 点面板外任意处关闭
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { showPalette = false }
                    CommandPalette(
                        isPresented: $showPalette,
                        currentURL: active.currentURL,
                        initialText: paletteSeed
                    ) { url in
                        active.open(url)
                    }
                    .padding(.top, 48)
                }
            }
        }
        .onChange(of: paletteTrigger) {
            paletteSeed = ""
            showPalette.toggle()
        }
        // 面板关闭后把键盘焦点还给活动栏
        .onChange(of: showPalette) { if !showPalette { focusRequest += 1 } }
        // 开/关双栏（⌘D/⌘W）后把键盘焦点交给活动栏
        .onChange(of: isDualPane) { focusRequest += 1 }
    }

    /// 分栏占比范围，保证两栏都留有可用宽度
    static func clampSplit(_ fraction: CGFloat) -> CGFloat { min(max(fraction, 0.2), 0.8) }

    /// 鼠标按下激活某栏：切活动栏并请求把键盘焦点交给它，避免高亮栏与按键作用对象（第一响应者）脱节
    private func activate(_ index: Int) {
        guard activePane != index else { return }
        activePane = index
        focusRequest += 1
    }

    /// 右侧 Git 面板宽度范围：至少 200pt，且给左边的文件栏留下 320pt
    static func clampGitTreeWidth(_ width: CGFloat, available: CGFloat) -> CGFloat {
        min(max(width, 200), max(200, available - 320))
    }

    private func paneView(_ index: Int) -> some View {
        PaneView(
            pane: panes[index],
            isActive: isDualPane && activePane == index,
            onActivate: { activate(index) },
            onSwitch: { target in
                guard isDualPane else { return false }
                activePane = target
                focusRequest += 1
                return true
            },
            onOpenInOtherPane: isDualPane ? { url in
                panes[1 - index].navigate(to: url)
                activePane = 1 - index
                focusRequest += 1
            } : nil,
            onTableRebuilt: { if activePane == index { focusRequest += 1 } },
            onOpenPalette: { seed in
                paletteSeed = seed
                showPalette = true
            },
            focusRequest: focusRequest,
            wantsFocus: activePane == index,
            clipboardURLs: $clipboardURLs,
            clipboardIsCut: $clipboardIsCut,
            showHiddenFiles: $showHiddenFiles,
            fsService: fsService,
            refreshTick: refreshTick
        )
        .frame(maxWidth: .infinity)
    }
}

/// 单个文件面板：文件列表 + 路径栏 + 状态栏，自带目录加载与监视
struct PaneView: View {
    /// @Bindable 提供 $pane 投影，同时保留 @Observable 的细粒度失效
    @Bindable var pane: Pane
    /// 双栏模式下的活动面板（单栏时恒为 false，不显示高亮）
    let isActive: Bool
    let onActivate: () -> Void
    /// ⌘←/⌘→ 切换到目标栏，单栏时返回 false 不拦截按键
    let onSwitch: (Int) -> Bool
    let onOpenInOtherPane: ((URL) -> Void)?
    /// 换目录/改搜索会重建 Table（见 FileListView 的 .id），旧表上的键盘焦点随之丢失，需要交还给新表
    let onTableRebuilt: () -> Void
    let onOpenPalette: (String) -> Void
    let focusRequest: Int
    let wantsFocus: Bool
    @Binding var clipboardURLs: [URL]
    @Binding var clipboardIsCut: Bool
    @Binding var showHiddenFiles: Bool
    let fsService: FileSystemService
    let refreshTick: Int

    @State private var isLoading = false
    @State private var loadToken = 0
    @State private var loadTask: Task<Void, Never>?
    @State private var watcherSource: DispatchSourceFileSystemObject?
    @State private var watcherPath: String?
    @State private var watcherDebounce: DispatchWorkItem?
    @State private var watcherReloadTask: Task<Void, Never>?
    @State private var watcherNeedsReload = false
    /// watcher 刷新代次：旧任务恢复时不能清掉新任务的引用
    @State private var watcherRun = 0

    /// 搜索过滤后的文件列表（Pane 内已缓存）
    private var displayedFiles: [FileItem] { pane.displayedFiles }

    /// 状态栏统计：无选中直接短路；有选中时单循环累加，不分配中间数组
    private var selectedStats: (count: Int, size: Int64) {
        let selected = pane.selectedURLs
        guard !selected.isEmpty else { return (0, 0) }
        var count = 0
        var size: Int64 = 0
        for item in pane.files where selected.contains(item.url) {
            count += 1
            size += item.size ?? 0
        }
        return (count, size)
    }

    var body: some View {
        // 始终保留 FileListView（不拿加载占位替掉它）：否则分支切换会把它的 @State
        // （排序列、待改名、正在编辑的名字）随卸载丢掉，空目录里 ⌘N 新建后正好会经历一次重新加载
        FileListView(
            files: displayedFiles,
            searchText: $pane.searchText,
            tableGeneration: pane.tableGeneration,
            selectedURLs: $pane.selectedURLs,
            clipboardURLs: $clipboardURLs,
            clipboardIsCut: $clipboardIsCut,
            currentURL: $pane.currentURL,
            showHiddenFiles: $showHiddenFiles,
            onNavigate: { pane.navigate(to: $0) },
            fsService: fsService,
            onRefresh: { loadFiles(clearSelection: false) },
            newFolderTrigger: pane.newFolderTrigger,
            renameTrigger: pane.renameTrigger,
            onOpenInOtherPane: onOpenInOtherPane,
            onOpenPalette: onOpenPalette
        )
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            guard press.modifiers.intersection([.command, .shift, .option, .control]) == .command
            else { return .ignored }
            return onSwitch(press.key == .leftArrow ? 0 : 1) ? .handled : .ignored
        }
        .overlay {
            // 只在「当前目录还没有属于自己的列表」（首次加载 / 从空目录导航过来）时盖一层占位，
            // 不让用户对着旧行或空态操作；不卸载 FileListView，见上
            if isLoading && pane.files.isEmpty && pane.filesURL != pane.currentURL {
                ZStack {
                    Rectangle().fill(.background)
                    ProgressView("正在加载...")
                }
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .safeAreaBar(edge: .bottom) {
            VStack(spacing: 0) {
                BreadcrumbBar(
                    currentURL: $pane.currentURL,
                    isEditingPath: $pane.isEditingPath,
                    onNavigate: { pane.open($0) }
                )
                Divider()
                statusBar
            }
            .overlay(alignment: .top) {
                if isActive {
                    Rectangle().fill(.tint).frame(height: 2)
                }
            }
        }
        // 鼠标在本栏任意位置按下（列表/空白/路径栏/状态栏）即激活本栏
        .overlay { PaneProbe(onMouseDown: onActivate, focusRequest: focusRequest, wantsFocus: wantsFocus) }
        // 返回上一级时选中刚离开的文件夹，方便继续用方向键浏览
        .onChange(of: pane.currentURL) { old, new in
            let cameFrom = old.deletingLastPathComponent().standardizedFileURL == new.standardizedFileURL ? old : nil
            loadFiles(clearSelection: true, select: pane.pendingSelection ?? cameFrom)
            pane.pendingSelection = nil
        }
        .onChange(of: pane.tableGeneration) { onTableRebuilt() }
        .onChange(of: showHiddenFiles) { loadFiles(clearSelection: false) }
        .onChange(of: refreshTick) { loadFiles(clearSelection: false) }
        .onAppear { loadFiles(clearSelection: true) }
        .onDisappear {
            loadTask?.cancel()
            loadTask = nil
            stopWatcher()
        }
    }

    // MARK: - 状态栏

    private var statusBar: some View {
        let stats = selectedStats  // 每次 body 只算一次，避免重复遍历选区
        return HStack(spacing: 8) {
            if pane.searchText.isEmpty {
                Text("\(pane.files.count) 个项目")
            } else {
                Text("\(displayedFiles.count) / \(pane.files.count) 个项目")
            }

            if stats.count > 0 {
                Text("·")
                Text("已选 \(stats.count) 个")
                    .foregroundStyle(.primary)

                if stats.size > 0 {
                    Text(FileItem.bytes(stats.size))
                }
            }

            Spacer()
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    // MARK: - 目录加载与监视

    /// 后台线程枚举目录；token 使快速连续导航时旧的慢结果被丢弃，旧任务同时被取消
    private func loadFiles(clearSelection: Bool, select: URL? = nil) {
        loadToken += 1
        let token = loadToken
        loadTask?.cancel()
        let url = pane.currentURL
        let showHidden = showHiddenFiles
        let service = fsService
        if clearSelection {
            pane.selectedURLs = []
            pane.searchText = ""
        }
        if url != pane.filesURL {
            stopWatcher()
        }
        isLoading = true
        loadTask = Task {
            let worker = Task.detached(priority: .userInitiated) {
                try service.listDirectory(at: url, showHidden: showHidden)
            }
            let items = (try? await withTaskCancellationHandler(
                operation: { try await worker.value },
                onCancel: { worker.cancel() }
            )) ?? []
            // 视图已消失 / 已有更新的加载：不再回写，也不再为死视图 startWatcher
            guard !Task.isCancelled, token == loadToken else { return }
            // 诊断：排查 Table 崩溃时，终端里能看到崩溃前最后的列表变化
            print("[BitXplore] load \(url.path): \(pane.files.count) → \(items.count)")
            pane.setFiles(items, for: url)
            if let select,
               let match = items.first(where: { $0.url.standardizedFileURL == select.standardizedFileURL }) {
                pane.selectedURLs = [match.url]
            } else if !clearSelection {
                let existing = Set(items.map(\.url))
                pane.selectedURLs = pane.selectedURLs.intersection(existing)
            }
            isLoading = false
            startWatcher()
        }
    }

    /// 停止并清理目录监视器
    private func stopWatcher() {
        watcherDebounce?.cancel()
        watcherDebounce = nil
        watcherRun += 1
        watcherReloadTask?.cancel()
        watcherReloadTask = nil
        watcherNeedsReload = false
        watcherSource?.cancel()
        watcherSource = nil
        watcherPath = nil
    }

    /// 监视当前目录变化，外部文件新增/删除时自动刷新列表
    private func startWatcher() {
        let watchedURL = pane.currentURL
        let path = watchedURL.path
        guard watcherPath != path else { return }
        stopWatcher()

        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return }
        watcherPath = path  // fd 成功打开后才记录，失败时下次还能重试

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .link],
            queue: .main
        )
        source.setEventHandler { [self] in
            // ponytail: 150ms 防抖合并写入风暴（构建目录、日志）
            watcherDebounce?.cancel()
            let work = DispatchWorkItem { [self] in
                scheduleWatcherReload(for: watchedURL)
            }
            watcherDebounce = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        watcherSource = source
    }

    /// watcher 触发的刷新：single-flight + 复用 loadToken，旧快照不覆盖新列表、慢列举不叠加
    private func scheduleWatcherReload(for watchedURL: URL) {
        guard watcherReloadTask == nil else {
            watcherNeedsReload = true
            return
        }
        watcherNeedsReload = false
        watcherRun += 1
        let run = watcherRun
        let token = loadToken
        let showHidden = showHiddenFiles
        let service = fsService
        watcherReloadTask = Task {
            let worker = Task.detached(priority: .utility) {
                try service.listDirectory(at: watchedURL, showHidden: showHidden)
            }
            let updated = (try? await withTaskCancellationHandler(
                operation: { try await worker.value },
                onCancel: { worker.cancel() }
            )) ?? []
            // 已被 stopWatcher（run 变了）/ 新任务取代：引用与状态都归它们，不碰
            guard run == watcherRun, !Task.isCancelled else { return }
            // 本轮结果过期（期间有过 loadFiles，loadToken 变了）或无需刷新（已换走 / 内容没变）：
            // 也必须清掉自己的 watcherReloadTask 引用，否则后续每次事件都卡在
            // guard watcherReloadTask == nil 上，该目录的自动刷新就永久失效
            if token == loadToken, watchedURL == pane.currentURL, watchedURL == pane.filesURL,
               updated != pane.files {
                let existing = Set(updated.map(\.url))
                print("[BitXplore] watch \(watchedURL.path): \(pane.files.count) → \(updated.count)")
                pane.setFiles(updated, for: watchedURL)
                pane.selectedURLs = pane.selectedURLs.intersection(existing)
            }
            watcherReloadTask = nil
            if watcherNeedsReload {
                watcherNeedsReload = false
                scheduleWatcherReload(for: watchedURL)
            }
        }
    }
}

/// 覆盖整个面板的透明探针（hitTest 返回 nil，不拦截任何点击）：
/// 1. 本地监听鼠标按下，落在本栏范围内即回调激活；
/// 2. 收到新的 focusRequest 且本栏是目标时，找到本栏范围内的 NSTableView 并设为第一响应者；
/// 3. 窗口内无焦点时按 ↑↓，聚焦本栏（活动栏）列表并选中可见的第一行
private struct PaneProbe: NSViewRepresentable {
    let onMouseDown: () -> Void
    let focusRequest: Int
    let wantsFocus: Bool

    func makeNSView(context: Context) -> ProbeView { ProbeView() }
    func updateNSView(_ view: ProbeView, context: Context) {
        view.onMouseDown = onMouseDown
        view.update(focusRequest: focusRequest, wantsFocus: wantsFocus)
    }

    final class ProbeView: NSView {
        var onMouseDown: (() -> Void)?
        private var monitor: Any?
        private var keyMonitor: Any?
        private var focusRequest = 0
        private var handledRequest = 0
        private var wantsFocus = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        // MARK: - 焦点

        func update(focusRequest: Int, wantsFocus: Bool) {
            self.focusRequest = focusRequest
            self.wantsFocus = wantsFocus
            if !wantsFocus { handledRequest = focusRequest }  // 请求不是给本栏的，作废
            focusIfNeeded()
        }

        private func focusIfNeeded() {
            guard wantsFocus, focusRequest != handledRequest, window != nil else { return }
            handledRequest = focusRequest
            claimFocus(request: focusRequest)
        }

        /// 换目录时 SwiftUI 分步替换 Table：某一刻本栏可能一张表都没有，也可能新旧两张并存。
        /// 只设一次焦点常落空或落到随后被移除的旧表上，焦点退回窗口、按键全部失效（Vim 连续 h/l 尤其明显）。
        /// 所以在一小段时间内反复检查：本栏只剩一张表且它不是第一响应者就交给它；新的请求到来时旧的检查作废
        private func claimFocus(request: Int, attempt: Int = 0) {
            let delays = [0.0, 0.05, 0.1, 0.2, 0.4]
            DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt]) { [weak self] in
                guard let self, let window = self.window, self.wantsFocus, request == self.focusRequest,
                      !(window.firstResponder is NSText)  // 正在搜索框/路径栏/重命名里输入时不抢焦点
                else { return }
                let tables = self.paneTables()
                // 第一次检查时旧表往往还在且持有焦点，看似成功，替换随后才发生，所以不提前结束。
                // 每次检查只在焦点确实丢了（落回窗口 / 落在已移除的视图上）或还停在某个文件列表
                // （本栏旧表、另一栏的表，切栏要跟过来）时接管；侧边栏是 NSOutlineView，
                // 不抢用户刚点的边栏，也不抢工具栏等其它控件
                let responder = window.firstResponder
                let lost = responder == nil || responder === window || (responder as? NSView)?.window == nil
                let fileTable = (responder is NSTableView) && !(responder is NSOutlineView)
                if tables.count == 1, responder !== tables[0], lost || fileTable {
                    window.makeFirstResponder(tables[0])
                }
                if attempt + 1 < delays.count { self.claimFocus(request: request, attempt: attempt + 1) }
            }
        }

        /// 本栏范围内的文件列表（SwiftUI Table 底层的 NSTableView）
        private func paneTable() -> NSTableView? { paneTables().first }

        private func paneTables() -> [NSTableView] {
            guard let window else { return [] }
            let paneRect = convert(bounds, to: nil)
            return Self.tables(in: window.contentView).filter { table in
                let box = table.enclosingScrollView ?? table
                let frame = box.convert(box.bounds, to: nil)
                return paneRect.contains(NSPoint(x: frame.midX, y: frame.midY))
            }
        }

        // MARK: - 键盘

        /// Vim 键位下在工具栏搜索框按 Esc：保留筛选结果，焦点回到列表（回到 Normal 模式，接着可按 `:` 等）
        private func handleEscapeInSearch(_ event: NSEvent) -> Bool {
            guard wantsFocus, event.keyCode == 53, let window, event.window === window,
                  UserDefaults.standard.object(forKey: "vimMode") as? Bool ?? true,
                  let editor = window.firstResponder as? NSTextView, editor.delegate is NSSearchField,
                  let table = paneTable()
            else { return false }
            window.makeFirstResponder(table)
            return true
        }

        /// 没有任何视图持有焦点（刚启动、或换目录时旧表刚被移除）时按键：先把焦点交给本栏列表，
        /// 这个按键随后照常分发给它，不会被窗口吞掉（Vim 连按 h/l 时尤其容易落在这个空档）
        private func focusTableIfNothingFocused(_ event: NSEvent) {
            guard wantsFocus, let window, event.window === window, window.isKeyWindow,
                  window.firstResponder == nil || window.firstResponder === window,
                  let table = paneTable()
            else { return }
            window.makeFirstResponder(table)
        }

        /// 窗口里没有任何列表/输入框获得焦点时按 ↑↓：聚焦活动栏列表并选中可见的第一行。
        /// 侧边栏（NSOutlineView 也是 NSTableView）、文件列表或输入框有焦点时不干预
        private func handleArrowWithoutFocus(_ event: NSEvent) -> Bool {
            guard wantsFocus, let window, event.window === window, window.isKeyWindow,
                  event.keyCode == 125 || event.keyCode == 126,  // ↓ ↑
                  event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  !(window.firstResponder is NSText), !(window.firstResponder is NSTableView),
                  let table = paneTable(), table.numberOfRows > 0
            else { return false }

            // 可见区域要扣掉被工具栏/表头遮住的内容边距
            var visible = table.visibleRect
            if let insets = table.enclosingScrollView?.contentInsets {
                visible.origin.y += insets.top
                visible.size.height -= insets.top + insets.bottom
            }
            let rows = table.rows(in: visible)
            var row = max(rows.location, 0)
            if row < table.numberOfRows, table.rect(ofRow: row).minY < visible.minY, row + 1 < table.numberOfRows {
                row += 1  // 第一行只露出一部分时取下一行
            }
            window.makeFirstResponder(table)
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
            return true
        }

        private static func tables(in view: NSView?) -> [NSTableView] {
            guard let view else { return [] }
            if let table = view as? NSTableView { return [table] }
            return view.subviews.flatMap { tables(in: $0) }
        }

        override func viewDidMoveToWindow() {
            focusIfNeeded()
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            monitor = nil
            keyMonitor = nil
            guard window != nil else { return }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let handled = MainActor.assumeIsolated {
                    guard let self else { return false }
                    if self.handleEscapeInSearch(event) || self.handleArrowWithoutFocus(event) { return true }
                    self.focusTableIfNothingFocused(event)
                    return false
                }
                return handled ? nil : event
            }
            monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown]
            ) { [weak self] event in
                MainActor.assumeIsolated {
                    if let self, event.window === self.window,
                       self.bounds.contains(self.convert(event.locationInWindow, from: nil)) {
                        self.onMouseDown?()
                    }
                }
                return event
            }
        }
    }
}
