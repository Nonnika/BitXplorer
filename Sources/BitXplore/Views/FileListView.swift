import AppKit
import Quartz
import SwiftUI
import UniformTypeIdentifiers

/// 文件列表：纯原生 SwiftUI Table，支持列排序、多选、右键菜单、键盘导航与行内重命名
struct FileListView: View {
    let files: [FileItem]
    @Binding var searchText: String
    /// 换目录或可见条目减少时递增/换新，作为 Table 身份触发重建（见 .id 处）
    let tableGeneration: UUID
    @Binding var selectedURLs: Set<URL>
    @Binding var clipboardURLs: [URL]
    @Binding var clipboardIsCut: Bool
    @Binding var currentURL: URL
    @Binding var showHiddenFiles: Bool
    let onNavigate: (URL) -> Void
    let fsService: FileSystemService
    let onRefresh: () -> Void
    let newFolderTrigger: Int
    let renameTrigger: Int
    /// 双栏时提供：在另一栏打开文件夹
    var onOpenInOtherPane: ((URL) -> Void)? = nil
    /// 打开命令面板并预填内容：`/` 搜索文件（两种键位都可用），Vim 的 `:` 空面板
    var onOpenPalette: ((String) -> Void)? = nil

    /// 用户自选的终端 App 路径（「选择其他终端…」），在菜单中排第一
    @AppStorage("customTerminalPath") private var customTerminalPath = ""
    @AppStorage(SidebarFavorite.storageKey) private var favoritesData = Data()
    /// Vim 键位开关（显示菜单），开启时字母键不再触发列表的按首字母跳转
    @AppStorage("vimMode") private var vimMode = true
    /// Vim 多键命令的前缀（g / y / d / c），等待第二个键
    @State private var vimPending = ""
    /// 最近一次渲染的视图值。SwiftUI 只在按下时刷新 onKeyPress 闭包，长按期间的 .repeat
    /// 仍落在旧 self 上（selectedURLs / currentURL 都是旧快照，j 会原地不动），所以转发给它
    @State private var latest = Latest()
    private final class Latest { var view: FileListView? }

    @State private var sortOrder: [FileSortComparator] = [FileSortComparator(.name)]
    @State private var isRenaming = false
    @State private var renameTarget: URL?
    @State private var renameText = ""
    @FocusState private var renameFieldFocused: Bool
    /// 需要弹窗提示的失败原因（句完整的话）；非空即弹窗，重命名失败时保留编辑态供用户修改
    @State private var failureMessage: String?

    /// 刚新建、等列表刷新出来后进入重命名的文件夹
    @State private var pendingRename: URL?
    /// 需要滚动到可见的行
    @State private var scrollTarget: URL?
    /// 「神奇重命名」的对象，非空即弹出
    @State private var magicRenameURLs: [URL] = []

    @State private var sortCache = FileListSortCache()
    /// 后台排序结果（含它对应的输入）：只有超过 `syncSortLimit` 的大列表会用到
    @State private var asyncSort = AsyncSort()
    /// files 变化后正在等行数据就绪（大列表要等后台结果）：就绪后执行一次依赖行内容的动作
    @State private var isAwaitingRows = false

    /// 主线程就地排序的条目数上限：不超过它时同步排完（耗时 < 1ms），首帧即有行、不闪空表；
    /// 超过则交给后台任务，避免 2 万项目录把整段排序压在主线程上
    private static let syncSortLimit = 200

    /// 表格行数据。小列表就地同步排序，由 `sortCache` 复用（files / sortOrder 未变时不重排）；
    /// 大列表读后台算好并发布的结果，输入变了而结果还没回来（换目录、改搜索）时先按读到的顺序显示，
    /// 不闪空表，也避免同一 Table 身份下数据先骤减到 0 再涨回来
    private var sortedFiles: [FileItem] {
        if files.count <= Self.syncSortLimit { return sortCache.sorted(files, order: sortOrder) }
        return asyncSort.files == files ? asyncSort.rows : files
    }

    var body: some View {
        let _ = latest.view = self
        ScrollViewReader { proxy in
            table.onChange(of: scrollTarget) {
                guard let scrollTarget else { return }
                proxy.scrollTo(scrollTarget)
                self.scrollTarget = nil
            }
        }
        .sheet(isPresented: Binding(get: { !magicRenameURLs.isEmpty }, set: { if !$0 { magicRenameURLs = [] } })) {
            MagicRenameView(urls: magicRenameURLs) { renamed in
                if !renamed.isEmpty { selectedURLs = Set(renamed) }
                onRefresh()
            }
        }
    }

    private var table: some View {
        let cutURLs: Set<URL> = clipboardIsCut ? Set(clipboardURLs) : []

        return Table(of: FileItem.self, selection: $selectedURLs, sortOrder: $sortOrder) {
            TableColumn("名称", sortUsing: FileSortComparator(.name)) { item in
                HStack(spacing: 6) {
                    Image(nsImage: IconCache.icon(for: item))
                        .resizable()
                        .frame(width: 20, height: 20)

                    if isRenaming && renameTarget == item.url {
                        TextField("", text: $renameText)
                            .textFieldStyle(.plain)
                            .focused($renameFieldFocused)
                            .onSubmit { commitRename() }
                            .onExitCommand { cancelRename() }
                            .onAppear { renameFieldFocused = true }
                            .onChange(of: renameFieldFocused) { wasFocused, isFocused in
                                if wasFocused && !isFocused && isRenaming {
                                    commitRename()
                                }
                            }
                    } else {
                        Text(item.name)
                            .lineLimit(1)
                    }
                }
                .opacity(cutURLs.contains(item.url) ? 0.45 : 1.0)
            }
            .width(min: 140, ideal: 260)

            TableColumn("修改日期", sortUsing: FileSortComparator(.date)) { item in
                Text(item.formattedDate)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .opacity(cutURLs.contains(item.url) ? 0.45 : 1.0)
            }
            .width(min: 110, ideal: 150)

            TableColumn("类型", sortUsing: FileSortComparator(.kind)) { item in
                Text(item.fileTypeDisplay)
                    .foregroundStyle(.secondary)
                    .opacity(cutURLs.contains(item.url) ? 0.45 : 1.0)
            }
            .width(min: 60, ideal: 120)

            TableColumn("大小", sortUsing: FileSortComparator(.size)) { item in
                Text(item.formattedSize)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .opacity(cutURLs.contains(item.url) ? 0.45 : 1.0)
            }
            .width(min: 60, ideal: 100)
            .alignment(.trailing)
        } rows: {
            fileRows
        }
        .tableStyle(.inset)
        // 换目录、切换隐藏文件、删除/监听缩减、改搜索（或搜索下列表缩减）时重建整个 Table，而不是在旧表上 diff：
        // SwiftUI 的 Table 在“已滚到下方 + 数据骤减”时会拿旧的可见起始行去取新数据（ForEach.IDGenerator Index out of range 崩溃）。
        // 顺带让新目录从顶部开始；tableGeneration 仅在加载/监听结果就绪且需重建时变更，避免用新目录身份配旧数据
        .id(TableIdentity(generation: tableGeneration))
        .contextMenu(forSelectionType: URL.self) { urls in
            if urls.isEmpty {
                backgroundMenu
            } else {
                itemMenu(urls)
            }
        } primaryAction: { urls in
            openItems(urls)
        }
        // ↑↓ 由 Table 原生切换选中；→ 进入选中的文件夹，← 返回上一级；Delete / ⌦ 移到废纸篓
        // 长按的 .repeat 也要走 latest（见其注释），否则 ←→ 拿着旧的 currentURL / 选中项原地不动
        .onKeyPress(keys: [
            .return, .delete, .deleteForward, .leftArrow, .rightArrow, .space, .escape, KeyEquivalent("\u{F705}")
        ]) {
            latest.view?.handleKey($0) ?? .ignored
        }
        .onKeyPress(phases: [.down, .repeat]) { latest.view?.handleVim($0) ?? .ignored }
        // 排序数据流：files / sortOrder 变化时重排，大列表在后台算，行数据就绪后再做依赖行内容的动作
        // （新建文件夹进入重命名、无选中时把光标落到第一行，见 rowsReady）；
        // 首次出现时 files 可能已经就位（没有变化事件，例如首次加载、新开一栏），所以 onAppear 也排一次
        .onChange(of: files) { filesDidChange() }
        .onChange(of: sortOrder) { scheduleSort() }
        .onAppear { scheduleSort() }
        .renameAction { startRename() }
        // Quick Look 打开时跟随选中项（↑↓ 浏览）；未打开时不算预览、不解压 zip
        .onChange(of: selectedURLs) { refreshQuickLookIfVisible() }
        .onChange(of: newFolderTrigger) { startCreateFolder() }
        .onChange(of: renameTrigger) { startRename() }
        .onChange(of: currentURL) { cancelRename(); pendingRename = nil }
        .overlay {
            if files.isEmpty {
                Group {
                    if !searchText.isEmpty {
                        ContentUnavailableView.search(text: searchText)
                    } else {
                        ContentUnavailableView("此文件夹为空", systemImage: "folder")
                    }
                }
                .allowsHitTesting(false)
            }
        }
        .alert(
            "操作失败",
            isPresented: Binding(get: { failureMessage != nil }, set: { if !$0 { failureMessage = nil } })
        ) {
            Button("好") {}
        } message: {
            Text(failureMessage ?? "")
        }
    }

    /// 行：拖出（itemProvider）与拖入（行上 / 行间）
    @TableRowBuilder<FileItem>
    private var fileRows: some TableRowContent<FileItem> {
        ForEach(sortedFiles) { item in
            // 拖出：多选时 Table 会为每个选中行取 provider；普通磁盘条目直接给 URL，
            // zip 包内条目改为后台解出到临时目录（避免拖动开始时在主线程解压整文件）
            TableRow(item)
                .itemProvider {
                    guard let (_, inner) = ZipArchive.split(item.url), !inner.isEmpty else {
                        return NSItemProvider(object: item.url as NSURL)
                    }
                    let service = fsService
                    let url = item.url
                    let provider = NSItemProvider()
                    provider.registerFileRepresentation(
                        for: .fileURL,
                        visibility: .all,
                        openInPlace: false
                    ) { completion in
                        // completion 未标注 @Sendable（NSItemProvider 保证可在任意队列调用），转交后台任务前显式放行
                        nonisolated(unsafe) let finish = completion
                        Task.detached(priority: .userInitiated) {
                            do {
                                let resolved = try service.materialize(url)
                                finish(resolved, false, nil)
                            } catch {
                                finish(nil, false, error)
                            }
                        }
                        return nil
                    }
                    return provider
                }
                // 落在文件夹/zip 行上：放进该文件夹；落在普通文件行上：放进当前目录
                .dropDestination(for: URL.self) { urls in
                    drop(urls, into: canEnter(item.url) ? item.url : currentURL)
                }
        }
        // 落在行与行之间或列表下方空白：放进当前目录。
        // Table 上的视图级 .dropDestination 收不到（底层 NSTableView 接管拖放），行间插入只能走 onInsert
        .onInsert(of: [.fileURL]) { _, providers in
            Task { @MainActor in
                var urls: [URL] = []
                for provider in providers {
                    let url: URL? = await withCheckedContinuation { done in
                        _ = provider.loadTransferable(type: URL.self) { done.resume(returning: try? $0.get()) }
                    }
                    if let url { urls.append(url) }
                }
                drop(urls, into: currentURL)
            }
        }
    }

    // MARK: - 排序数据流

    /// files 变化：重排行数据，并要求行数据就绪后做一次依赖行内容的动作
    private func filesDidChange() {
        isAwaitingRows = true
        scheduleSort()
    }

    /// files / sortOrder 变化后重算行数据：小列表就地同步排（见 `sortedFiles`），大列表交给后台任务
    private func scheduleSort() {
        // 小列表不走后台；顺手丢掉遗留的大列表结果，别一直攥着几万条不放
        guard files.count > Self.syncSortLimit else {
            if !asyncSort.rows.isEmpty { asyncSort = AsyncSort() }
            rowsReady()
            return
        }
        // 过期结果靠输入比对判定（与 sortCache 同一套语义）：`sorted(using:)` 中途无法取消，
        // 所以不持有 Task 去 cancel，只保证最后一次请求的结果一定会发布
        let snapshot = files
        let order = sortOrder
        Task { @MainActor in
            let rows = await Task.detached(priority: .userInitiated) {
                FileSortComparator.fastSorted(snapshot, order: order) ?? snapshot.sorted(using: order)
            }.value
            // 期间又换了目录 / 排序列：这次结果已过期，丢弃（最新一次请求的结果随后会到达）
            guard snapshot == files, order == sortOrder else { return }
            // 存当前的 files 而不是请求时的快照：两者内容相同，但共享 buffer 能让后续的 == 走指针快路径
            asyncSort = AsyncSort(files: files, rows: rows)
            rowsReady()
        }
    }

    /// 行数据已对应当前 files / sortOrder：执行一次依赖行内容的动作。
    /// 只有 files 变化会置位（点列头、改选中不触发），置位后只消费一次，所以既不会丢也不会重复
    private func rowsReady() {
        guard isAwaitingRows else { return }
        isAwaitingRows = false
        // 新建的文件夹出现在列表里后：选中、滚到可见、进入重命名
        if let target = pendingRename {
            if let item = files.first(where: { $0.url.standardizedFileURL.path == target.standardizedFileURL.path }) {
                pendingRename = nil
                scrollTarget = item.url
                startRename(target: item.url)
                return
            }
            // 行数据里还没有它（列表还在刷新）就等下一次变更；已被搜索过滤掉或磁盘上已不存在则放弃，
            // 否则 pendingRename 永不消费，下面「始终有光标」的自动落位也跟着失效
            if !searchText.isEmpty || !FileManager.default.fileExists(atPath: target.path) {
                pendingRename = nil
            }
        }
        // 始终有光标：进入目录等导致无选中时落在第一项，长按 → / l 才能一路进入下去（方向键与 Vim 一致）
        if selectedURLs.isEmpty, pendingRename == nil, let first = sortedFiles.first {
            selectedURLs = [first.url]
        }
    }

    // MARK: - 按键

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        // 方向键自带 numericPad/function 标志，只看真正的修饰键；带 ⌘ 的交给外层（⌘←/→ 切栏）
        guard !isRenaming,
              press.modifiers.intersection([.command, .shift, .option, .control]).isEmpty
        else { return .ignored }
        // 长按只重复 ←→ 逐级进出目录；打开、删除、快速查看等不随按住重复触发
        if press.phase == .repeat, press.key != .leftArrow, press.key != .rightArrow { return .handled }
        switch press.key {
        case .return:
            guard !selectedURLs.isEmpty else { return .ignored }
            openItems(selectedURLs)
            return .handled
        case .space:
            showQuickLook(for: selectedURLs)
            return .handled
        case .escape:
            guard QuickLook.shared.isVisible else { return .ignored }
            QuickLook.shared.close()
            return .handled
        case .rightArrow:
            guard selectedURLs.count == 1, let url = selectedURLs.first, canEnter(url) else { return .ignored }
            onNavigate(url)
            return .handled
        case .delete, .deleteForward:
            guard !selectedURLs.isEmpty, !inZip else { return .ignored }
            trashSelection(selectedURLs)
            return .handled
        case .leftArrow:
            guard currentURL.path != "/" else { return .ignored }
            onNavigate(currentURL.deletingLastPathComponent())
            return .handled
        case KeyEquivalent("\u{F705}"):
            guard selectedURLs.count == 1 else { return .ignored }
            startRename()
            return .handled
        default:
            return .ignored
        }
    }

    // MARK: - Vim 键位（Normal 模式，参考 vim / ranger）

    private func handleVim(_ press: KeyPress) -> KeyPress.Result {
        guard !isRenaming else { return .ignored }
        let modifiers = press.modifiers.intersection([.command, .option, .control])
        // `/` 不是字母，不影响按首字母跳转，所以关闭 Vim 键位时也可用
        if modifiers.isEmpty, press.characters == "/", press.phase == .down {
            vimPending = ""
            onOpenPalette?("/")
            return .handled
        }
        guard vimMode else { return .ignored }
        if modifiers == .control {
            vimPending = ""
            // ponytail: 半页固定 10 行；需要时按可见行数计算
            switch press.key.character {
            case "d": moveSelection(by: 10)
            case "u": moveSelection(by: -10)
            default: return .ignored
            }
            return .handled
        }
        // characters 已含 Shift 效果（G、:）
        // 方向键等功能键不归 Vim 管：否则下面会把它们的长按 .repeat 吞掉，↑↓ 无法连续移动
        guard modifiers.isEmpty, !press.modifiers.contains(.function),
              let char = press.characters.first, !char.isWhitespace else { return .ignored }
        let sequence = vimPending + String(char)
        // 长按只重复移动类命令（j k h l 进目录）；打开文件、粘贴等不随按住重复触发
        let isRepeat = press.phase == .repeat
        if isRepeat, !["j", "k", "h", "-", "l"].contains(sequence) { return .handled }
        vimPending = ""

        switch sequence {
        case "j": moveSelection(by: 1)
        case "k": moveSelection(by: -1)
        case "h", "-":
            guard currentURL.path != "/" else { return .handled }
            onNavigate(currentURL.deletingLastPathComponent())
        case "l":
            if isRepeat {
                guard selectedURLs.count == 1, let url = selectedURLs.first, canEnter(url) else { return .handled }
            }
            openItems(selectedURLs)
        case "gg": selectRow(0)
        case "G": selectRow(sortedFiles.count - 1)
        case "gh": onNavigate(FileManager.default.homeDirectoryForCurrentUser)
        case "yy": copySelection(selectedURLs)
        case "dd": if !inZip { cutSelection(selectedURLs) }
        case "p": pasteFromClipboard()
        case "cw": if !inZip { startRename() }
        case ":": onOpenPalette?("")
        case "g", "y", "d", "c": vimPending = sequence
        default:
            // 前缀后跟了无效键：整串作废（同 vim）；单个未映射的键交还系统
            return sequence.count > 1 ? .handled : .ignored
        }
        return .handled
    }

    /// 选中项上下移动；无选中时 j 从第一项、k 从最后一项开始
    private func moveSelection(by delta: Int) {
        let rows = sortedFiles
        guard !rows.isEmpty else { return }
        let current = delta < 0
            ? rows.firstIndex { selectedURLs.contains($0.url) }
            : rows.lastIndex { selectedURLs.contains($0.url) }
        selectRow(current.map { $0 + delta } ?? (delta > 0 ? 0 : rows.count - 1))
    }

    private func selectRow(_ index: Int) {
        let rows = sortedFiles
        guard !rows.isEmpty else { return }
        let url = rows[min(max(index, 0), rows.count - 1)].url
        selectedURLs = [url]
        scrollTarget = url
    }

    // MARK: - 右键菜单

    /// 当前在 zip 包内：只读，写操作全部禁用
    private var inZip: Bool { ZipArchive.split(currentURL) != nil }

    @ViewBuilder
    private var backgroundMenu: some View {
        Button("新建文件夹") { startCreateFolder() }
            .disabled(inZip)
        Button("粘贴") { pasteFromClipboard() }
            .disabled(clipboardURLs.isEmpty)
        Divider()
        terminalMenu(for: currentURL)
        Button("在 Finder 中打开") { fsService.openInFinder(currentURL) }
            .disabled(inZip)
        Button("复制当前路径") { fsService.copyToPasteboard(currentURL.path) }
        Button("将当前文件夹添加到快速访问") {
            favoritesData = SidebarFavorite.adding([currentURL], to: favoritesData)
        }
        .disabled(inZip)
        Divider()
        Button(showHiddenFiles ? "不显示隐藏项目" : "显示隐藏项目") {
            showHiddenFiles.toggle()
        }
    }

    @ViewBuilder
    private func itemMenu(_ urls: Set<URL>) -> some View {
        // 按列表顺序，保证复制路径等输出稳定（sortedFiles 已缓存，不再重排）
        let ordered = sortedFiles.map(\.url).filter(urls.contains)
        let single = ordered.count == 1 ? ordered.first : nil
        let zipMode = inZip
        // 一次建索引：菜单里多次 isDirectory 判断不再线性扫描 files
        let byURL = Dictionary(files.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        let isDir: (URL) -> Bool = { byURL[$0]?.isDirectory ?? $0.hasDirectoryPath }
        let allZips = ordered.allSatisfy { ZipArchive.isZip($0) && !isDir($0) }

        Button("打开") { openItems(urls) }
        if let first = ordered.first, !ordered.contains(where: isDir) {
            openWithMenu(for: first, all: ordered)
        }
        if let single, canEnter(single), let onOpenInOtherPane {
            Button("在另一栏中打开") { onOpenInOtherPane(single) }
        }
        if !zipMode, ordered.allSatisfy(isDir) {
            Button("添加到快速访问") {
                favoritesData = SidebarFavorite.adding(ordered, to: favoritesData)
            }
        }
        Button("快速查看") { showQuickLook(for: urls) }
        Divider()

        Button("剪切") { cutSelection(urls) }
            .disabled(zipMode)
        Button("复制") { copySelection(urls) }
        Button("创建副本") {
            let service = fsService
            Task {
                let copies = await Task.detached(priority: .userInitiated) { service.duplicate(ordered) }.value
                selectedURLs = Set(copies)
                onRefresh()
            }
        }
        .disabled(zipMode)
        Button("重命名") { startRename(target: single) }
            .disabled(single == nil || zipMode)
        Button("神奇重命名") { magicRenameURLs = ordered.filter { !isDir($0) } }
            .disabled(zipMode || ordered.allSatisfy(isDir))
        Divider()

        Button(single.map { "压缩「\($0.lastPathComponent)」" } ?? "压缩 \(ordered.count) 个项目") {
            let service = fsService
            Task {
                let zip = await Task.detached(priority: .userInitiated) { service.compress(ordered) }.value
                if let zip { selectedURLs = [zip] }
                onRefresh()
            }
        }
        .disabled(zipMode)
        if allZips {
            Button("解压到当前文件夹") {
                let service = fsService
                Task {
                    let unpacked = await Task.detached(priority: .userInitiated) {
                        ordered.compactMap { service.extractZip($0) }
                    }.value
                    selectedURLs = Set(unpacked)
                    onRefresh()
                }
            }
            .disabled(zipMode)
        }
        Divider()

        shareMenu(for: ordered)
        Button(ordered.count > 1 ? "复制 \(ordered.count) 个路径" : "复制路径") {
            fsService.copyToPasteboard(ordered.map(\.path).joined(separator: "\n"))
        }
        Button(ordered.count > 1 ? "复制 \(ordered.count) 个名称" : "复制名称") {
            fsService.copyToPasteboard(ordered.map(\.lastPathComponent).joined(separator: "\n"))
        }
        Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting(ordered) }
            .disabled(zipMode)
        if let single {
            // 文件夹在自身打开终端，文件在其所在目录
            terminalMenu(for: isDir(single) ? single : currentURL)
        }
        Divider()

        Button("移到废纸篓") { trashSelection(urls) }
            .disabled(zipMode)
    }

    /// 打开方式：默认 App 排第一
    private func openWithMenu(for url: URL, all urls: [URL]) -> some View {
        let apps = fsService.applications(toOpen: url)
        return Menu("打开方式") {
            ForEach(Array(apps.enumerated()), id: \.element) { index, app in
                Button {
                    Task { await fsService.open(urls, with: app) }
                } label: {
                    Label { Text(appName(app) + (index == 0 ? "（默认）" : "")) } icon: { appIcon(app) }
                }
                if index == 0 && apps.count > 1 { Divider() }
            }
        }
    }

    /// 共享：悬停展开子菜单，列出支持当前选中项的系统共享服务
    private func shareMenu(for urls: [URL]) -> some View {
        let services = inZip ? [] : fsService.sharingServices(for: urls)
        return Menu("共享") {
            ForEach(Array(services.enumerated()), id: \.offset) { _, service in
                Button {
                    Task { await fsService.perform(service, with: urls) }
                } label: {
                    Label { Text(service.menuItemTitle) } icon: { serviceIcon(service) }
                }
            }
        }
        .disabled(services.isEmpty)
    }

    private func serviceIcon(_ service: NSSharingService) -> Image {
        let icon = (service.image.copy() as? NSImage) ?? service.image
        icon.size = NSSize(width: 16, height: 16)
        return Image(nsImage: icon)
    }

    /// 在终端中打开：自选终端排第一，其后是本机已安装的常见终端；可另选任意 App
    @ViewBuilder
    private func terminalMenu(for directory: URL) -> some View {
        let custom = customTerminalPath.isEmpty || !FileManager.default.fileExists(atPath: customTerminalPath)
            ? nil : URL(fileURLWithPath: customTerminalPath)
        let terminals = ([custom].compactMap { $0 } + fsService.installedTerminals().filter { $0.path != custom?.path })
        Menu("在终端中打开") {
            ForEach(terminals, id: \.self) { app in
                Button {
                    fsService.openInTerminal(directory, app: app)
                } label: {
                    Label { Text(appName(app)) } icon: { appIcon(app) }
                }
            }
            if !terminals.isEmpty { Divider() }
            Button("选择其他终端…") {
                guard let app = chooseTerminal() else { return }
                customTerminalPath = app.path
                fsService.openInTerminal(directory, app: app)
            }
        }
        .disabled(ZipArchive.split(directory) != nil)
    }

    private func chooseTerminal() -> URL? {
        let panel = NSOpenPanel()
        panel.message = "选择用于「在终端中打开」的终端 App"
        panel.prompt = "选择"
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// 「打开方式」菜单每次渲染都会查磁盘/NSWorkspace：按路径缓存名称与 16pt 图标
    // NSCache 本身线程安全；Swift 6 并发检查需要显式声明
    private nonisolated(unsafe) static let appNameCache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 64
        return cache
    }()
    private nonisolated(unsafe) static let appIconCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        return cache
    }()

    private func appName(_ app: URL) -> String {
        let key = app.path as NSString
        if let hit = Self.appNameCache.object(forKey: key) { return hit as String }
        let name = (FileManager.default.displayName(atPath: app.path) as NSString).deletingPathExtension
        Self.appNameCache.setObject(name as NSString, forKey: key)
        return name
    }

    private func appIcon(_ app: URL) -> Image {
        let key = app.path as NSString
        if let hit = Self.appIconCache.object(forKey: key) { return Image(nsImage: hit) }
        let icon = NSWorkspace.shared.icon(forFile: app.path)
        icon.size = NSSize(width: 16, height: 16)
        Self.appIconCache.setObject(icon, forKey: key)
        return Image(nsImage: icon)
    }

    // MARK: - 辅助

    private func isDirectory(_ url: URL) -> Bool {
        files.first(where: { $0.url == url })?.isDirectory ?? url.hasDirectoryPath
    }

    private func drop(_ urls: [URL], into destination: URL) {
        let service = fsService
        Task {
            await service.dropItems(urls, to: destination)
            onRefresh()
        }
    }

    /// Quick Look 打开时跟随选中项；未打开时不解压、不算预览
    private func refreshQuickLookIfVisible() {
        guard QuickLook.shared.isVisible else { return }
        let selection = selectedURLs
        Task {
            let items = await previewItems(for: selection)
            guard !Task.isCancelled, QuickLook.shared.isVisible, selection == selectedURLs else { return }
            QuickLook.shared.updateIfVisible(items)
        }
    }

    private func showQuickLook(for urls: Set<URL>) {
        Task {
            let items = await previewItems(for: urls)
            guard !Task.isCancelled else { return }
            QuickLook.shared.toggle(items)
        }
    }

    /// 选中项按列表显示顺序（带行号，供 Quick Look 缩放动画定位）；zip 包内文件的解压在后台进行
    /// （包内目录跳过：方向键浏览时每次都解出整个目录太重）
    private func previewItems(for urls: Set<URL>) async -> [QuickLook.Item] {
        let candidates: [(row: Int, item: FileItem)] = sortedFiles.enumerated().compactMap { row, item in
            guard urls.contains(item.url), !(item.isDirectory && ZipArchive.split(item.url) != nil) else { return nil }
            return (row, item)
        }
        guard !candidates.isEmpty else { return [] }
        let service = fsService
        let resolved: [(row: Int, item: FileItem, url: URL)] = await Task.detached(priority: .userInitiated) {
            candidates.compactMap { pair in
                guard let url = try? service.materialize(pair.item.url) else { return nil }
                return (pair.row, pair.item, url)
            }
        }.value
        guard !Task.isCancelled else { return [] }
        return resolved.map { QuickLook.Item(row: $0.row, url: $0.url, icon: IconCache.icon(for: $0.item)) }
    }

    /// 可以像目录一样进入：文件夹，或磁盘上的 zip（包内嵌套 zip 不支持，按文件打开）
    private func canEnter(_ url: URL) -> Bool {
        isDirectory(url) || (ZipArchive.isZip(url) && ZipArchive.split(url.deletingLastPathComponent()) == nil)
    }

    private func openItems(_ urls: Set<URL>) {
        guard !urls.isEmpty else { return }
        if urls.count == 1, let url = urls.first, canEnter(url) {
            onNavigate(url)
        } else {
            let service = fsService
            Task {
                for url in urls { await service.openFile(url) }
            }
        }
    }

    // MARK: - 操作

    private func startRename(target: URL? = nil) {
        let url: URL?
        if let target {
            url = target
        } else if selectedURLs.count == 1 {
            url = selectedURLs.first
        } else {
            url = nil
        }
        guard let url else { return }
        selectedURLs = [url]
        renameTarget = url
        renameText = url.lastPathComponent
        isRenaming = true
    }

    private func commitRename() {
        // 弹窗期间不改名：弹窗抢走输入框焦点会再触发一次 onChange 提交，别让它重试或覆盖提示
        guard failureMessage == nil else { return }
        guard let target = renameTarget else {
            cancelRename()
            return
        }
        let trimmed = renameText.trimmingCharacters(in: .whitespaces)
        // 空名或没改名等同取消；非法字符与落盘失败弹窗提示并保留编辑态，用户可改完再提交
        guard !trimmed.isEmpty, trimmed != target.lastPathComponent else {
            cancelRename()
            return
        }
        guard fsService.isValidFileName(trimmed) else {
            failureMessage = "「\(trimmed)」不能作为文件名：名称不能包含「/」或「:」，也不能是「.」或「..」。"
            return
        }
        do {
            let newURL = try fsService.renameItem(at: target, to: trimmed)
            selectedURLs.remove(target)
            selectedURLs.insert(newURL)
            onRefresh()
            cancelRename()
        } catch {
            failureMessage = "无法把「\(target.lastPathComponent)」重命名为「\(trimmed)」：\(error.localizedDescription)"
        }
    }

    private func cancelRename() {
        isRenaming = false
        renameTarget = nil
        renameText = ""
        renameFieldFocused = false
    }

    /// Finder 式新建：直接建「未命名文件夹」，列表刷新出来后进入行内重命名
    private func startCreateFolder() {
        guard !inZip else { return NSSound.beep() }
        // 清掉搜索过滤：新文件夹只有出现在列表里才能被选中并进入行内重命名
        if !searchText.isEmpty { searchText = "" }
        do {
            pendingRename = try fsService.createUntitledFolder(in: currentURL)
            onRefresh()
        } catch {
            NSSound.beep()
            failureMessage = "无法在当前目录新建文件夹：\(error.localizedDescription)"
        }
    }

    private func pasteFromClipboard() {
        guard !clipboardURLs.isEmpty else { return }
        let urls = clipboardURLs
        let isCut = clipboardIsCut
        let destination = currentURL
        let service = fsService
        Task {
            let executed = await service.pasteItems(urls, to: destination, isCut: isCut)
            if isCut && executed {
                clipboardURLs = []
                clipboardIsCut = false
            }
            onRefresh()
        }
    }

    private func copySelection(_ urls: Set<URL>) {
        guard !urls.isEmpty else { return }
        // zip 包内条目在后台解出，粘贴时才有真实文件可拷
        let service = fsService
        Task {
            let resolved = await Task.detached(priority: .userInitiated) {
                urls.compactMap { try? service.materialize($0) }
            }.value
            guard !Task.isCancelled else { return }
            clipboardURLs = resolved
            clipboardIsCut = false
        }
    }

    private func cutSelection(_ urls: Set<URL>) {
        guard !urls.isEmpty else { return }
        clipboardURLs = Array(urls)
        clipboardIsCut = true
        selectedURLs = []
    }

    private func trashSelection(_ urls: Set<URL>) {
        guard !urls.isEmpty else { return }
        let service = fsService
        let items = Array(urls)
        Task {
            await service.moveToTrash(items)
            onRefresh()
        }
    }
}

// MARK: - 图标缓存（NSWorkspace.icon(forFile:) 涉及磁盘查找，不能每行每次渲染都调）

@MainActor
enum IconCache {
    private static let cache = NSCache<NSString, NSImage>()

    static func icon(for item: FileItem) -> NSImage {
        cachedIcon(path: item.url.path, isDirectory: item.isDirectory, fileExtension: item.fileExtension)
    }

    /// 按路径取图标（命令面板结果行等只有 URL 的场景）；缓存键为路径，不存在的路径按扩展名取类型图标
    static func icon(path: String, fileExtension: String = "") -> NSImage {
        cachedIcon(path: path, isDirectory: false, fileExtension: fileExtension)
    }

    private static func cachedIcon(path: String, isDirectory: Bool, fileExtension: String) -> NSImage {
        let key = path as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let image = FileManager.default.fileExists(atPath: path)
            ? NSWorkspace.shared.icon(forFile: path)
            : NSWorkspace.shared.icon(for: isDirectory ? .folder : UTType(filenameExtension: fileExtension) ?? .data)
        image.size = NSSize(width: 20, height: 20)
        cache.setObject(image, forKey: key)
        return image
    }
}

// MARK: - Quick Look（系统 QLPreviewPanel）

/// 空格预览。面板只 orderFront、不抢 key，列表仍接收方向键，选中变化时刷新内容；
/// delegate 提供行图标的屏幕位置，面板据此从图标缩放弹出/收回
@MainActor
final class QuickLook: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    struct Item {
        let row: Int
        let url: URL
        let icon: NSImage
    }

    static let shared = QuickLook()
    private var items: [Item] = []
    /// 按空格时有焦点的列表（SwiftUI Table 底层的 NSTableView），用于换算行图标坐标
    private weak var tableView: NSTableView?

    var isVisible: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
    }

    func toggle(_ urls: [Item]) {
        isVisible ? close() : show(urls)
    }

    func close() {
        QLPreviewPanel.shared().orderOut(nil)
    }

    func updateIfVisible(_ urls: [Item]) {
        guard isVisible else { return }
        urls.isEmpty ? close() : show(urls)
    }

    private func show(_ urls: [Item]) {
        guard !urls.isEmpty, let panel = QLPreviewPanel.shared() else { return }
        self.items = urls
        let responder = NSApp.keyWindow?.firstResponder as? NSView
        if let table = responder as? NSTableView ?? responder?.enclosingScrollView?.documentView as? NSTableView {
            tableView = table
        }
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.currentPreviewItemIndex = 0
        panel.orderFront(nil)
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { items.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { items[index].url as NSURL }
    }

    /// 当前预览项图标在屏幕上的位置；行不可见时返回 .zero，面板退化为淡入淡出
    nonisolated func previewPanel(_ panel: QLPreviewPanel!,
                                  sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
        let url = (item as? NSURL) as URL?
        return MainActor.assumeIsolated {
            guard let table = tableView, let window = table.window,
                  let row = items.first(where: { $0.url == url })?.row,
                  row < table.numberOfRows else { return .zero }
            let cell = table.frameOfCell(atColumn: 0, row: row)
            guard table.visibleRect.intersects(cell) else { return .zero }
            // 名称列的图标在单元格最左侧，20×20 垂直居中
            let icon = NSRect(x: cell.minX + 2, y: cell.midY - 10, width: 20, height: 20)
            return window.convertToScreen(table.convert(icon, to: nil))
        }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, transitionImageFor item: (any QLPreviewItem)!,
                                  contentRect: UnsafeMutablePointer<NSRect>!) -> Any! {
        let url = (item as? NSURL) as URL?
        let icon: NSImage? = MainActor.assumeIsolated { items.first(where: { $0.url == url })?.icon }
        return icon
    }
}

// MARK: - 表格身份与排序缓存

/// Table 的身份：仅由列表代次决定（换目录或可见条目减少时 Pane 会换新代次，规避 SwiftUI Table 骤减崩溃）
private struct TableIdentity: Hashable {
    let generation: UUID
}

/// 后台排序结果：`files` 记录这份行数据是由哪批输入算出来的，输入一变（换目录、改搜索）即视为未就绪
private struct AsyncSort {
    var files: [FileItem] = []
    var rows: [FileItem] = []
}

/// 排序结果缓存：files / sortOrder 相同则复用上次的排序数组
private final class FileListSortCache {
    private var files: [FileItem] = []
    private var order: [FileSortComparator] = []
    private var result: [FileItem] = []

    func sorted(_ files: [FileItem], order: [FileSortComparator]) -> [FileItem] {
        if files == self.files, order == self.order { return result }
        let sorted = FileSortComparator.fastSorted(files, order: order) ?? files.sorted(using: order)
        self.files = files
        self.order = order
        self.result = sorted
        return sorted
    }
}
