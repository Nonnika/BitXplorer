import SwiftUI

/// 右键「神奇重命名」：把所选文件名中的文字替换掉，即命令面板 `%s` 的图形版（变量与规则见 TextReplace）
struct MagicRenameView: View {
    // MARK: - 环境与状态

    /// 待改名的文件（文件列表当前选中项）
    let urls: [URL]
    /// 改名后的新 URL，供列表刷新并选中
    let onDone: ([URL]) -> Void

    @Environment(\.dismiss) private var dismiss
    /// 查找表达式，支持通配、`$REGX(...)` 与变量
    @State private var target = ""
    /// 替换文本，支持 `$FILENAME`/`$SUFFIX`/`$DATETIME` 等变量
    @State private var replacement = ""
    /// 预览与改名共用的时间戳：两者用同一时间基准，`$DATETIME` 才会算出相同结果
    @State private var now = Date.now
    /// 当前有焦点的输入框，决定高亮描边与 Tab 切换目标
    @State private var focusedField: FocusField? = .target
    /// 预览结果在后台防抖计算，不再放进 body（每键对全部文件同步跑正则 + stat）
    @State private var changes: [TextReplace.Change] = []
    /// 表达式语法错误提示；nil 表示表达式不完整，无需提示
    @State private var parseMessage: String?
    /// 后台预览是否正在计算
    @State private var isPreviewing = false
    /// 改名是否正在执行，用于禁用按钮、避免重复提交
    @State private var isApplying = false

    /// 触发预览重算的输入组合：查找或替换内容一变就重新预览
    private struct PreviewKey: Hashable {
        let target: String
        let replacement: String
    }

    /// 查找框与替换框的焦点标识
    private enum FocusField {
        case target, replacement
    }

    // MARK: - 视图

    var body: some View {
        let ready = changes.count { $0.problem == nil }

        VStack(alignment: .leading, spacing: 12) {
            Text("神奇重命名 \(urls.count) 个文件")
                .font(.headline)

            Grid(alignment: .leading, verticalSpacing: 8) {
                GridRow {
                    Text("查找")
                        .gridColumnAlignment(.trailing)
                    field($target, prompt: "如 IMG_*、$REGX(\\d+) 或 $FILENAME", isTarget: true, which: .target) {
                        focusedField = .replacement
                    }
                }
                GridRow {
                    Text("替换为")
                    field($replacement, prompt: "如 $DATETIME(yymmdd)-$FILENAME，$SUFFIX 为扩展名",
                          isTarget: false, which: .replacement) {
                        focusedField = .target
                    }
                }
            }

            if let parseMessage, !target.isEmpty {
                Label(parseMessage, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.secondary)
            }

            List(changes, id: \.url) { change in
                HStack(spacing: 6) {
                    Text(change.url.lastPathComponent)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "arrow.right")
                        .foregroundStyle(.secondary)
                    Text(change.newName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    if let problem = change.problem {
                        Text(problem)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .frame(height: 200)
            .overlay {
                if changes.isEmpty {
                    Text(target.isEmpty
                         ? "输入要查找的文字"
                         : isPreviewing ? "正在计算预览…" : "所选文件名中没有要替换的文字")
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
                if !changes.isEmpty {
                    let skipped = changes.count - ready
                    Text("将重命名 \(ready) 个文件" + (skipped == 0 ? "" : "，\(skipped) 个跳过"))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("重命名") { apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(ready == 0 || isApplying)
            }
        }
        .padding(20)
        .frame(width: 540)
        .task(id: PreviewKey(target: target, replacement: replacement)) { await updatePreview() }
    }

    // MARK: - 预览与改名

    /// 防抖 150ms 后在后台算预览（正则编译一次 + 每个文件 stat）
    private func updatePreview() async {
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled else { return }
        isPreviewing = true
        let target = target, replacement = replacement, now = now, urls = urls
        let result = await Task.detached(priority: .userInitiated) {
            () -> (changes: [TextReplace.Change], message: String?) in
            switch TextReplace.parse(target: target, replacement: replacement) {
            case .failure(.incomplete):
                return ([], nil)
            case .failure(let error):
                return ([], error.message)
            case .success(let op):
                return (op.rename(urls, now: now, write: false), nil)
            }
        }.value
        guard !Task.isCancelled else { return }
        changes = result.changes
        parseMessage = result.message
        isPreviewing = false
    }

    /// 带高亮的输入框，套一层圆角描边看起来像普通文本框；回车执行改名，Tab 切到另一个框
    private func field(_ text: Binding<String>, prompt: String, isTarget: Bool, which: FocusField,
                       onTab: @escaping () -> Void) -> some View {
        let focusBinding = Binding(
            get: { focusedField == which },
            set: { isFocused in
                if isFocused { focusedField = which }
                else if focusedField == which { focusedField = nil }
            }
        )
        return HighlightedField(
            text: text,
            prompt: prompt,
            isFocused: focusBinding,
            tokens: { CommandSyntax.fieldTokens($0, isTarget: isTarget) },
            onSubmit: apply,
            onTab: onTab,
            onCancel: { dismiss() }
        )
        .padding(.vertical, 3)
        .padding(.horizontal, 2)
        .background(.background, in: .rect(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(focusedField == which ? Color.accentColor : Color.secondary.opacity(0.35))
        )
    }

    /// 校验表达式与预览结果后在后台执行改名，完成后把新 URL 回调给列表；执行期间禁用按钮
    private func apply() {
        guard !isApplying, changes.contains(where: { $0.problem == nil }) else {
            NSSound.beep()
            return
        }
        let target = target, replacement = replacement, now = now, urls = urls
        guard case .success(let op) = TextReplace.parse(target: target, replacement: replacement) else {
            NSSound.beep()
            return
        }
        isApplying = true
        Task {
            // 改名（含重名校验与 moveItem）同样放后台，避免大文件数时卡住主线程
            let renamed = await Task.detached(priority: .userInitiated) { op.rename(urls, now: now, write: true) }.value
            isApplying = false
            // 预览后才出现的重名 / 改名失败：已跳过，提示一声
            if renamed.contains(where: { $0.problem != nil }) { NSSound.beep() }
            dismiss()
            let succeeded = renamed.filter { $0.problem == nil }
                .map { $0.url.deletingLastPathComponent().appendingPathComponent($0.newName) }
            onDone(succeeded)
        }
    }
}
