import Foundation
import Observation

/// 侧边栏目录树节点
@MainActor
@Observable
final class TreeNode: Identifiable {
    let id = UUID()
    let url: URL
    let name: String
    let symbolName: String
    let isDirectory: Bool
    /// 位于 iCloud 云盘（含开启了「桌面与文稿」同步的文件夹），侧边栏右侧显示云标
    private(set) var isICloud: Bool

    /// 子节点；nil 表示还没加载（或加载后为空目录）
    private(set) var children: [TreeNode]?
    /// 后台加载进行中，视图据此显示加载指示器
    private(set) var isLoading = false
    /// 已尝试加载过子节点，避免每次展开都重新扫目录
    private var hasLoadedChildren = false

    init(
        url: URL,
        name: String? = nil,
        symbolName: String = "folder",
        isDirectory: Bool = true,
        isICloud: Bool? = nil
    ) {
        self.url = url.standardizedFileURL
        self.name = name ?? (url.path == "/" ? "Macintosh HD" : url.lastPathComponent)
        self.symbolName = symbolName
        self.isDirectory = isDirectory
        // 默认只用路径判断，避免每个节点在主线程初始化时同步查磁盘；准确值在 loadChildren 后台任务里补上
        self.isICloud = isICloud ?? TreeNode.isICloudPath(url)
    }

    /// 后台扫描子目录（仅目录且只扫一次），顺带用磁盘查询校准自己的 iCloud 标记
    func loadChildren() async {
        guard isDirectory, !hasLoadedChildren, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }

        let targetURL = self.url
        let result = await Task.detached(priority: .userInitiated) {
            () -> (children: [(url: URL, isICloud: Bool)], isICloud: Bool) in
            let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isUbiquitousItemKey]
            let contents = (try? FileManager.default.contentsOfDirectory(
                at: targetURL,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]
            )) ?? []

            var children: [(url: URL, isICloud: Bool)] = []
            for url in contents {
                guard !url.lastPathComponent.hasPrefix(".") else { continue }
                guard let values = try? url.resourceValues(forKeys: Set(keys)),
                      (values.isDirectory ?? false), !(values.isPackage ?? false) else { continue }
                let isICloud = values.isUbiquitousItem == true || TreeNode.isICloudPath(url)
                children.append((url, isICloud))
            }
            children.sort {
                $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending
            }
            let ownICloud = (try? targetURL.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true
                || TreeNode.isICloudPath(targetURL)
            return (children, ownICloud)
        }.value

        if isICloud != result.isICloud { isICloud = result.isICloud }
        let loaded = result.children.map { TreeNode(url: $0.url, isICloud: $0.isICloud) }
        children = loaded.isEmpty ? nil : loaded
        hasLoadedChildren = true
    }

    /// 侧边栏的四个默认根节点：个人目录、应用程序、用户、磁盘根
    static func defaultRoots() -> [TreeNode] {
        [
            TreeNode(
                url: FileManager.default.homeDirectoryForCurrentUser,
                name: "个人目录",
                symbolName: "house"
            ),
            TreeNode(
                url: URL(fileURLWithPath: "/Applications", isDirectory: true),
                name: "应用程序",
                symbolName: "square.grid.2x2"
            ),
            TreeNode(
                url: URL(fileURLWithPath: "/Users", isDirectory: true),
                name: "用户",
                symbolName: "person.2"
            ),
            TreeNode(
                url: URL(fileURLWithPath: "/", isDirectory: true),
                name: "Macintosh HD",
                symbolName: "internaldrive"
            ),
        ]
    }

    /// iCloud 云盘路径判定：云盘内的项目都落在 `~/Library/Mobile Documents/` 下
    private nonisolated static func isICloudPath(_ url: URL) -> Bool {
        url.path.contains("/Library/Mobile Documents/")
    }
}

/// 侧边栏「快速访问」条目（用户可增删、排序、换图标），以 JSON 存在 @AppStorage
struct SidebarFavorite: Codable, Hashable, Sendable {
    var path: String
    var symbol: String

    /// @AppStorage 键名
    static let storageKey = "sidebarFavorites"

    /// 从未保存过（空数据）时的默认条目，同 Finder
    static let defaults = ["Desktop": "menubar.dock.rectangle", "Documents": "doc", "Downloads": "arrow.down.circle"]
        .sorted { $0.key < $1.key }
        .map { SidebarFavorite(path: NSHomeDirectory() + "/" + $0.key, symbol: $0.value) }

    /// 解码存盘的条目；空数据或解析失败时回落到 `defaults`
    static func decode(_ data: Data) -> [SidebarFavorite] {
        data.isEmpty ? defaults : (try? JSONDecoder().decode([SidebarFavorite].self, from: data)) ?? defaults
    }

    /// 编码待存盘；失败时返回空数据（下次读取即回落 `defaults`）
    static func encode(_ list: [SidebarFavorite]) -> Data {
        (try? JSONEncoder().encode(list)) ?? Data()
    }

    /// 加入（已存在则不重复）；index 为插入位置，nil 追加到末尾
    static func adding(_ urls: [URL], to data: Data, at index: Int? = nil) -> Data {
        var list = decode(data)
        var position = min(index ?? list.count, list.count)
        for url in urls {
            let path = url.standardizedFileURL.path
            guard !list.contains(where: { $0.path == path }) else { continue }
            list.insert(SidebarFavorite(path: path, symbol: "folder"), at: position)
            position += 1
        }
        return encode(list)
    }
}
