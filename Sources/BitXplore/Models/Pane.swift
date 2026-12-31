import Foundation
import Observation

/// 单个文件面板的状态（双栏模式下每栏一份）— 含「上一级/下一级」目录层级导航
/// @MainActor：UI 共享的 @Observable 状态统一在主线程读写（与 TreeNode 一致）；
/// @Observable：每栏独立模型，选中/搜索等高频变化只失效真正读取它的视图，
/// 不再因为改写 `@State [Pane]` 数组而让整窗（含另一栏）重算
@MainActor
@Observable
final class Pane {
    // MARK: - 状态

    /// 当前目录
    var currentURL = URL(fileURLWithPath: NSHomeDirectory())
    /// 当前目录的完整条目列表（含被搜索词过滤掉的部分，视图读 displayedFiles）
    private(set) var files: [FileItem] = []
    /// `files` 实际所属的目录。换目录时 currentURL 立即变，files 要等后台加载完才换
    private(set) var filesURL: URL?
    /// 每次换目录或可见行数缩小时换新值，触发 FileListView 重建 Table
    private(set) var tableGeneration = UUID()
    /// 搜索过滤后的文件列表（缓存，随 files / searchText 变化重算一次，避免视图每次 body 重复过滤）
    private(set) var displayedFiles: [FileItem] = []
    /// 当前选中的条目，双向绑定给 FileListView 与菜单命令
    var selectedURLs: Set<URL> = []
    /// 搜索词；变化时重算 displayedFiles，可见条目缩小时顺带换 tableGeneration
    var searchText = "" {
        didSet {
            guard searchText != oldValue else { return }
            refreshDisplayed(bumpGenerationOnShrink: true)
        }
    }
    /// 底部路径栏是否处于编辑态（面包屑栏与菜单命令都能切换）
    var isEditingPath = false
    /// 菜单命令递增，仅作用于当前活动面板
    var newFolderTrigger = 0
    /// 菜单命令递增，触发当前活动面板进入重命名
    var renameTrigger = 0
    /// 导航后待选中的项目（打开文件路径时：进入其所在目录并选中它）
    var pendingSelection: URL?

    /// 「上一级」离开的目录栈，供「下一级」原路返回
    private var downStack: [URL] = []

    // MARK: - 导航

    /// 当前目录不是磁盘根，可以上一级
    var canGoUp: Bool { currentURL.path != "/" }
    /// 下级栈非空，可以回到上次「上一级」离开的目录
    var canGoDown: Bool { !downStack.isEmpty }

    /// 上一级：返回父目录并记住出发目录
    func goUp() {
        guard canGoUp else { return }
        downStack.append(currentURL)
        currentURL = currentURL.deletingLastPathComponent()
    }

    /// 下一级：回到最近一次「上一级」离开的目录
    func goDown() {
        if let url = downStack.popLast() { currentURL = url }
    }

    /// 打开一个路径：文件夹/zip 直接进入；文件则进入其所在目录并选中它
    func open(_ url: URL) {
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        if isDir.boolValue || ZipArchive.isZip(url) || (!exists && ZipArchive.split(url) != nil) {
            navigate(to: url)
            return
        }
        let parent = url.deletingLastPathComponent()
        // 目录 URL 的尾部斜杠会让 == 判不等（deletingLastPathComponent 产出带目录标记的 URL），
        // 统一按标准化路径比：否则「在当前目录里打开文件」会走 else 分支，
        // 白白触发一次整目录重载（并清掉搜索词）
        if parent.standardizedFileURL.path == currentURL.standardizedFileURL.path {
            // 只选列表里真实存在的行：列表还没加载完时不造一个选不中任何行的 URL
            // （否则状态栏「已选 N 个」与可见行对不上）
            selectedURLs = files.first { $0.url.standardizedFileURL == url.standardizedFileURL }
                .map { [$0.url] } ?? []
        } else {
            pendingSelection = url
            navigate(to: parent)
        }
    }

    /// 其它导航（双击/面包屑/边栏）作废下级栈，与浏览器前进栈同语义
    func navigate(to url: URL) {
        downStack.removeAll()
        currentURL = url
    }

    // MARK: - 文件列表

    /// 按当前搜索词过滤；搜索词为空时原样返回，省掉一次遍历
    private func displayed(_ items: [FileItem]) -> [FileItem] {
        guard !searchText.isEmpty else { return items }
        return items.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    /// 重算 displayedFiles；可见条目减少时（可选）换新 tableGeneration
    private func refreshDisplayed(bumpGenerationOnShrink: Bool) {
        let shown = displayed(files)
        if bumpGenerationOnShrink && shown.count < displayedFiles.count { tableGeneration = UUID() }
        displayedFiles = shown
    }

    /// 更新目录列表；换目录或可见条目减少时换新 tableGeneration，迫使 Table 重建
    /// （规避 SwiftUI Table 在数据缩小时的 ForEach.IDGenerator 越界崩溃）
    func setFiles(_ items: [FileItem], for url: URL) {
        let shown = displayed(items)
        let shouldRebuild = url != filesURL || shown.count < displayedFiles.count
        files = items
        filesURL = url
        displayedFiles = shown
        if shouldRebuild { tableGeneration = UUID() }
    }
}
