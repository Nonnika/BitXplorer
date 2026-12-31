import AppKit
import SwiftUI

/// 带语法高亮的单行输入框（命令面板与「神奇重命名」共用）。
/// 使用原生 AppKit NSTextView，避免 SwiftUI TextEditor 在中文输入法组合态下重建富文本导致闪烁/丢字，
/// 并由 NSTextInputContext 优先处理候选框期间的回车、Tab、方向键与 Esc。
struct HighlightedField: NSViewRepresentable {
    @Binding var text: String
    /// 空输入时的占位提示
    let prompt: String
    /// 正文与着色共用字体，默认跟随系统正文字号
    var font: NSFont = .preferredFont(forTextStyle: .body)
    /// 焦点状态由外部驱动，输入框只在拿到/失去第一响应者时回写
    @Binding var isFocused: Bool
    /// 把纯文本切成着色片段
    let tokens: (String) -> [CommandSyntax.Token]
    /// 回车提交（输入法组合态下的回车由系统吃掉，不会走到这里）
    let onSubmit: () -> Void
    /// 有值时 Tab / Shift-Tab 切焦点而不插入制表符
    var onTab: (() -> Void)? = nil
    /// 有值时 ↑(-1) / ↓(+1) 返回 true 表示已消费（列表上下选），false 走默认光标移动
    var onArrow: ((Int) -> Bool)? = nil
    /// 有值时按 Esc（非输入法组合态）调用
    var onCancel: (() -> Void)? = nil

    // MARK: - NSViewRepresentable

    func makeCoordinator() -> Coordinator {
        Coordinator(
            getText: { text },
            setText: { text = $0 },
            setFocused: { isFocused = $0 },
            tokens: tokens,
            onSubmit: onSubmit,
            onTab: onTab,
            onArrow: onArrow,
            onCancel: onCancel,
            font: font
        )
    }

    func makeNSView(context: Context) -> SingleLineScrollView {
        let scroll = SingleLineScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true

        let tv = SingleLineTextView()
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.drawsBackground = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.isGrammarCheckingEnabled = false

        tv.isVerticallyResizable = false
        tv.isHorizontallyResizable = true
        tv.autoresizingMask = [.height]
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.heightTracksTextView = false
        tv.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        tv.textContainer?.maximumNumberOfLines = 1
        tv.textContainer?.lineFragmentPadding = 2
        tv.textContainerInset = NSSize(width: 0, height: 2)

        tv.font = font
        tv.placeholder = prompt
        tv.wantsFocus = isFocused
        tv.delegate = context.coordinator
        tv.onFocusChange = { [weak coordinator = context.coordinator] focused in
            coordinator?.setFocused(focused)
        }
        tv.onCompositionEnd = { [weak coordinator = context.coordinator, weak tv] in
            guard let coordinator, let tv else { return }
            coordinator.syncFromTextView(tv)
        }

        scroll.documentView = tv

        let dark = context.environment.colorScheme == .dark
        context.coordinator.isDark = dark
        context.coordinator.applyAppearance(to: tv)
        if !text.isEmpty {
            tv.string = text
            let len = (text as NSString).length
            tv.setSelectedRange(NSRange(location: len, length: 0))
            context.coordinator.applyStyling(to: tv, force: true)
        }
        return scroll
    }

    func updateNSView(_ scroll: SingleLineScrollView, context: Context) {
        guard let tv = scroll.documentView as? SingleLineTextView else { return }
        let c = context.coordinator
        c.getText = { text }
        c.setText = { text = $0 }
        c.setFocused = { isFocused = $0 }
        c.tokens = tokens
        c.onSubmit = onSubmit
        c.onTab = onTab
        c.onArrow = onArrow
        c.onCancel = onCancel

        if tv.placeholder != prompt {
            tv.placeholder = prompt
            tv.needsDisplay = true
        }

        let dark = context.environment.colorScheme == .dark
        let appearanceChanged = dark != c.isDark
        let fontChanged = tv.font != font
        if appearanceChanged || fontChanged {
            c.isDark = dark
            c.font = font
            tv.font = font
            c.applyAppearance(to: tv)
            if !tv.hasMarkedText() {
                c.applyStyling(to: tv, force: true)
            }
        }

        // 外部改了 text（如面板预填）且不在输入法组合态时同步进来
        if !tv.hasMarkedText(), tv.string != text {
            tv.string = text
            let len = (text as NSString).length
            tv.setSelectedRange(NSRange(location: len, length: 0))
            c.applyStyling(to: tv, force: true)
            tv.needsDisplay = true
        }

        tv.wantsFocus = isFocused
        if isFocused, tv.window?.firstResponder !== tv {
            tv.requestFocus()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SingleLineScrollView, context: Context) -> CGSize? {
        let width = (proposal.width?.isFinite == true ? proposal.width! : 200)
        return CGSize(width: width, height: Self.fieldHeight(for: font))
    }

    // MARK: - 配色与尺寸

    /// 按字体（含中文回退字体）的行高算出输入框高度，再加 4pt 上下留白
    private static func fieldHeight(for font: NSFont) -> CGFloat {
        let lm = NSLayoutManager()
        let cjk = CTFontCreateForString(font, "中文" as CFString, CFRange(location: 0, length: 2)) as NSFont
        return ceil(max(lm.defaultLineHeight(for: font), lm.defaultLineHeight(for: cjk))) + 4
    }

    /// 正文基础色：亮色近黑、暗色近白（不用系统标签色，避免被背景色二次处理）
    static func baseColor(dark: Bool) -> NSColor {
        let w: CGFloat = dark ? 0.94 : 0.10
        return NSColor(srgbRed: w, green: w, blue: w, alpha: 1)
    }

    /// 两套配色：亮色用深而饱和的色，在浅色底上够对比；暗色用提亮的浅色，避免系统色在深底上发闷
    static func color(_ kind: CommandSyntax.Kind, dark: Bool) -> NSColor {
        let (light, night): ((CGFloat, CGFloat, CGFloat), (CGFloat, CGFloat, CGFloat)) = switch kind {
        case .keyword: ((0.55, 0.16, 0.72), (0.84, 0.62, 1.00))
        case .separator: ((0.45, 0.45, 0.48), (0.62, 0.62, 0.66))
        case .variable: ((0.76, 0.36, 0.00), (1.00, 0.70, 0.36))
        case .escape: ((0.00, 0.50, 0.56), (0.40, 0.86, 0.86))
        case .wildcard: ((0.08, 0.36, 0.86), (0.46, 0.70, 1.00))
        case .argument: ((0.13, 0.50, 0.16), (0.58, 0.88, 0.50))
        case .error: ((0.82, 0.10, 0.12), (1.00, 0.45, 0.45))
        }
        let (r, g, b) = dark ? night : light
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }

    // MARK: - Coordinator

    /// 桥接 SwiftUI 状态与 NSTextView：持有回调、按 token 着色，并接管输入法组合态下的按键
    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var getText: () -> String
        var setText: (String) -> Void
        var setFocused: (Bool) -> Void
        var tokens: (String) -> [CommandSyntax.Token]
        var onSubmit: () -> Void
        var onTab: (() -> Void)?
        var onArrow: ((Int) -> Bool)?
        var onCancel: (() -> Void)?
        var font: NSFont
        var isDark = false
        /// 上一次着色的纯文本，相同则跳过重复着色
        private var styled: String?

        init(
            getText: @escaping () -> String,
            setText: @escaping (String) -> Void,
            setFocused: @escaping (Bool) -> Void,
            tokens: @escaping (String) -> [CommandSyntax.Token],
            onSubmit: @escaping () -> Void,
            onTab: (() -> Void)?,
            onArrow: ((Int) -> Bool)?,
            onCancel: (() -> Void)?,
            font: NSFont
        ) {
            self.getText = getText
            self.setText = setText
            self.setFocused = setFocused
            self.tokens = tokens
            self.onSubmit = onSubmit
            self.onTab = onTab
            self.onArrow = onArrow
            self.onCancel = onCancel
            self.font = font
        }

        /// 应用正文色、插入点色、占位符色与输入法组合态样式（组合态带下划线）
        func applyAppearance(to textView: SingleLineTextView) {
            let base = HighlightedField.baseColor(dark: isDark)
            textView.textColor = base
            textView.insertionPointColor = base
            textView.placeholderColor = base.withAlphaComponent(0.38)
            textView.typingAttributes = [.font: font, .foregroundColor: base]
            textView.markedTextAttributes = [
                .foregroundColor: base,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .underlineColor: base.withAlphaComponent(0.6)
            ]
            textView.needsDisplay = true
        }

        /// 输入法组合态期间不同步，避免打断候选；组合结束时由 `onCompositionEnd` 再调一次
        func syncFromTextView(_ textView: SingleLineTextView, forceStyle: Bool = false) {
            guard !textView.hasMarkedText() else { return }
            var force = forceStyle
            if textView.string.contains(where: { $0.isNewline || $0 == "\t" }) {
                let clean = SingleLineTextView.stripSingleLine(textView.string)
                textView.string = clean
                textView.setSelectedRange(NSRange(location: (clean as NSString).length, length: 0))
                force = true
            }
            let plain = textView.string
            if getText() != plain {
                setText(plain)
            }
            applyStyling(to: textView, force: force)
            if plain.isEmpty {
                textView.needsDisplay = true
            }
        }

        /// 按 token 给 textStorage 上色；token 下标是字符偏移，这里换算成 UTF-16 位置再写属性
        func applyStyling(to textView: SingleLineTextView, force: Bool = false) {
            guard !textView.hasMarkedText() else { return }
            let plain = textView.string
            guard force || plain != styled else { return }
            styled = plain
            let base = HighlightedField.baseColor(dark: isDark)
            if let ts = textView.textStorage {
                var utf16Offsets: [Int] = []
                utf16Offsets.reserveCapacity(plain.count + 1)
                var offset = 0
                for ch in plain {
                    utf16Offsets.append(offset)
                    offset += ch.utf16.count
                }
                utf16Offsets.append(offset)

                let parsed = tokens(plain)
                ts.beginEditing()
                if ts.length > 0 {
                    ts.addAttribute(.foregroundColor, value: base, range: NSRange(location: 0, length: ts.length))
                    ts.addAttribute(.font, value: font, range: NSRange(location: 0, length: ts.length))
                }
                for token in parsed {
                    let lo = max(0, min(token.range.lowerBound, utf16Offsets.count - 1))
                    let hi = max(lo, min(token.range.upperBound, utf16Offsets.count - 1))
                    let loc = utf16Offsets[lo]
                    let len = utf16Offsets[hi] - loc
                    if len > 0, loc + len <= ts.length {
                        ts.addAttribute(
                            .foregroundColor,
                            value: HighlightedField.color(token.kind, dark: isDark),
                            range: NSRange(location: loc, length: len)
                        )
                    }
                }
                ts.endEditing()
            }
            textView.typingAttributes = [.font: font, .foregroundColor: base]
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? SingleLineTextView else { return }
            syncFromTextView(tv)
        }

        /// 接管导航键：回车提交、Tab 切焦点、上下键列表选行、Esc 取消；其余交回系统
        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)),
                 #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                onSubmit()
                return true
            case #selector(NSResponder.insertTab(_:)),
                 #selector(NSResponder.insertBacktab(_:)):
                onTab?()
                return true
            case #selector(NSResponder.moveUp(_:)):
                return onArrow?(-1) ?? false
            case #selector(NSResponder.moveDown(_:)):
                return onArrow?(1) ?? false
            case #selector(NSResponder.cancelOperation(_:)):
                if let onCancel {
                    onCancel()
                    return true
                }
                return false
            default:
                return false
            }
        }
    }
}

/// 单行输入框的滚动容器：宽度跟随内容增长，高度锁在可见区
@MainActor
final class SingleLineScrollView: NSScrollView {
    override func layout() {
        super.layout()
        guard let tv = documentView as? NSTextView else { return }
        let content = contentSize
        tv.minSize = content
        var frame = tv.frame
        let targetW = max(frame.width, content.width)
        if frame.width != targetW || frame.height != content.height {
            frame.size = NSSize(width: targetW, height: content.height)
            tv.frame = frame
        }
    }
}

/// 单行 NSTextView：过滤换行与制表符、绘制占位符，并在焦点变化时回调 SwiftUI
@MainActor
final class SingleLineTextView: NSTextView {
    var placeholder = ""
    var placeholderColor: NSColor = .tertiaryLabelColor
    /// 由 SwiftUI 侧的 `isFocused` 驱动，窗口出现时据此抢焦点
    var wantsFocus = false
    var onFocusChange: ((Bool) -> Void)?
    /// 输入法组合结束时回调，让协调器补一次同步与着色
    var onCompositionEnd: (() -> Void)?
    /// `insertText` 期间不再由 `unmarkText` 触发 `onCompositionEnd`，避免重复同步
    private var isInsertingText = false

    /// 去掉换行与制表符（粘贴或输入法可能整段送进来）
    static func stripSingleLine(_ s: String) -> String {
        String(s.filter { !$0.isNewline && $0 != "\t" })
    }

    // MARK: - 输入法兼容

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let wasEmpty = self.string.isEmpty
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        if wasEmpty != self.string.isEmpty {
            needsDisplay = true
        }
    }

    override func unmarkText() {
        let wasMarked = hasMarkedText()
        super.unmarkText()
        if wasMarked {
            needsDisplay = true
            if !isInsertingText {
                onCompositionEnd?()
            }
        }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        isInsertingText = true
        defer { isInsertingText = false }
        let raw = (string as? String) ?? (string as? NSAttributedString)?.string
        if let raw, raw.contains(where: { $0.isNewline || $0 == "\t" }) {
            super.insertText(Self.stripSingleLine(raw), replacementRange: replacementRange)
        } else {
            super.insertText(string, replacementRange: replacementRange)
        }
        if !hasMarkedText() {
            onCompositionEnd?()
        }
    }

    override func paste(_ sender: Any?) {
        guard let raw = NSPasteboard.general.string(forType: .string) else { return }
        insertText(Self.stripSingleLine(raw), replacementRange: selectedRange())
    }

    // MARK: - 占位符

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let pad = textContainer?.lineFragmentPadding ?? 0
        let origin = textContainerOrigin
        let rect = NSRect(
            x: origin.x + pad,
            y: origin.y,
            width: max(0, bounds.width - origin.x - pad * 2),
            height: max(0, bounds.height - origin.y * 2)
        )
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.preferredFont(forTextStyle: .body),
            .foregroundColor: placeholderColor,
            .paragraphStyle: style
        ]
        (placeholder as NSString).draw(in: rect, withAttributes: attrs)
    }

    // MARK: - 焦点

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil && wantsFocus {
            requestFocus()
        }
    }

    /// 延后到下一轮 runloop 抢焦点：SwiftUI 装配视图时窗口还没就绪
    func requestFocus() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.wantsFocus, let w = self.window, w.firstResponder !== self else { return }
            w.makeFirstResponder(self)
        }
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        DispatchQueue.main.async { [weak self] in self?.onFocusChange?(true) }
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        DispatchQueue.main.async { [weak self] in self?.onFocusChange?(false) }
        return true
    }
}
