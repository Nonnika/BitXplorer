import AppKit
import SwiftUI

/// 首次启动引导：在欢迎界面一次性顺序触发所有受 macOS 保护目录的系统授权弹窗，
/// 并保留可选的「完全磁盘访问权限」入口以覆盖个人目录下的其他位置
struct OnboardingView: View {
    /// 单个受保护位置：显示名、SF Symbol 图标名、真实路径与当前授权状态
    private struct FolderTarget: Identifiable, Sendable {
        /// 授权状态流转：待授权 → 申请中 → 已允许 / 未允许
        enum Status: Equatable, Sendable {
            case pending, requesting, granted, denied
        }

        let id: String
        let name: String
        let symbol: String
        /// 该位置的绝对路径，申请授权时用真实列目录来触发或验证
        let url: URL
        /// 由本视图驱动的授权状态
        var status: Status
    }

    // MARK: - 环境与状态

    @Environment(\.dismiss) private var dismiss
    /// 是否已获「完全磁盘访问权限」：为真时所有位置直接视为已允许
    @State private var isFullDiskAccessGranted = false
    /// 待授权的受保护位置列表
    @State private var targets: [FolderTarget] = []
    /// 尚在后台探测受保护位置与挂载卷（避免僵死网络卷卡住建窗）
    @State private var isDiscovering = true

    // MARK: - 派生状态

    /// 已授权的位置数量：完全磁盘访问视为全部授权
    private var grantedCount: Int {
        isFullDiskAccessGranted ? targets.count : targets.count { $0.status == .granted }
    }

    /// 是否已覆盖全部位置，用于把界面切到「已获得权限」的收尾状态
    private var isAllGranted: Bool {
        !isDiscovering && (isFullDiskAccessGranted || targets.allSatisfy { $0.status == .granted })
    }

    /// 是否有位置被明确拒绝，据此给出「打开系统设置」入口
    private var hasDenied: Bool {
        targets.contains { $0.status == .denied }
    }

    // MARK: - 权限探测

    /// 完全磁盘访问没有系统弹窗、也无查询 API；惯用探测：只有获授权的进程才能打开 TCC 数据库，
    /// 打开失败不会触发任何提示
    private nonisolated static func hasFullDiskAccess() -> Bool {
        let fd = open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    /// 实际列出目录内容以触发（或验证）macOS TCC 文件夹授权弹窗；放后台执行，避免弹窗等待阻塞主线程
    private nonisolated static func probeAccess(at url: URL) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            (try? FileManager.default.contentsOfDirectory(atPath: url.path)) != nil
        }.value
    }

    /// 只用 fileExists / mountedVolumeURLs 发现存在的受保护目录与挂载卷，绝不在主线程或初始化时访问卷
    private nonisolated static func discoverTargets(initialStatus: FolderTarget.Status) -> [FolderTarget] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var list: [FolderTarget] = []

        func appendDir(_ id: String, _ name: String, _ symbol: String, url: URL) {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return }
            list.append(FolderTarget(id: id, name: name, symbol: symbol, url: url, status: initialStatus))
        }

        appendDir("desktop", "桌面", "menubar.dock.rectangle", url: home.appendingPathComponent("Desktop"))
        appendDir("documents", "文稿", "doc", url: home.appendingPathComponent("Documents"))
        appendDir("downloads", "下载", "arrow.down.circle", url: home.appendingPathComponent("Downloads"))
        appendDir("icloud", "iCloud 云盘", "icloud",
                  url: home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs"))

        let keys: [URLResourceKey] = [.volumeIsRemovableKey, .volumeIsEjectableKey,
                                      .volumeIsInternalKey, .volumeIsLocalKey]
        if let volumes = fm.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) {
            var hasAddedRemovable = false
            var hasAddedNetwork = false
            for vol in volumes where vol.path != "/" {
                let vals = try? vol.resourceValues(forKeys: Set(keys))
                let isLocal = vals?.volumeIsLocal ?? true
                if isLocal {
                    let isExternal = vals?.volumeIsRemovable == true || vals?.volumeIsEjectable == true
                        || vals?.volumeIsInternal == false
                    if isExternal, !hasAddedRemovable {
                        hasAddedRemovable = true
                        list.append(FolderTarget(id: "removable", name: "外接磁盘", symbol: "externaldrive",
                                                 url: vol, status: initialStatus))
                    }
                } else if !hasAddedNetwork {
                    hasAddedNetwork = true
                    list.append(FolderTarget(id: "network", name: "网络宗卷",
                                             symbol: "externaldrive.connected.to.line.below",
                                             url: vol, status: initialStatus))
                }
            }
        }

        return list
    }

    // MARK: - 视图

    var body: some View {
        VStack(spacing: 16) {
            AccessAnimation(grantedCount: grantedCount, totalCount: targets.count)
                .frame(height: 175)
                .accessibilityHidden(true)

            VStack(spacing: 6) {
                Text(isAllGranted ? "已获得全部文件夹访问权限" : "一次性授予文件夹访问权限")
                    .font(.title2.bold())
                Text(isAllGranted
                     ? "BitXplore 现在可以直接浏览和管理这些位置的文件。"
                     : "系统将依次弹出「桌面」「文稿」「下载」等位置的访问确认，请逐项点击允许。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            VStack(spacing: 0) {
                if isDiscovering {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在检查可访问位置…")
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                } else {
                    ForEach(Array(targets.enumerated()), id: \.element.id) { index, target in
                        if index > 0 { Divider().padding(.horizontal, 12) }
                        HStack {
                            Label(target.name, systemImage: target.symbol)
                            Spacer()
                            statusBadge(for: target.status)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                    }
                }
            }
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))

            if !isFullDiskAccessGranted {
                Button("需要访问整个磁盘？前往「完全磁盘访问权限」…", action: openFullDiskSettings)
                    .buttonStyle(.link)
                    .font(.caption)
            }

            HStack {
                if !isAllGranted {
                    Button("稍后") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                Spacer()
                if isAllGranted {
                    Button("开始使用") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                } else if hasDenied {
                    Button("打开系统设置", action: openFilesAndFoldersSettings)
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(24)
        .frame(width: 460)
        // 进页面即后台探测卷与授权状态，再逐个申请；视图消失时 SwiftUI 自动取消该任务
        .task { await prepare() }
    }

    // MARK: - 视图构建

    /// 每个位置右侧的状态徽标：待授权灰、申请中带进度环、允许绿、拒绝橙
    @ViewBuilder
    private func statusBadge(for status: FolderTarget.Status) -> some View {
        switch status {
        case .pending:
            Text("待授权")
                .foregroundStyle(.secondary)
        case .requesting:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("等待确认…")
                    .foregroundStyle(.secondary)
            }
        case .granted:
            Label("已允许", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .denied:
            Label("未允许", systemImage: "xmark.circle.fill")
                .foregroundStyle(.orange)
        }
    }

    // MARK: - 操作

    /// 后台探测完全磁盘访问与受保护位置（含挂载卷枚举），避免僵死的网络卷阻塞建窗主线程
    private func prepare() async {
        let hasFullDisk = await Task.detached(priority: .userInitiated) { Self.hasFullDiskAccess() }.value
        guard !Task.isCancelled else { return }
        let discovered = await Task.detached(priority: .userInitiated) {
            Self.discoverTargets(initialStatus: hasFullDisk ? .granted : .pending)
        }.value
        guard !Task.isCancelled else { return }
        isFullDiskAccessGranted = hasFullDisk
        targets = discovered
        isDiscovering = false
        await requestAll()
    }

    /// 顺序弹出各位置的授权确认：逐个用真实列目录触发 TCC 弹窗，结果写回对应状态；
    /// 之后每秒复查，直到全部允许（开启完全磁盘访问、或在系统设置里重新勾选后自动转绿）
    private func requestAll() async {
        for i in targets.indices where targets[i].status != .granted {
            guard !Task.isCancelled else { return }
            withAnimation(.snappy) { targets[i].status = .requesting }
            let isGranted = await Self.probeAccess(at: targets[i].url)
            guard !Task.isCancelled else { return }
            withAnimation(.snappy) { targets[i].status = isGranted ? .granted : .denied }
        }

        while !isAllGranted, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            if Self.hasFullDiskAccess() {
                grantAll()
                return
            }
            for i in targets.indices where targets[i].status == .denied {
                guard !Task.isCancelled else { return }
                if await Self.probeAccess(at: targets[i].url) {
                    withAnimation(.snappy) { targets[i].status = .granted }
                }
            }
        }
    }

    /// 完全磁盘访问已开启：所有位置直接视为已允许
    private func grantAll() {
        withAnimation(.snappy) {
            isFullDiskAccessGranted = true
            for i in targets.indices { targets[i].status = .granted }
        }
    }

    /// 打开「隐私与安全性 › 文件和文件夹」面板，供被拒绝的位置手动勾选
    private func openFilesAndFoldersSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!
        NSWorkspace.shared.open(url)
    }

    /// 打开「完全磁盘访问权限」面板，并在 Finder 中选中自身方便拖入授权列表
    private func openFullDiskSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
        NSWorkspace.shared.open(url)
        // 在 Finder 中选中自身，方便直接拖进授权列表
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }
}

/// 抽象动画：中心方块代表 App，外环代表受保护位置，环上节点代表各个目录。
/// 未授权：节点灰色、连线静止、外环虚线缓慢旋转并有脉冲在“试探”；
/// 逐个授权：对应节点变绿且连线上数据流亮起；全部授权后外环闭合变绿。减少动态效果时静止
private struct AccessAnimation: View {
    /// 已授权的位置数量
    let grantedCount: Int
    /// 位置总数：不足 3 个时按 3 个画节点，保证环形构图稳定
    let totalCount: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 全部授权后外环闭合变绿、节点不再呼吸
    private var isAllGranted: Bool { totalCount > 0 && grantedCount >= totalCount }

    var body: some View {
        // 全部授权后画面已闭合，暂停时间线避免窗口停留时空转重绘
        TimelineView(.animation(paused: reduceMotion || isAllGranted)) { timeline in
            let t = reduceMotion || isAllGranted ? 0 : timeline.date.timeIntervalSinceReferenceDate
            Canvas { g, size in
                let c = CGPoint(x: size.width / 2, y: size.height / 2)
                let tint: Color = isAllGranted ? .green : .accentColor
                let ring: CGFloat = 72
                func circle(_ p: CGPoint, _ r: CGFloat) -> Path {
                    Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
                }

                // 脉冲：从 App 向外扩散到外环
                for i in 0..<3 {
                    let p = (t / 3 + Double(i) / 3).truncatingRemainder(dividingBy: 1)
                    g.stroke(circle(c, 28 + p * (ring - 28)), with: .color(tint.opacity((1 - p) * 0.3)), lineWidth: 1.5)
                }

                // 外环：未全部授权时为旋转虚线，全部授权后闭合变绿
                g.stroke(circle(c, ring), with: .color(tint.opacity(isAllGranted ? 0.55 : 0.35)),
                         style: StrokeStyle(lineWidth: 2, dash: isAllGranted ? [] : [6, 8], dashPhase: t * 10))

                // 节点 = 各受保护文件夹
                let count = max(totalCount, 3)
                for i in 0..<count {
                    let isNodeGranted = isAllGranted || i < grantedCount
                    let nodeColor: Color = isNodeGranted ? .green : .gray
                    let angle = Double(i) / Double(count) * 2 * .pi - .pi / 2 + t * 0.15
                    let p = CGPoint(x: c.x + cos(angle) * ring, y: c.y + sin(angle) * ring)

                    var line = Path()
                    line.move(to: c)
                    line.addLine(to: p)
                    g.stroke(line, with: .color(nodeColor.opacity(isNodeGranted ? 0.6 : 0.3)),
                             style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [3, 7],
                                                dashPhase: isNodeGranted ? -t * 24 : 0))

                    let breathe = isNodeGranted ? 0 : (sin(t * 2 + Double(i)) + 1) * 2
                    g.fill(circle(p, 11 + breathe), with: .color(nodeColor.opacity(0.18)))
                    g.fill(circle(p, 7), with: .color(nodeColor))
                }

                // 中心：App
                let box = CGRect(x: c.x - 22, y: c.y - 22, width: 44, height: 44)
                g.fill(Path(roundedRect: box, cornerRadius: 12),
                       with: .linearGradient(Gradient(colors: [.accentColor.opacity(0.75), .accentColor]),
                                             startPoint: CGPoint(x: box.minX, y: box.minY),
                                             endPoint: CGPoint(x: box.maxX, y: box.maxY)))
            }
        }
    }
}
