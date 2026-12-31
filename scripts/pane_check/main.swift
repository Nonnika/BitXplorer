// Pane tableGeneration / setFiles 与 TreeNode 加载自检：见 run.sh
import Foundation

/// 断言失败时打印原因并以非零码退出
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok {
        print("FAIL line \(line): \(what)")
        exit(1)
    }
}

/// 造一个位于 dir 下的普通文件条目，避免测试依赖真实磁盘
func makeItem(_ dir: URL, _ name: String) -> FileItem {
    FileItem(url: dir.appendingPathComponent(name), isDirectory: false, size: 1, modificationDate: nil)
}

/// @MainActor：Pane 与 UI 共享的 @Observable 状态统一在主线程读写（#12-8）
@MainActor
func runChecks() async {
    let dirA = URL(fileURLWithPath: "/tmp/dirA")
    let dirB = URL(fileURLWithPath: "/tmp/dirB")

    // 1. 首次加载（filesURL == nil -> dirA）触发重建
    let pane = Pane()
    let gen0 = pane.tableGeneration
    pane.setFiles([makeItem(dirA, "a.txt"), makeItem(dirA, "b.txt")], for: dirA)
    check(pane.tableGeneration != gen0, "首次加载 dirA 应更新 tableGeneration")
    check(pane.filesURL == dirA, "filesURL 应更新为 dirA")

    // 2. 同目录刷新，数量不变或增加时保持 tableGeneration
    let gen1 = pane.tableGeneration
    pane.setFiles([makeItem(dirA, "a.txt"), makeItem(dirA, "b.txt")], for: dirA)
    check(pane.tableGeneration == gen1, "同目录条目数不变时不应重建")
    pane.setFiles([makeItem(dirA, "a.txt"), makeItem(dirA, "b.txt"), makeItem(dirA, "c.txt")], for: dirA)
    check(pane.tableGeneration == gen1, "同目录条目数增加时不应重建")

    // 3. 同目录刷新，数量减少（隐藏文件/删除/watcher 缩减）触发重建
    pane.setFiles([makeItem(dirA, "a.txt")], for: dirA)
    let gen2 = pane.tableGeneration
    check(gen2 != gen1, "同目录条目数减少时应更新 tableGeneration")

    // 4. 切换目录即使条目数不变或增加也触发重建
    pane.setFiles([makeItem(dirB, "x.txt"), makeItem(dirB, "y.txt")], for: dirB)
    let gen3 = pane.tableGeneration
    check(gen3 != gen2, "切换目录即使条目数增加也应更新 tableGeneration")
    check(pane.filesURL == dirB, "filesURL 应更新为 dirB")

    // 5. 搜索词激活时：总列表变大但过滤后的 displayedFiles 变小，仍触发重建
    pane.searchText = "match"
    pane.setFiles([makeItem(dirB, "match1.txt"), makeItem(dirB, "match2.txt")], for: dirB)
    let gen4 = pane.tableGeneration
    pane.setFiles([
        makeItem(dirB, "match1.txt"),
        makeItem(dirB, "other1.txt"),
        makeItem(dirB, "other2.txt"),
    ], for: dirB)
    check(pane.files.count == 3 && pane.displayedFiles.count == 1, "总条目数增加而搜索过滤后条目数减少")
    check(pane.tableGeneration != gen4, "搜索过滤后可见条目数减少时应更新 tableGeneration")

    // 6. 两个独立的 Pane 实例拥有不同的初始 tableGeneration（双栏切栏/关栏不冲突）
    let otherPane = Pane()
    check(otherPane.tableGeneration != pane.tableGeneration, "不同 Pane 实例的 tableGeneration 应互不相同")

    // 7. displayedFiles：初始为空；setFiles 后与 files 一致
    let sp = Pane()
    check(sp.displayedFiles.isEmpty, "初始 displayedFiles 应为空")
    sp.setFiles([
        makeItem(dirB, "match-a.txt"),
        makeItem(dirB, "other.txt"),
    ], for: dirB)
    check(sp.displayedFiles == sp.files, "setFiles 后 displayedFiles 应等于 files")

    // 8. 搜索过滤：searchText 变化立即刷新 displayedFiles
    sp.searchText = "match"
    check(sp.displayedFiles.count == 1 && sp.displayedFiles.first?.name == "match-a.txt",
          "搜索过滤后应只显示 match 条目")

    // 9. 搜索状态下：可见条目数增加不重建，减少重建
    let sgen0 = sp.tableGeneration
    sp.setFiles([
        makeItem(dirB, "match-a.txt"),
        makeItem(dirB, "match-b.txt"),
        makeItem(dirB, "other.txt"),
    ], for: dirB)
    check(sp.displayedFiles.count == 2, "过滤后可见条目数应增加为 2")
    check(sp.tableGeneration == sgen0, "可见条目数增加时不应重建")
    sp.setFiles([
        makeItem(dirB, "match-a.txt"),
        makeItem(dirB, "other.txt"),
    ], for: dirB)
    check(sp.displayedFiles.count == 1, "过滤后可见条目数应减少为 1")
    check(sp.tableGeneration != sgen0, "可见条目数减少时应重建")

    // 10. 清空搜索词：displayedFiles 恢复为 files，且（可见条目变多）不触发额外重建
    let sgen1 = sp.tableGeneration
    sp.searchText = ""
    check(sp.displayedFiles == sp.files, "清空搜索后 displayedFiles 应等于 files")
    check(sp.tableGeneration == sgen1, "清空搜索使可见条目增加时不应重建")

    // 11. open() 只选列表里真实存在的行：列表未加载/文件不在列表里时不造一个选不中任何行的选区（#12-8）
    let op = Pane()
    op.navigate(to: dirB)
    op.setFiles([makeItem(dirB, "match-a.txt")], for: dirB)
    op.open(dirB.appendingPathComponent("match-a.txt"))
    check(op.selectedURLs == [makeItem(dirB, "match-a.txt").url], "open 已有文件应选中列表里的那一行")
    op.open(dirB.appendingPathComponent("ghost.txt"))
    check(op.selectedURLs.isEmpty, "open 列表里没有的路径不应留下选不中任何行的选区")
    // 列表还没加载：打开当前目录下的文件也不选中任何行
    let cold = Pane()
    cold.navigate(to: dirB)
    cold.open(dirB.appendingPathComponent("early.txt"))
    check(cold.selectedURLs.isEmpty, "列表未加载时 open 不应写入选区")

    // 12. TreeNode：读目录失败不缓存成空目录，留错误态并可重试（#12-5）
    let probe = FileManager.default.temporaryDirectory
        .appendingPathComponent("tree-node-check-\(UUID().uuidString)")
    // 先用一个普通文件占位：对文件做 contentsOfDirectory 会失败（ENOTDIR），不需要改权限
    FileManager.default.createFile(atPath: probe.path, contents: Data())
    let node = TreeNode(url: probe, name: "probe", isDirectory: true)
    await node.loadChildren()
    check(node.hasLoadError, "读目录失败应标错误态")
    check(node.children == nil && !node.isLoading, "读目录失败不产出子节点且退出加载态")
    // 换成真目录：同一个节点应重试（失败没有被当成「已加载的空目录」缓存掉）
    try? FileManager.default.removeItem(at: probe)
    try? FileManager.default.createDirectory(at: probe.appendingPathComponent("child"), withIntermediateDirectories: true)
    await node.loadChildren()
    check(!node.hasLoadError, "重试成功后错误态应清除")
    check(node.children?.map(\.name) == ["child"], "重试后应加载到子目录")
    await node.loadChildren()
    check(node.children?.map(\.name) == ["child"], "成功加载过就不再重扫（子项保持原样）")

    // 13. TreeNode：被取消的加载不落缓存，之后再调还能正常加载（#12-6）
    let cancelledNode = TreeNode(url: probe, name: "probe", isDirectory: true)
    let cancelled = Task { @MainActor in
        withUnsafeCurrentTask { $0?.cancel() }
        await cancelledNode.loadChildren()
    }
    await cancelled.value
    check(cancelledNode.children == nil && !cancelledNode.hasLoadError && !cancelledNode.isLoading,
          "取消后不缓存结果、不标错误态")
    await cancelledNode.loadChildren()
    check(cancelledNode.children?.map(\.name) == ["child"], "取消后再加载能正常拿到子目录")

    // 14. 空目录是成功（无子节点、无错误态），不是失败
    let emptyDir = probe.appendingPathComponent("child")
    let emptyNode = TreeNode(url: emptyDir, name: "child", isDirectory: true)
    await emptyNode.loadChildren()
    check(emptyNode.children == nil && !emptyNode.hasLoadError, "空目录：无子节点但没有错误态")

    try? FileManager.default.removeItem(at: probe)

    // 15. SidebarFavorite.adding：负数插入位置被夹到 0，不 trap
    let added = SidebarFavorite.adding([URL(fileURLWithPath: "/tmp/neg")], to: Data(), at: -1)
    check(SidebarFavorite.decode(added).first?.path == "/tmp/neg", "负数 index 夹到开头")

    print("pane_check OK")
}

// 顶层代码可 await；runChecks 自身 @MainActor，Pane/TreeNode 都在主 actor 上访问
await runChecks()
