import AppKit
import SwiftUI

/// 关于窗口：应用图标、版本、系统要求与项目链接
struct AboutView: View {
    var body: some View {
        VStack(spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage ?? NSImage())
                .resizable()
                .frame(width: 80, height: 80)

            Text("BitXplore")
                .font(.title2.bold())

            VStack(alignment: .leading, spacing: 6) {
                Text("版本 \(AppVersion.marketing) (Build \(AppVersion.build))")
                Text("需 macOS 27.0 或更高版本")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                Link("Nonnika.Y", destination: URL(string: "https://github.com/Nonnika?tab=overview")!)
                Text("·").foregroundStyle(.secondary)
                Link("项目主页", destination: URL(string: "https://github.com/Nonnika/BitXplorer")!)
            }
            .font(.callout)
        }
        .padding(28)
        .frame(width: 340)
    }
}

/// 跨场景共享的焦点值：主窗口写入、菜单命令读取，用于区分 ⌘W 关栏还是关窗口
extension FocusedValues {
    /// 主窗口为 key 时提供其是否处于双栏
    @Entry var mainWindowIsDualPane: Bool?
}

/// 应用入口：持有全部顶层状态（面板、剪贴板、各触发器），定义主窗口与菜单命令，
/// 并在首次启动时打开权限引导窗口
@main
struct BitXploreApp: App {
    // MARK: - 环境与状态

    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.mainWindowIsDualPane) private var mainWindowIsDualPane

    /// 侧边栏根节点（快速访问 + 目录树）
    @State private var sidebarRoots: [TreeNode] = TreeNode.defaultRoots()
    /// 左右两栏的模型：开启双栏（⌘D）时 panes[1] 才显示，菜单命令作用于 activePane
    @State private var panes = [Pane(), Pane()]
    /// 活动栏索引（0 左栏 / 1 右栏）
    @State private var activePane = 0
    /// 是否处于双栏模式（⌘D 切换）
    @State private var isDualPane = false
    /// 双栏分隔条位置（0~1），经 MainContentView.clampSplit 夹紧
    @State private var splitFraction: CGFloat = 0.5
    /// ⌘F 触发计数器，MainContentView 监听后聚焦搜索框
    @State private var searchFocusTrigger = 0
    /// ⌘P 触发计数器，MainContentView 监听后打开命令面板
    @State private var paletteTrigger = 0
    /// 剪贴板中的文件 URL，复制与剪切共用
    @State private var clipboardURLs: [URL] = []
    /// 剪贴板内容是否为剪切：粘贴后移动文件并清空，复制则保留
    @State private var clipboardIsCut = false
    /// 是否显示隐藏文件（⌘⇧. 切换）
    @State private var isShowingHiddenFiles = false
    /// App 级操作（粘贴/废纸篓）完成后 +1，MainContentView 监听后重载列表
    @State private var refreshTick = 0
    /// 首次启动引导是否已展示（已安装版本沿用同名键，勿改键名）
    @AppStorage("hasSeenOnboarding") private var hasSeenOnboarding = false
    /// 是否启用 Vim 键位（已安装版本沿用同名键，勿改键名）
    @AppStorage("vimMode") private var isVimModeEnabled = true
    /// 是否显示右侧 Git 提交树面板（⌘⌥G / 工具栏按钮切换，跨启动保留）
    @AppStorage("showGitTree") private var isShowingGitTree = false

    /// 文件操作服务：无状态，可直接在后台任务中复用
    private let fsService = FileSystemService()

    // MARK: - 生命周期

    /// 关掉系统「按住显示重音字符」，让 Vim 的 hjkl 支持长按连续触发
    init() {
        // Vim 键位需要长按 hjkl 连续触发；系统默认的「按住显示重音字符」会吞掉字母键的自动重复。
        // 写在 registration 域：只作用于本进程、不落盘；须在 NSApplication 读取文本输入设置前完成。
        // 改动 Vim 开关后重启应用生效
        if UserDefaults.standard.object(forKey: "vimMode") as? Bool ?? true {
            UserDefaults.standard.register(defaults: ["ApplePressAndHoldEnabled": false])
        }
    }

    // MARK: - 面板与剪贴板操作

    /// 活动栏的模型引用（@Observable class：读写都直接作用于该实例，不再经数组整体写回）
    private var active: Pane { panes[activePane] }

    /// 切换双栏（⌘D）：新开的右栏从当前目录出发
    private func toggleDualPane() {
        if isDualPane {
            isDualPane = false
            activePane = 0
        } else {
            // 新开的右栏从当前目录出发
            panes[1].navigate(to: panes[0].currentURL)
            isDualPane = true
            activePane = 1
        }
    }

    /// ⌘W：关闭活动栏，剩下的一栏归位到 panes[0]
    /// （Pane 是引用类型：用 swapAt 而不是赋值，避免两个索引指向同一个实例）
    private func closeActivePane() {
        if activePane == 0 { panes.swapAt(0, 1) }
        isDualPane = false
        activePane = 0
    }

    /// 粘贴：剪切则移动（执行后清空），复制则保留（可多次粘贴）；取消时保留剪贴板
    private func paste() {
        guard !clipboardURLs.isEmpty else { return }
        let urls = clipboardURLs
        let isCut = clipboardIsCut
        let destination = active.currentURL
        let service = fsService
        Task {
            let executed = await service.pasteItems(urls, to: destination, isCut: isCut)
            if isCut && executed {
                clipboardURLs = []
                clipboardIsCut = false
            }
            refreshTick += 1
        }
    }

    /// 从 resource bundle 设置 Dock 图标（bundle 名由 Package.swift 的 copy 规则决定，改名需同步）
    private func setAppIcon() {
        guard let bundleURL = Bundle.main.url(forResource: "BitXplore_BitXplore", withExtension: "bundle"),
              let bundle = Bundle(url: bundleURL),
              let icnsURL = bundle.url(forResource: "AppIcon", withExtension: "icns") else { return }
        NSApp.applicationIconImage = NSImage(contentsOf: icnsURL)
    }

    // MARK: - 场景

    var body: some Scene {
        Window("BitXplore", id: "main") {
            NavigationSplitView {
                SidebarTreeView(
                    roots: sidebarRoots,
                    currentURL: $panes[activePane].currentURL,
                    onSelect: { url in
                        // 只改 currentURL，列表加载统一由 PaneView.onChange 触发
                        active.navigate(to: url)
                    }
                )
                .navigationSplitViewColumnWidth(min: 180, ideal: 220)
            } detail: {
                MainContentView(
                    panes: $panes,
                    activePane: $activePane,
                    isDualPane: isDualPane,
                    splitFraction: $splitFraction,
                    searchFocusTrigger: searchFocusTrigger,
                    paletteTrigger: paletteTrigger,
                    clipboardURLs: $clipboardURLs,
                    clipboardIsCut: $clipboardIsCut,
                    showHiddenFiles: $isShowingHiddenFiles,
                    showGitTree: $isShowingGitTree,
                    fsService: fsService,
                    refreshTick: refreshTick,
                    onNewFolder: { active.newFolderTrigger += 1 }
                )
            }
            .navigationSplitViewStyle(.balanced)
            .focusedSceneValue(\.mainWindowIsDualPane, isDualPane)
            .frame(minWidth: 800, minHeight: 500)
            .onAppear {
                setAppIcon()
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
                // 首次启动弹出授权引导（唯一持久化的用户状态）
                if !hasSeenOnboarding {
                    hasSeenOnboarding = true
                    openWindow(id: "onboarding")
                }
            }
        }
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1100, height: 700)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("关于 BitXplore") {
                    openWindow(id: "about")
                }
            }

            CommandGroup(replacing: .help) {
                Button("个人目录访问权限引导…") {
                    openWindow(id: "onboarding")
                }
            }

            // 替换系统「关闭」：双栏时 ⌘W 关当前栏，否则照常关窗口
            CommandGroup(replacing: .saveItem) {
                Button(mainWindowIsDualPane == true ? "关闭当前栏" : "关闭窗口") {
                    if mainWindowIsDualPane == true { closeActivePane() } else { NSApp.keyWindow?.performClose(nil) }
                }
                .keyboardShortcut("w", modifiers: .command)
            }

            CommandGroup(after: .newItem) {
                Button("新建文件夹") {
                    active.newFolderTrigger += 1
                }
                .keyboardShortcut("n", modifiers: .command)
            }

            CommandGroup(after: .toolbar) {
                Button(isShowingHiddenFiles ? "隐藏隐藏项目" : "显示隐藏项目") {
                    isShowingHiddenFiles.toggle()
                }
                .keyboardShortcut(".", modifiers: [.command, .shift])

                Button(isShowingGitTree ? "隐藏 Git 提交树" : "显示 Git 提交树") {
                    isShowingGitTree.toggle()
                }
                .keyboardShortcut("g", modifiers: [.command, .option])

                Toggle("Vim 键位", isOn: $isVimModeEnabled)

                Button(isDualPane ? "关闭双栏视图" : "双栏视图") {
                    toggleDualPane()
                }
                .keyboardShortcut("d", modifiers: .command)

                Button("分隔条左移") {
                    withAnimation(.snappy) { splitFraction = MainContentView.clampSplit(splitFraction - 0.1) }
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!isDualPane)

                Button("分隔条右移") {
                    withAnimation(.snappy) { splitFraction = MainContentView.clampSplit(splitFraction + 0.1) }
                }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!isDualPane)

                Divider()

                Button("搜索") { searchFocusTrigger += 1 }
                    .keyboardShortcut("f", modifiers: .command)

                Button("命令面板…") { paletteTrigger += 1 }
                    .keyboardShortcut("p", modifiers: [.command, .option])
            }

            CommandMenu("前往") {
                Button("上一级目录") {
                    active.goUp()
                }
                .keyboardShortcut(.upArrow, modifiers: .command)
                .disabled(!active.canGoUp)

                Button("下一级目录") {
                    active.goDown()
                }
                .keyboardShortcut(.downArrow, modifiers: .command)
                .disabled(!active.canGoDown)

                Divider()

                Button("前往文件夹…") {
                    active.isEditingPath = true
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
            }

            CommandGroup(after: .pasteboard) {
                Button("复制") {
                    // zip 包内条目先在后台解出，粘贴时才有真实文件可拷
                    let selection = active.selectedURLs
                    let service = fsService
                    Task {
                        let urls = await Task.detached(priority: .userInitiated) {
                            selection.compactMap { try? service.materialize($0) }
                        }.value
                        guard !Task.isCancelled else { return }
                        clipboardURLs = urls
                        clipboardIsCut = false
                    }
                }
                .keyboardShortcut("c", modifiers: .command)
                .disabled(active.selectedURLs.isEmpty)

                Button("剪切") {
                    clipboardURLs = Array(active.selectedURLs)
                    clipboardIsCut = true
                    active.selectedURLs = []
                }
                .keyboardShortcut("x", modifiers: .command)
                .disabled(active.selectedURLs.isEmpty || ZipArchive.split(active.currentURL) != nil)

                Button("粘贴") {
                    paste()
                }
                .keyboardShortcut("v", modifiers: .command)
                .disabled(clipboardURLs.isEmpty)

                Divider()

                Button("重命名") {
                    active.renameTrigger += 1
                }
                .disabled(active.selectedURLs.count != 1)

                Button("移到废纸篓") {
                    let urls = Array(active.selectedURLs)
                    let service = fsService
                    Task {
                        await service.moveToTrash(urls)
                        refreshTick += 1
                    }
                }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(active.selectedURLs.isEmpty || ZipArchive.split(active.currentURL) != nil)
            }
        }

        Window("欢迎使用 BitXplore", id: "onboarding") {
            OnboardingView()
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Window("关于 BitXplore", id: "about") {
            AboutView()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }
}
