import SwiftUI
import AppKit

/// 首次启动引导：在欢迎界面一次性顺序触发所有受 macOS 保护目录的系统授权弹窗，
/// 并保留可选的「完全磁盘访问权限」入口以覆盖个人目录下的其他位置
struct OnboardingView: View {
    struct FolderTarget: Identifiable, Sendable {
        enum Status: Equatable, Sendable {
            case pending, requesting, granted, denied
        }

        let id: String
        let name: String
        let symbol: String
        let url: URL
        var status: Status
    }

    @Environment(\.dismiss) private var dismiss
    @State private var fullDisk: Bool
    @State private var targets: [FolderTarget]
    @State private var isRequesting = false
    @State private var hasAttemptedRequest = false
    @State private var requestTask: Task<Void, Never>?

    init() {
        let fda = Self.hasFullDiskAccess()
        _fullDisk = State(initialValue: fda)
        _targets = State(initialValue: Self.discoverTargets(initialStatus: fda ? .granted : .pending))
    }

    private var grantedCount: Int {
        fullDisk ? targets.count : targets.count { $0.status == .granted }
    }

    private var allGranted: Bool {
        fullDisk || (!targets.isEmpty && targets.allSatisfy { $0.status == .granted })
    }

    private var hasDenied: Bool {
        targets.contains { $0.status == .denied }
    }

    /// 完全磁盘访问没有系统弹窗、也无查询 API；惯用探测：只有获授权的进程才能打开 TCC 数据库，
    /// 打开失败不会触发任何提示
    nonisolated static func hasFullDiskAccess() -> Bool {
        let fd = open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    /// 实际列出目录内容以触发（或验证）macOS TCC 文件夹授权弹窗，仅在用户主动触发后调用
    nonisolated static func probeAccess(at url: URL) -> Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: url.path)) != nil
    }

    /// 只用 fileExists / mountedVolumeURLs 发现存在的受保护目录与挂载卷，绝不在初始化时触发 TCC 弹窗
    static func discoverTargets(initialStatus: FolderTarget.Status) -> [FolderTarget] {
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

        let keys: [URLResourceKey] = [.volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsInternalKey, .volumeIsLocalKey]
        if let volumes = fm.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) {
            var addedRemovable = false
            var addedNetwork = false
            for vol in volumes where vol.path != "/" {
                let vals = try? vol.resourceValues(forKeys: Set(keys))
                let isLocal = vals?.volumeIsLocal ?? true
                if isLocal {
                    let external = vals?.volumeIsRemovable == true || vals?.volumeIsEjectable == true || vals?.volumeIsInternal == false
                    if external, !addedRemovable {
                        addedRemovable = true
                        list.append(FolderTarget(id: "removable", name: "外接磁盘", symbol: "externaldrive",
                                                 url: vol, status: initialStatus))
                    }
                } else if !addedNetwork {
                    addedNetwork = true
                    list.append(FolderTarget(id: "network", name: "网络宗卷", symbol: "externaldrive.connected.to.line.below",
                                             url: vol, status: initialStatus))
                }
            }
        }

        return list
    }

    var body: some View {
        VStack(spacing: 16) {
            AccessAnimation(grantedCount: grantedCount, totalCount: targets.count)
                .frame(height: 175)
                .accessibilityHidden(true)

            VStack(spacing: 6) {
                Text(allGranted ? "已获得全部文件夹访问权限" : "一次性授予文件夹访问权限")
                    .font(.title2.bold())
                Text(allGranted
                     ? "BitXplore 现在可以直接浏览和管理这些位置的文件。"
                     : "点击下方按钮，系统将依次弹出「桌面」「文稿」「下载」等位置的访问确认，一次性完成授权。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            VStack(spacing: 0) {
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
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))

            if !fullDisk {
                Button("需要访问整个磁盘？前往「完全磁盘访问权限」…", action: openFullDiskSettings)
                    .buttonStyle(.link)
                    .font(.caption)
            }

            HStack {
                if !allGranted {
                    Button("稍后") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                Spacer()
                if allGranted {
                    Button("开始使用") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                } else if hasDenied && !isRequesting {
                    Button("打开系统设置", action: openFilesAndFoldersSettings)
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                } else {
                    Button(isRequesting ? "正在申请…" : "一键申请权限", action: startRequestAll)
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(isRequesting)
                }
            }
        }
        .padding(24)
        .frame(width: 460)
        .onDisappear { requestTask?.cancel() }
        // 轮询仅在用户开启了「完全磁盘访问」或此前已被拒绝且当前在系统设置里重新勾选时自动变绿
        .task {
            while !allGranted, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, !isRequesting else { continue }
                if Self.hasFullDiskAccess() {
                    withAnimation(.snappy) {
                        fullDisk = true
                        for i in targets.indices { targets[i].status = .granted }
                    }
                    continue
                }
                if hasAttemptedRequest {
                    for i in targets.indices where targets[i].status == .denied {
                        guard !Task.isCancelled, !isRequesting else { break }
                        let url = targets[i].url
                        let ok = await Task.detached(priority: .userInitiated) {
                            Self.probeAccess(at: url)
                        }.value
                        if ok, !Task.isCancelled {
                            withAnimation(.snappy) { targets[i].status = .granted }
                        }
                    }
                }
            }
        }
    }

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

    private func startRequestAll() {
        requestTask?.cancel()
        isRequesting = true
        hasAttemptedRequest = true
        requestTask = Task {
            defer { isRequesting = false }
            for i in targets.indices {
                guard !Task.isCancelled else { return }
                if targets[i].status == .granted { continue }
                let url = targets[i].url
                withAnimation(.snappy) { targets[i].status = .requesting }
                let ok = await Task.detached(priority: .userInitiated) {
                    Self.probeAccess(at: url)
                }.value
                guard !Task.isCancelled else { return }
                withAnimation(.snappy) { targets[i].status = ok ? .granted : .denied }
            }
            if Self.hasFullDiskAccess() {
                withAnimation(.snappy) {
                    fullDisk = true
                    for i in targets.indices { targets[i].status = .granted }
                }
            }
        }
    }

    private func openFilesAndFoldersSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!)
    }

    private func openFullDiskSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
        // 在 Finder 中选中自身，方便直接拖进授权列表
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }
}

/// 抽象动画：中心方块代表 App，外环代表受保护位置，环上节点代表各个目录。
/// 未授权：节点灰色、连线静止、外环虚线缓慢旋转并有脉冲在“试探”；
/// 逐个授权：对应节点变绿且连线上数据流亮起；全部授权后外环闭合变绿。减少动态效果时静止
private struct AccessAnimation: View {
    let grantedCount: Int
    let totalCount: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var allGranted: Bool { totalCount > 0 && grantedCount >= totalCount }

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { timeline in
            let t = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate
            Canvas { g, size in
                let c = CGPoint(x: size.width / 2, y: size.height / 2)
                let tint: Color = allGranted ? .green : .accentColor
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
                g.stroke(circle(c, ring), with: .color(tint.opacity(allGranted ? 0.55 : 0.35)),
                         style: StrokeStyle(lineWidth: 2, dash: allGranted ? [] : [6, 8], dashPhase: t * 10))

                // 节点 = 各受保护文件夹
                let count = max(totalCount, 3)
                for i in 0..<count {
                    let nodeGranted = allGranted || i < grantedCount
                    let nodeColor: Color = nodeGranted ? .green : .gray
                    let angle = Double(i) / Double(count) * 2 * .pi - .pi / 2 + t * 0.15
                    let p = CGPoint(x: c.x + cos(angle) * ring, y: c.y + sin(angle) * ring)

                    var line = Path()
                    line.move(to: c)
                    line.addLine(to: p)
                    g.stroke(line, with: .color(nodeColor.opacity(nodeGranted ? 0.6 : 0.3)),
                             style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [3, 7],
                                                dashPhase: nodeGranted ? -t * 24 : 0))

                    let breathe = nodeGranted ? 0 : (sin(t * 2 + Double(i)) + 1) * 2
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
