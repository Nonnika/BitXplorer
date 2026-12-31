import AppKit
import SwiftUI

/// 底部路径栏（原生 AppKit NSPathControl + 行内路径编辑）
struct BreadcrumbBar: View {
    @Binding var currentURL: URL
    /// 是否处于行内路径编辑态（由 ⌘⇧G 或双击面包屑进入）
    @Binding var isEditingPath: Bool
    /// 解析出目标路径后回调，由上层切换当前目录
    let onNavigate: (URL) -> Void

    @State private var editPath = ""
    /// 输入解析失败时显示「路径不存在」
    @State private var isPathNotFound = false
    /// 编辑态下让输入框自动抢到焦点
    @FocusState private var isFocused: Bool

    var body: some View {
        Group {
            if isEditingPath {
                editBar
            } else {
                pathBar
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .onChange(of: currentURL) {
            if isEditingPath {
                cancelEdit()
            }
        }
    }

    // MARK: - 浏览态（原生 NSPathControl）

    private var pathBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 0) {
                NativePathControl(
                    url: currentURL,
                    onNavigate: { url in
                        if url.standardizedFileURL.path != currentURL.standardizedFileURL.path {
                            onNavigate(url)
                        }
                    },
                    onStartEdit: {
                        isEditingPath = true
                    }
                )
                .layoutPriority(1)

                Color.clear
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .frame(height: 20)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        isEditingPath = true
                    }
            }

            Button {
                isEditingPath = true
            } label: {
                Image(systemName: "square.and.pencil")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .help("前往路径 (⌘⇧G)")
            .layoutPriority(2)
        }
    }

    // MARK: - 编辑态（行内路径输入）

    private var editBar: some View {
        HStack(spacing: 6) {
            TextField("输入路径（支持 ~ 和相对路径）", text: $editPath)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .focused($isFocused)
                .onSubmit { commitEdit() }
                .onExitCommand { cancelEdit() }
                .onChange(of: editPath) {
                    if isPathNotFound {
                        isPathNotFound = false
                    }
                }
                .task {
                    editPath = currentURL.path
                    isPathNotFound = false
                    isFocused = true
                    try? await Task.sleep(for: .milliseconds(50))
                    guard !Task.isCancelled, isFocused else { return }
                    NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                }

            if isPathNotFound {
                Text("路径不存在")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Button {
                cancelEdit()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .help("取消 (Esc)")
        }
        .onExitCommand { cancelEdit() }
    }

    /// 提交输入的路径：为空直接退出编辑，解析失败原地提示并响铃
    private func commitEdit() {
        let raw = editPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            cancelEdit()
            return
        }

        guard let resolvedURL = FileSystemService.resolve(raw, relativeTo: currentURL) else {
            isPathNotFound = true
            NSSound.beep()
            return
        }
        // 文件夹进入；文件进入其所在目录并选中
        onNavigate(resolvedURL)
        cancelEdit()
    }

    /// 退出编辑态并清掉输入与错误提示
    private func cancelEdit() {
        isEditingPath = false
        isFocused = false
        isPathNotFound = false
        editPath = ""
    }
}

// MARK: - 原生 AppKit NSPathControl 封装

/// 包一层 NSPathControl：单击某一节跳转该目录，双击空白或当前目录进入行内编辑
private struct NativePathControl: NSViewRepresentable {
    let url: URL
    let onNavigate: (URL) -> Void
    let onStartEdit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(currentURL: url, onNavigate: onNavigate, onStartEdit: onStartEdit)
    }

    func makeNSView(context: Context) -> NSPathControl {
        let control = NSPathControl()
        control.pathStyle = .standard
        control.isEditable = false
        control.controlSize = .small
        control.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        control.backgroundColor = .clear
        control.focusRingType = .none
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        control.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        control.url = url
        control.target = context.coordinator
        control.action = #selector(Coordinator.pathItemClicked(_:))
        control.doubleAction = #selector(Coordinator.pathDoubleClicked(_:))
        return control
    }

    func updateNSView(_ nsView: NSPathControl, context: Context) {
        context.coordinator.currentURL = url
        context.coordinator.onNavigate = onNavigate
        context.coordinator.onStartEdit = onStartEdit

        if nsView.url?.standardizedFileURL.path != url.standardizedFileURL.path {
            nsView.url = url
            nsView.invalidateIntrinsicContentSize()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPathControl, context: Context) -> CGSize? {
        let intrinsic = nsView.intrinsicContentSize
        let height = intrinsic.height > 0 ? intrinsic.height : 20
        guard let proposedWidth = proposal.width, proposedWidth.isFinite else {
            return intrinsic.width > 0 ? CGSize(width: intrinsic.width, height: height) : nil
        }
        let width = intrinsic.width > 0 ? min(intrinsic.width, proposedWidth) : proposedWidth
        return CGSize(width: max(0, width), height: height)
    }

    /// 承接 NSPathControl 的点击与双击动作
    @MainActor
    final class Coordinator: NSObject {
        var currentURL: URL
        var onNavigate: (URL) -> Void
        var onStartEdit: () -> Void

        init(
            currentURL: URL,
            onNavigate: @escaping (URL) -> Void,
            onStartEdit: @escaping () -> Void
        ) {
            self.currentURL = currentURL
            self.onNavigate = onNavigate
            self.onStartEdit = onStartEdit
        }

        /// 点到别的层级才跳转，点当前目录无动作
        @objc func pathItemClicked(_ sender: NSPathControl) {
            guard let clickedURL = sender.clickedPathItem?.url else { return }
            if clickedURL.standardizedFileURL.path != currentURL.standardizedFileURL.path {
                onNavigate(clickedURL)
            }
        }

        /// 双击空白或当前目录进入编辑态（双击其它层级由 `pathItemClicked` 跳转）
        @objc func pathDoubleClicked(_ sender: NSPathControl) {
            guard let clickedURL = sender.clickedPathItem?.url else {
                onStartEdit()
                return
            }
            if clickedURL.standardizedFileURL.path == currentURL.standardizedFileURL.path {
                onStartEdit()
            }
        }
    }
}
