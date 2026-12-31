import AppKit
import Foundation
import UniformTypeIdentifiers

/// 文件系统服务 - 无状态，负责目录读取与文件操作
final class FileSystemService: Sendable {

    /// 把用户输入/粘贴的路径解析为存在的 URL（或 zip 包内路径）；无法解析返回 nil。
    /// 容忍复制路径时常见的形态：首尾引号、file:// 链接、~、相对 base 的路径、终端里的反斜杠转义
    static func resolve(_ input: String, relativeTo base: URL) -> URL? {
        var raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.count >= 2, let quote = raw.first, quote == raw.last, quote == "\"" || quote == "'" {
            raw = String(raw.dropFirst().dropLast())
        }
        guard !raw.isEmpty else { return nil }

        var candidates: [URL] = []
        if raw.hasPrefix("file://"), let url = URL(string: raw), url.isFileURL {
            candidates.append(url)
        } else {
            // 先按原样，再试去掉反斜杠转义（"My\ File" → "My File"）；无反斜杠时不做这一步
            var texts = [raw]
            if raw.contains("\\") { texts.append(unescapeBackslashes(raw)) }
            for text in texts {
                let expanded = (text as NSString).expandingTildeInPath
                candidates.append(expanded.hasPrefix("/")
                    ? URL(fileURLWithPath: expanded)
                    : URL(fileURLWithPath: expanded, relativeTo: base))
            }
        }
        return candidates.map(\.standardizedFileURL).first {
            FileManager.default.fileExists(atPath: $0.path) || ZipArchive.split($0) != nil
        }
    }

    /// 去掉终端风格的反斜杠转义（"My\ File" → "My File"）；末尾孤立的反斜杠原样保留
    private static func unescapeBackslashes(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        var escaping = false
        for ch in s {
            if escaping {
                out.append(ch)
                escaping = false
            } else if ch == "\\" {
                escaping = true
            } else {
                out.append(ch)
            }
        }
        if escaping { out.append("\\") }
        return out
    }

    /// 读取指定路径下的文件列表（同步、可重入，调用方负责放后台线程）
    /// 排序由视图按用户选择的列统一完成（并缓存），这里保留目录原始顺序避免重复的 ICU 全量排序
    func listDirectory(at url: URL, showHidden: Bool = false) throws -> [FileItem] {
        if Task.isCancelled { throw CancellationError() }
        if let (zip, inner) = ZipArchive.split(url) {
            return try ZipArchive.list(zip: zip, inner: inner, showHidden: showHidden)
        }
        return try listRealDirectory(at: url, showHidden: showHidden)
    }

    /// 真实目录的直接子项；后台列举被定时取消（快速连续导航）时尽早抛出取消
    private func listRealDirectory(at url: URL, showHidden: Bool) throws -> [FileItem] {
        if let items = try bulkListDirectory(at: url, showHidden: showHidden) { return items }
        // 兜底：目录打不开或文件系统不支持批量枚举时，退回逐项 stat 的旧路径
        return try enumeratedListDirectory(at: url, showHidden: showHidden)
    }

    /// 用 `getattrlistbulk(2)` 一次取回一批条目的 name/objtype/modtime/size，
    /// 省掉逐项 stat 与 URL 资源值桥接（20000 项目录从 ~140ms 降到 ~57ms）
    /// - 返回 nil 表示这条路走不通（`open` 失败 / 文件系统不支持），调用方回退旧路径；
    ///   已经取到部分条目时按已有结果返回，不再重复枚举
    private func bulkListDirectory(at url: URL, showHidden: Bool) throws -> [FileItem]? {
        // `open` 在本类里被同名方法遮住，显式写 Darwin.
        let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var attrList = attrlist()
        attrList.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        attrList.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS)
            | UInt32(ATTR_CMN_NAME)
            | UInt32(ATTR_CMN_OBJTYPE)
            | UInt32(ATTR_CMN_MODTIME)
            | UInt32(ATTR_CMN_FLAGS)
        attrList.fileattr = UInt32(ATTR_FILE_DATALENGTH)

        // 单次 64KB：20000 项的目录约 10 次调用
        let bufferSize = 65536
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { buffer.deallocate() }
        guard let baseAddr = buffer.baseAddress else { return nil }

        var items: [FileItem] = []
        var scanned = 0
        while true {
            let count = getattrlistbulk(fd, &attrList, baseAddr, bufferSize, UInt64(FSOPT_NOFOLLOW))
            // count < 0：不支持的卷（ENOTSUP/EINVAL）或读取中途出错 —— 一条都没拿到就交回旧路径
            if count < 0 { return items.isEmpty ? nil : items }
            if count == 0 { return items } // 枚举结束

            var entryPtr = UnsafeRawPointer(baseAddr)
            for _ in 0..<count {
                // 后台列举被取消（快速连续导航）时尽快退出，同旧实现每 64 项检查一次
                if scanned % 64 == 0, Task.isCancelled { throw CancellationError() }
                scanned += 1

                let entryLen = Int(entryPtr.loadUnaligned(as: UInt32.self))
                guard entryLen > 0 else { break }
                let nextEntryPtr = entryPtr.advanced(by: entryLen)
                defer { entryPtr = nextEntryPtr }

                // 条目布局：长度 + 返回位图 + 按位图升序紧凑排列的属性值（无对齐填充），名字串放在定长区之后
                var cursor = entryPtr.advanced(by: MemoryLayout<UInt32>.size)
                let returned = cursor.loadUnaligned(as: attribute_set_t.self)
                cursor = cursor.advanced(by: MemoryLayout<attribute_set_t>.size)
                guard (returned.commonattr & UInt32(ATTR_CMN_NAME)) != 0 else { continue }

                let nameRef = cursor.loadUnaligned(as: attrreference_t.self)
                let namePtr = cursor.advanced(by: Int(nameRef.attr_dataoffset)).assumingMemoryBound(to: UInt8.self)
                var nameLen = Int(nameRef.attr_length)
                while nameLen > 0 && namePtr[nameLen - 1] == 0 { nameLen -= 1 }
                cursor = cursor.advanced(by: MemoryLayout<attrreference_t>.size)
                guard nameLen > 0 else { continue }
                // 隐藏项：getattrlistbulk 不做过滤，按旧实现 `.skipsHiddenFiles` 的语义自己筛
                if !showHidden, namePtr[0] == 0x2E { continue } // 以 "." 开头

                var isDirectory = false
                if (returned.commonattr & UInt32(ATTR_CMN_OBJTYPE)) != 0 {
                    isDirectory = cursor.loadUnaligned(as: UInt32.self) == VDIR.rawValue
                    cursor = cursor.advanced(by: MemoryLayout<UInt32>.size)
                }

                var modificationDate: Date?
                if (returned.commonattr & UInt32(ATTR_CMN_MODTIME)) != 0 {
                    let stamp = cursor.loadUnaligned(as: timespec.self)
                    let time = TimeInterval(stamp.tv_sec) + TimeInterval(stamp.tv_nsec) / 1_000_000_000
                    modificationDate = Date(timeIntervalSince1970: time)
                    cursor = cursor.advanced(by: MemoryLayout<timespec>.size)
                }

                if (returned.commonattr & UInt32(ATTR_CMN_FLAGS)) != 0 {
                    let bsdFlags = cursor.loadUnaligned(as: UInt32.self)
                    cursor = cursor.advanced(by: MemoryLayout<UInt32>.size)
                    if !showHidden, (bsdFlags & UInt32(UF_HIDDEN)) != 0 { continue } // chflags hidden
                }

                // 目录不返回 DATALENGTH → size 为 nil（旧实现的 resourceValues.fileSize 对目录也是 nil）
                var size: Int64?
                if (returned.fileattr & UInt32(ATTR_FILE_DATALENGTH)) != 0 {
                    size = cursor.loadUnaligned(as: Int64.self)
                }

                // 非法 UTF-8 名字按旧行为（URL.lastPathComponent）替换坏字节，不崩
                let nameBuf = UnsafeBufferPointer(start: namePtr, count: nameLen)
                let name = String(bytes: nameBuf, encoding: .utf8) ?? String(decoding: nameBuf, as: UTF8.self)
                // appending(path:) 比 appendingPathComponent 快约 3 倍；目录补斜杠以保持 hasDirectoryPath
                let childURL = url.appending(
                    path: name,
                    directoryHint: isDirectory ? .isDirectory : .notDirectory
                )
                items.append(FileItem(
                    url: childURL,
                    name: name,
                    isDirectory: isDirectory,
                    size: size,
                    modificationDate: modificationDate
                ))
            }
        }
    }

    /// `listRealDirectory` 的兜底实现：`FileManager` 枚举 + 每项 `resourceValues`（逐项 stat）
    private func enumeratedListDirectory(at url: URL, showHidden: Bool) throws -> [FileItem] {
        let keys: [URLResourceKey] = [
            .fileSizeKey,
            .contentModificationDateKey,
            .isDirectoryKey
        ]

        let options: FileManager.DirectoryEnumerationOptions = showHidden
            ? [.skipsSubdirectoryDescendants]
            : [.skipsHiddenFiles, .skipsSubdirectoryDescendants]

        let urls = try FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: keys,
            options: options
        )
        // 后台列举被取消（快速连续导航）时尽快退出，不再逐项读取资源值
        var items: [FileItem] = []
        items.reserveCapacity(urls.count)
        for (index, url) in urls.enumerated() {
            if index % 64 == 0, Task.isCancelled { throw CancellationError() }
            items.append(FileItem(url: url))
        }
        return items
    }

    /// 将文件移动到废纸篓（先弹窗确认），返回失败的个数
    @MainActor
    @discardableResult
    func moveToTrash(_ urls: [URL]) async -> Int {
        guard !urls.isEmpty else { return 0 }

        let alert = NSAlert()
        alert.messageText = "移到废纸篓"
        alert.informativeText = urls.count == 1
            ? "确定要将「\(urls[0].lastPathComponent)」移到废纸篓吗？"
            : "确定要将这 \(urls.count) 个项目移到废纸篓吗？"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "移到废纸篓")
        alert.addButton(withTitle: "取消")
        alert.buttons[1].keyEquivalent = "\u{1b}" // Esc
        guard alert.runModal() == .alertFirstButtonReturn else { return 0 }

        let failures = await Task.detached(priority: .userInitiated) {
            var failures = 0
            for url in urls {
                do {
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                } catch {
                    failures += 1
                }
            }
            return failures
        }.value
        if failures > 0 {
            let failAlert = NSAlert()
            failAlert.messageText = "\(failures) 个项目无法移到废纸篓"
            failAlert.informativeText = "请检查文件权限后重试。"
            failAlert.runModal()
        }
        return failures
    }

    /// 在 Finder 中打开文件夹
    @MainActor
    func openInFinder(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    /// 磁盘上可直接访问的 URL：zip 包内文件先解出到临时目录，其余原样返回
    /// 调用方在后台线程调用（视图侧已包在 Task.detached 中）
    func materialize(_ url: URL) throws -> URL {
        guard let (zip, inner) = ZipArchive.split(url), !inner.isEmpty else { return url }
        return try ZipArchive.extract(zip: zip, inner: inner)
    }

    /// 用默认应用打开文件；zip 包内文件先解出到临时目录再打开
    @MainActor
    func openFile(_ url: URL) async {
        do {
            let target = try await Task.detached(priority: .userInitiated) { [self] in try materialize(url) }.value
            NSWorkspace.shared.open(target)
        } catch {
            let alert = NSAlert()
            alert.messageText = "无法打开「\(url.lastPathComponent)」"
            alert.informativeText = error as? ZipArchive.ZipError == .encrypted
                ? "该文件已加密，请用其他工具解压。"
                : "压缩包已损坏或使用了不支持的压缩方式。"
            alert.runModal()
        }
    }

    /// 支持当前文件的系统共享服务（用于右键「共享」悬停子菜单）。
    /// macOS 13 起的 standardShareMenuItem 只弹出 popover、不提供悬停子菜单，这里沿用 sharingServices(forItems:)
    @MainActor
    func sharingServices(for urls: [URL]) -> [NSSharingService] {
        let key = urls.map(\.path).joined(separator: "\0") as NSString
        if let cached = Self.sharingServicesCache.object(forKey: key) as? [NSSharingService] {
            return cached
        }
        let services = NSSharingService.sharingServices(forItems: urls)
        if !services.isEmpty { Self.sharingServicesCache.setObject(services as NSArray, forKey: key) }
        return services
    }

    /// 会话级缓存：共享服务扩展列表在一次运行中基本不变，右键菜单每次构建无需重新枚举
    @MainActor
    private static let sharingServicesCache: NSCache<NSString, NSArray> = {
        let cache = NSCache<NSString, NSArray>()
        cache.countLimit = 16
        return cache
    }()

    /// 把服务作用于这些 URL 指向的文件：zip 包内条目先解出到临时目录，一个都解不出就只响铃
    @MainActor
    func perform(_ service: NSSharingService, with urls: [URL]) async {
        let files = await Task.detached(priority: .userInitiated) { [self] in
            urls.compactMap { try? materialize($0) }
        }.value
        guard !files.isEmpty else { NSSound.beep(); return }
        service.perform(withItems: files)
    }

    /// 复制文本到剪贴板（多个路径/名称按行拼接）
    @MainActor
    func copyToPasteboard(_ string: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
    }

    // MARK: - 打开方式 / 终端

    /// 能打开该文件的 App，默认 App 排第一；zip 包内条目不在磁盘上，按扩展名类型查询
    @MainActor
    func applications(toOpen url: URL) -> [URL] {
        let onDisk = FileManager.default.fileExists(atPath: url.path)
        // 按 (路径, 是否在磁盘) 缓存：zip 包内条目与同名磁盘文件的结果不同
        let key = "\(onDisk ? "d" : "z"):\(url.path)" as NSString
        if let cached = Self.applicationsCache.object(forKey: key) as? [URL] {
            return cached
        }
        let workspace = NSWorkspace.shared
        let type = UTType(filenameExtension: url.pathExtension) ?? .data
        let all = onDisk ? workspace.urlsForApplications(toOpen: url) : workspace.urlsForApplications(toOpen: type)
        let preferred = onDisk ? workspace.urlForApplication(toOpen: url) : workspace.urlForApplication(toOpen: type)
        let result: [URL] = preferred.map { first in [first] + all.filter { $0 != first } } ?? all
        if !result.isEmpty { Self.applicationsCache.setObject(result as NSArray, forKey: key) }
        return result
    }

    /// 打开方式结果缓存（会话级）：新装 App 后重启生效，避免每次右键都做两次 LaunchServices 查询
    @MainActor
    private static let applicationsCache: NSCache<NSString, NSArray> = {
        let cache = NSCache<NSString, NSArray>()
        cache.countLimit = 64
        return cache
    }()

    /// 用指定 App 打开这些 URL：zip 包内条目先解出到临时目录；打开失败不提示（由调用方场景决定）
    @MainActor
    func open(_ urls: [URL], with app: URL) async {
        let files = await Task.detached(priority: .userInitiated) { [self] in
            urls.compactMap { try? materialize($0) }
        }.value
        let configuration = NSWorkspace.OpenConfiguration()
        try? await NSWorkspace.shared.open(files, withApplicationAt: app, configuration: configuration)
    }

    /// 常见终端。多数终端支持「用它打开文件夹」即在该目录开新窗口；
    /// 少数不支持的，以新实例启动并用命令行参数指定工作目录
    private static let terminals: [(bundleID: String, arguments: (@Sendable (String) -> [String])?)] = [
        ("com.apple.Terminal", nil),
        ("com.googlecode.iterm2", nil),
        ("com.mitchellh.ghostty", nil),
        ("dev.warp.Warp-Stable", nil),
        ("net.kovidgoyal.kitty", { ["--directory", $0] }),
        ("org.alacritty", { ["--working-directory", $0] }),
        ("com.github.wez.wezterm", { ["start", "--cwd", $0] }),
    ]

    /// 本机已安装的终端 App（机器级常量：首次查询后缓存一次，安装新终端后重启生效）
    @MainActor
    func installedTerminals() -> [URL] {
        Self.cachedTerminals
    }

    @MainActor private static let cachedTerminals: [URL] = terminals.compactMap {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.bundleID)
    }

    /// 用指定终端 App 在该目录开窗口；`terminals` 里有参数表的终端以新实例加参数启动
    @MainActor
    func openInTerminal(_ directory: URL, app: URL) {
        let bundleID = Bundle(url: app)?.bundleIdentifier
        let config = NSWorkspace.OpenConfiguration()
        if let arguments = Self.terminals.first(where: { $0.bundleID == bundleID })?.arguments {
            config.arguments = arguments(directory.path)
            config.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: app, configuration: config)
        } else {
            NSWorkspace.shared.open([directory], withApplicationAt: app, configuration: config)
        }
    }

    // MARK: - 副本 / 压缩 / 解压

    /// 创建副本（「xxx 副本」「xxx 副本 2」…），返回新 URL；失败项跳过并弹窗提示
    @discardableResult
    func duplicate(_ urls: [URL]) -> [URL] {
        var copies: [URL] = []
        var failures: [OperationFailure] = []
        for url in urls {
            let dest = nextAvailableName(for: url, in: url.deletingLastPathComponent())
            do {
                try FileManager.default.copyItem(at: url, to: dest)
                copies.append(dest)
            } catch {
                failures.append(OperationFailure(name: url.lastPathComponent, message: error.localizedDescription))
            }
        }
        if !failures.isEmpty { Self.presentFailure(title: "无法创建副本", failures: failures) }
        return copies
    }

    /// 压缩为 zip（单项「名称.zip」，多项「归档.zip」），放在同一目录；返回生成的文件
    /// ponytail: 主线程同步执行，大目录会卡顿；需要时挪到后台并显示进度
    @discardableResult
    func compress(_ urls: [URL]) -> URL? {
        guard let dir = urls.first?.deletingLastPathComponent() else { return nil }
        let name = urls.count == 1 ? urls[0].lastPathComponent + ".zip" : "归档.zip"
        let dest = uniqueURL(name, in: dir)
        // -y 保留符号链接；-- 之后都是文件名
        let arguments = ["-r", "-y", "-q", dest.path, "--"] + urls.map(\.lastPathComponent)
        guard let status = run("/usr/bin/zip", arguments, in: dir) else {
            Self.presentFailure(title: "无法压缩", name: dest.lastPathComponent, message: "无法启动 zip 工具")
            return nil
        }
        guard status == 0 else {
            // 失败的半成品归档不留：唯一命名保证 dest 此前不存在
            try? FileManager.default.removeItem(at: dest)
            Self.presentFailure(title: "无法压缩", name: dest.lastPathComponent, message: "zip 退出码 \(status)")
            return nil
        }
        return dest
    }

    /// 解压到同目录（同「归档实用工具」）：包内只有一个顶层项目时直接放出该项目，
    /// 否则放进以压缩包命名的新文件夹；返回放出的项目
    @discardableResult
    func extractZip(_ zip: URL) -> URL? {
        let dir = zip.deletingLastPathComponent()
        let temp = dir.appendingPathComponent(".BitXplore-unzip-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        guard let status = run("/usr/bin/ditto", ["-x", "-k", zip.path, temp.path]) else {
            Self.presentFailure(title: "无法解压", name: zip.lastPathComponent, message: "无法启动 ditto 工具")
            return nil
        }
        guard status == 0 else {
            Self.presentFailure(title: "无法解压", name: zip.lastPathComponent, message: "ditto 退出码 \(status)")
            return nil
        }

        let items = ((try? FileManager.default.contentsOfDirectory(at: temp, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent != "__MACOSX" }
        let (source, name) = items.count == 1
            ? (items[0], items[0].lastPathComponent)
            : (temp, zip.deletingPathExtension().lastPathComponent)
        let dest = uniqueURL(name, in: dir)
        do {
            try FileManager.default.moveItem(at: source, to: dest)
            return dest
        } catch {
            Self.presentFailure(title: "无法解压", name: zip.lastPathComponent,
                                message: error.localizedDescription)
            return nil
        }
    }

    /// Finder 式不重名：「名称」「名称 2」「名称 3」…
    private func uniqueURL(_ name: String, in dir: URL) -> URL {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = dir.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return candidate
    }

    /// 运行外部工具并等待退出；返回退出码，工具无法启动时返回 nil
    private func run(_ tool: String, _ arguments: [String], in dir: URL? = nil) -> Int32? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.currentDirectoryURL = dir
        guard (try? process.run()) != nil else { return nil }
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// 新建「未命名文件夹」（重名则「未命名文件夹 2」…）
    func createUntitledFolder(in dir: URL) throws -> URL {
        let newURL = uniqueURL("未命名文件夹", in: dir)
        try FileManager.default.createDirectory(at: newURL, withIntermediateDirectories: false)
        return newURL
    }

    /// 重命名文件或文件夹
    func renameItem(at url: URL, to newName: String) throws -> URL {
        let newURL = url.deletingLastPathComponent().appendingPathComponent(newName)
        try FileManager.default.moveItem(at: url, to: newURL)
        return newURL
    }

    /// 粘贴（移动或复制），目标已存在同名项时弹窗询问。
    /// 返回 true 表示剪切有实际执行（调用方应清空剪贴板）；全部被跳过/取消/失败时返回 false
    @MainActor
    @discardableResult
    func pasteItems(_ urls: [URL], to destination: URL, isCut: Bool) async -> Bool {
        // 同名冲突去重（剪贴板里可能有不同目录的同名项），保持原顺序供弹窗展示
        var conflictNames: [String] = []
        for url in urls {
            let name = url.lastPathComponent
            let dest = destination.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: dest.path), !conflictNames.contains(name) {
                conflictNames.append(name)
            }
        }
        var conflictAction: ConflictAction = .skip

        if !conflictNames.isEmpty {
            let alert = NSAlert()
            alert.messageText = "「\(destination.lastPathComponent)」中已存在同名项目"
            let list = conflictNames.count <= 3
                ? conflictNames.joined(separator: "、")
                : "\(conflictNames.count) 个项目"
            alert.informativeText = "「\(list)」已存在，要如何处理？"
            alert.addButton(withTitle: "替换")
            if isCut {
                alert.addButton(withTitle: "跳过")
                alert.addButton(withTitle: "取消")
            } else {
                alert.addButton(withTitle: "保留两者")
                alert.addButton(withTitle: "跳过")
            }
            alert.buttons[2].keyEquivalent = "\u{1b}" // Esc

            switch alert.runModal() {
            case .alertFirstButtonReturn:
                conflictAction = .replace
            case .alertSecondButtonReturn:
                conflictAction = isCut ? .skip : .keepBoth
            default:
                if isCut { return false } // 取消：什么都不做
                conflictAction = .skip
            }
        }

        // 文件 I/O 放到后台，避免大文件/大目录复制时卡住主线程
        let conflicts = Set(conflictNames)
        let action = conflictAction
        let result = await Task.detached(priority: .userInitiated) { [self] in
            executePaste(urls, to: destination, isCut: isCut, conflictNames: conflicts, conflictAction: action)
        }.value
        if !result.failures.isEmpty {
            Self.showFailureAlert(title: "无法粘贴", failures: result.failures)
        }
        return isCut && result.completed > 0
    }

    /// 执行粘贴的文件 I/O（不弹窗，供 pasteItems 与自检复用）。
    /// 同目录复制粘贴时目标就是源本身：替换分支直接跳过，绝不移除源；
    /// 替换已存在的目标走 replaceItemAt 原子替换，失败时原目标与源都保持原样。
    func executePaste(_ urls: [URL],
                      to destination: URL,
                      isCut: Bool,
                      conflictNames: Set<String>,
                      conflictAction: ConflictAction) -> PasteResult {
        let fm = FileManager.default
        let destPath = destination.standardizedFileURL.path
        var result = PasteResult()
        for url in urls {
            let name = url.lastPathComponent
            if conflictNames.contains(name), conflictAction == .skip { continue }
            // 剪切到原目录：无意义，跳过
            if isCut && url.deletingLastPathComponent().standardizedFileURL.path == destPath { continue }
            // 目标目录在源目录内部（含相同）：复制/移动目录进自身会无限递归，跳过
            let srcPath = url.standardizedFileURL.path
            if destPath == srcPath || destPath.hasPrefix(srcPath + "/") { continue }

            var dest = destination.appendingPathComponent(name)
            var replacing = false
            if fm.fileExists(atPath: dest.path) {
                if conflictAction == .keepBoth {
                    dest = nextAvailableName(for: url, in: destination)
                } else if conflictAction == .replace && conflictNames.contains(name) {
                    // 同目录「复制 → 粘贴」：目标就是源本身，替换等于删源，直接跳过
                    if isSameItem(url, dest) { continue }
                    replacing = true
                } else {
                    continue
                }
            }
            do {
                if replacing {
                    try replaceItem(at: dest, with: url, isCut: isCut)
                } else if isCut {
                    try fm.moveItem(at: url, to: dest)
                } else {
                    try fm.copyItem(at: url, to: dest)
                }
                result.completed += 1
            } catch {
                result.failures.append(OperationFailure(name: name, message: error.localizedDescription))
            }
        }
        return result
    }

    /// 用源项替换已存在的目标项：复制先落到目标旁的临时项再原子替换；剪切由 replaceItemAt 直接移入。
    /// 任一步失败都保留原目标（旧实现先 removeItem 目标，复制失败就丢数据）
    private func replaceItem(at dest: URL, with source: URL, isCut: Bool) throws {
        let fm = FileManager.default
        if isCut {
            _ = try fm.replaceItemAt(dest, withItemAt: source)
            return
        }
        let staging = dest.deletingLastPathComponent()
            .appendingPathComponent(".BitXplore-paste-\(UUID().uuidString)")
        do {
            try fm.copyItem(at: source, to: staging)
            _ = try fm.replaceItemAt(dest, withItemAt: staging)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    /// 两个 URL 是否指向同一个磁盘项（同目录粘贴时目标就是源本身）
    private func isSameItem(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.path == b.standardizedFileURL.path
            || a.resolvingSymlinksInPath().standardizedFileURL.path
                == b.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// 拖放落下。目标在 zip 内（或就是 zip 文件）则加入压缩包；
    /// 否则沿用 Finder 语义：同一卷移动，跨卷或按住 ⌥ 复制
    @MainActor
    func dropItems(_ urls: [URL], to destination: URL) async {
        let urls = urls.filter { $0.standardizedFileURL != destination.standardizedFileURL }
        guard !urls.isEmpty else { return }
        if let (zip, inner) = ZipArchive.split(destination) {
            await addToZip(urls, zip: zip, inner: inner)
            return
        }
        let optionHeld = NSEvent.modifierFlags.contains(.option)
        // ponytail: 混合来源时只要有一个跨卷就全部复制；需要时按条目分别决定
        let copy = await Task.detached(priority: .userInitiated) {
            func volume(_ url: URL) -> AnyHashable? {
                (try? url.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? AnyHashable
            }
            let destVolume = volume(destination)
            return optionHeld || urls.contains { volume($0) != destVolume }
        }.value
        await pasteItems(urls, to: destination, isCut: !copy)
    }

    /// 加入压缩包：同名条目先确认替换
    @MainActor
    private func addToZip(_ urls: [URL], zip: URL, inner: String) async {
        let existing = Set(((try? ZipArchive.list(zip: zip, inner: inner, showHidden: true)) ?? []).map(\.name))
        let conflicts = urls.map(\.lastPathComponent).filter(existing.contains)
        if !conflicts.isEmpty {
            let alert = NSAlert()
            alert.messageText = "「\(zip.lastPathComponent)」中已存在同名项目"
            let more = conflicts.count > 3 ? " 等 \(conflicts.count) 项" : ""
            alert.informativeText = "「\(conflicts.prefix(3).joined(separator: "、"))」\(more)将被替换。"
            alert.addButton(withTitle: "替换")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        // zip 拷贝 + 外部进程等待放后台，避免大文件加入时卡住主线程
        do {
            try await Task.detached(priority: .userInitiated) {
                try ZipArchive.add(urls, to: zip, inner: inner)
            }.value
        } catch {
            let alert = NSAlert()
            alert.messageText = "无法加入「\(zip.lastPathComponent)」"
            alert.informativeText = "\(error.localizedDescription)"
            alert.runModal()
        }
    }

    /// 生成不冲突的副本名（"xxx 副本"、"xxx 副本 2"...）
    private func nextAvailableName(for url: URL, in destination: URL) -> URL {
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        func name(_ suffix: String) -> String { ext.isEmpty ? "\(base) \(suffix)" : "\(base) \(suffix).\(ext)" }
        var candidate = destination.appendingPathComponent(name("副本"))
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = destination.appendingPathComponent(name("副本 \(n)"))
            n += 1
        }
        return candidate
    }

    // MARK: - 失败提示

    /// 单个失败项（名称 + 原因），供弹窗与自检使用
    struct OperationFailure: Sendable {
        let name: String
        let message: String
    }

    /// 同名冲突的处理方式
    enum ConflictAction: Sendable {
        case replace
        case keepBoth
        case skip
    }

    /// 粘贴执行结果：实际完成的项目数与失败项
    struct PasteResult: Sendable {
        var completed = 0
        var failures: [OperationFailure] = []
    }

    /// 在主线程弹出失败提示；详情最多列 3 条
    @MainActor
    private static func showFailureAlert(title: String, failures: [OperationFailure]) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = failureDetail(failures)
        alert.alertStyle = .warning
        alert.runModal()
    }

    /// 文件 I/O 常在后台线程执行：把失败提示投递到主线程弹窗
    private static func presentFailure(title: String, failures: [OperationFailure]) {
        Task { @MainActor in showFailureAlert(title: title, failures: failures) }
    }

    /// 单条失败项的便捷入口（失败也不能吞：带原因弹窗提示）
    private static func presentFailure(title: String, name: String, message: String) {
        presentFailure(title: title, failures: [OperationFailure(name: name, message: message)])
    }

    /// 失败列表的正文文案
    private static func failureDetail(_ failures: [OperationFailure]) -> String {
        let shown = failures.prefix(3).map { "「\($0.name)」：\($0.message)" }.joined(separator: "\n")
        return failures.count > 3 ? shown + "\n… 共 \(failures.count) 项" : shown
    }

    /// 验证文件名是否合法（macOS 文件名仅禁 "/": 和 "." ".."）
    func isValidFileName(_ name: String) -> Bool {
        !name.isEmpty
            && !name.contains("/")
            && !name.contains(":")
            && name != "."
            && name != ".."
    }
}
