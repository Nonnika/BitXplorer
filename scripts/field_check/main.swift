// HighlightedField 输入法（IME）与语法高亮自检：见 run.sh
import AppKit
import Foundation

/// 断言失败时打印原因并以非零码退出
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok {
        print("FAIL line \(line): \(what)")
        exit(1)
    }
}

/// 两个颜色在 sRGB 空间下逐通道近似相等（容差 0.01）
func colorsEqual(_ a: NSColor?, _ b: NSColor) -> Bool {
    guard let a = a?.usingColorSpace(.sRGB), let b = b.usingColorSpace(.sRGB) else { return false }
    return abs(a.redComponent - b.redComponent) < 0.01
        && abs(a.greenComponent - b.greenComponent) < 0.01
        && abs(a.blueComponent - b.blueComponent) < 0.01
        && abs(a.alphaComponent - b.alphaComponent) < 0.01
}

/// 组装一套输入视图 + 协调器夹具，并暴露绑定文本读取与各回调的调用计数
@MainActor
func makeHarness(dark: Bool = false) -> (
    tv: SingleLineTextView,
    coordinator: HighlightedField.Coordinator,
    getText: () -> String,
    counters: (submit: () -> Int, tab: () -> Int, arrows: () -> [Int], cancel: () -> Int)
) {
    var boundText = ""
    var submitCount = 0
    var tabCount = 0
    var arrowLog: [Int] = []
    var cancelCount = 0

    let font = NSFont.preferredFont(forTextStyle: .title3)
    let coordinator = HighlightedField.Coordinator(
        getText: { boundText },
        setText: { boundText = $0 },
        setFocused: { _ in },
        tokens: { CommandSyntax.tokens($0) },
        onSubmit: { submitCount += 1 },
        onTab: { tabCount += 1 },
        onArrow: { delta in
            arrowLog.append(delta)
            return true
        },
        onCancel: { cancelCount += 1 },
        font: font
    )
    coordinator.isDark = dark

    let tv = SingleLineTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 32))
    tv.isRichText = false
    tv.font = font
    tv.delegate = coordinator
    tv.onCompositionEnd = { [weak coordinator, weak tv] in
        guard let coordinator, let tv else { return }
        coordinator.syncFromTextView(tv)
    }
    coordinator.applyAppearance(to: tv)

    return (
        tv,
        coordinator,
        { boundText },
        ({ submitCount }, { tabCount }, { arrowLog }, { cancelCount })
    )
}

/// 依次跑 8 组 IME / 着色 / 按键拦截断言
@MainActor
func runTests() {
    _ = NSApplication.shared

    // 1. IME 组合态保护：setMarkedText + textDidChange 不应把拼音写回绑定文本，也不应取消 markedRange
    do {
        let h = makeHarness(dark: false)
        h.tv.insertText("/", replacementRange: NSRange(location: NSNotFound, length: 0))
        check(h.getText() == "/", "输入 / 后绑定文本应为 /")

        h.tv.setMarkedText("ni",
                           selectedRange: NSRange(location: 2, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        check(h.tv.hasMarkedText(), "setMarkedText 后应处于组合态")
        NotificationCenter.default.post(name: NSText.didChangeNotification, object: h.tv)
        h.coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: h.tv))
        check(h.tv.hasMarkedText(), "textDidChange 不应打断组合态")
        check(h.getText() == "/", "组合态期间不应把未上屏拼音推给绑定文本")

        // 2. IME 上屏（insertText）：清除组合态、更新绑定文本、正确着色、并恢复 typingAttributes 为基础色
        h.tv.insertText("你好", replacementRange: NSRange(location: NSNotFound, length: 0))
        check(!h.tv.hasMarkedText(), "insertText 上屏后应退出组合态")
        check(h.getText() == "/你好", "上屏后绑定文本应为 /你好，实际为 \(h.getText())")
        let ts = h.tv.textStorage!
        let slashColor = ts.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        let hanColor = ts.attribute(.foregroundColor, at: 1, effectiveRange: nil) as? NSColor
        check(colorsEqual(slashColor, HighlightedField.color(.separator, dark: false)), "/ 应着分隔符色")
        check(colorsEqual(hanColor, HighlightedField.baseColor(dark: false)), "中文正文应着基础前景色")
        let typingColor = h.tv.typingAttributes[.foregroundColor] as? NSColor
        check(colorsEqual(typingColor, HighlightedField.baseColor(dark: false)),
              "上屏后 typingAttributes 应恢复基础色")
    }

    // 3. 实时联想直接 unmarkText() 上屏（不走 insertText）
    do {
        let h = makeHarness(dark: false)
        h.tv.insertText("/", replacementRange: NSRange(location: NSNotFound, length: 0))
        h.tv.setMarkedText("测试",
                           selectedRange: NSRange(location: 2, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        check(h.getText() == "/", "unmarkText 前绑定文本仍为 /")
        h.tv.unmarkText()
        check(!h.tv.hasMarkedText(), "unmarkText 后应退出组合态")
        check(h.getText() == "/测试", "独立 unmarkText 上屏后应同步绑定文本，实际为 \(h.getText())")
    }

    // 4. 取消 IME 组合态（清空 markedText 后 unmarkText）
    do {
        let h = makeHarness(dark: false)
        h.tv.insertText("/", replacementRange: NSRange(location: NSNotFound, length: 0))
        h.tv.setMarkedText("abc",
                           selectedRange: NSRange(location: 3, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        h.tv.setMarkedText("",
                           selectedRange: NSRange(location: 0, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        h.tv.unmarkText()
        check(!h.tv.hasMarkedText(), "取消组合后不应有 markedText")
        check(h.getText() == "/", "取消组合后绑定文本应保持为 /，实际为 \(h.getText())")
    }

    // 5. Emoji（UTF-16 代理对）+ 中文混合着色偏移准确
    do {
        let h = makeHarness(dark: false)
        let sample = "/📁中文*/g"
        h.tv.insertText(sample, replacementRange: NSRange(location: NSNotFound, length: 0))
        check(h.getText() == sample, "UTF-16 混合文本应完整保留")
        let ts = h.tv.textStorage!
        // UTF-16 索引：0='/', 1..2='📁', 3='中', 4='文', 5='*', 6='/', 7='g'
        check(colorsEqual(ts.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor,
                          HighlightedField.color(.separator, dark: false)),
              "首 / 着色")
        check(colorsEqual(ts.attribute(.foregroundColor, at: 1, effectiveRange: nil) as? NSColor,
                          HighlightedField.baseColor(dark: false)),
              "Emoji 着基础色")
        check(colorsEqual(ts.attribute(.foregroundColor, at: 5, effectiveRange: nil) as? NSColor,
                          HighlightedField.color(.wildcard, dark: false)),
              "* 着通配符色")
        check(colorsEqual(ts.attribute(.foregroundColor, at: 6, effectiveRange: nil) as? NSColor,
                          HighlightedField.color(.separator, dark: false)),
              "第二 / 着分隔符色")
        check(colorsEqual(ts.attribute(.foregroundColor, at: 7, effectiveRange: nil) as? NSColor,
                          HighlightedField.color(.keyword, dark: false)),
              "g 着关键字色")
    }

    // 6. 换行与制表符剥离（单行约束）
    do {
        let h = makeHarness(dark: false)
        h.tv.insertText("a\nb\rc\td", replacementRange: NSRange(location: NSNotFound, length: 0))
        check(h.getText() == "abcd", "应剥离换行与制表符，实际为 \(h.getText())")
    }

    // 7. doCommand(by:) 选择器：回车 / Tab / Shift-Tab / 上下箭头 / Esc
    do {
        let h = makeHarness(dark: false)
        check(h.coordinator.textView(h.tv, doCommandBy: #selector(NSResponder.insertNewline(_:))),
              "insertNewline 应被拦截")
        check(h.counters.submit() == 1 && h.tv.string.isEmpty, "回车应调用 onSubmit 且不插入换行")
        check(h.coordinator.textView(h.tv, doCommandBy: #selector(NSResponder.insertTab(_:))),
              "insertTab 应被拦截")
        check(h.coordinator.textView(h.tv, doCommandBy: #selector(NSResponder.insertBacktab(_:))),
              "insertBacktab 应被拦截")
        check(h.counters.tab() == 2 && h.tv.string.isEmpty, "Tab / Shift-Tab 应调用 onTab 且不插入制表符")
        check(h.coordinator.textView(h.tv, doCommandBy: #selector(NSResponder.moveUp(_:))),
              "moveUp 应被拦截")
        check(h.coordinator.textView(h.tv, doCommandBy: #selector(NSResponder.moveDown(_:))),
              "moveDown 应被拦截")
        check(h.counters.arrows() == [-1, 1], "上下箭头应依次传递 -1 和 1")
        check(h.coordinator.textView(h.tv, doCommandBy: #selector(NSResponder.cancelOperation(_:))),
              "cancelOperation 应被拦截")
        check(h.counters.cancel() == 1, "Esc 应调用 onCancel")
    }

    // 8. 暗色模式下 typingAttributes 与 markedTextAttributes 均保持高亮度可见
    do {
        let h = makeHarness(dark: true)
        let typing = (h.tv.typingAttributes[.foregroundColor] as? NSColor)?.usingColorSpace(.sRGB)
        let marked = (h.tv.markedTextAttributes?[.foregroundColor] as? NSColor)?.usingColorSpace(.sRGB)
        check((typing?.redComponent ?? 0) > 0.8, "暗色模式 typingAttributes 前景色应足够明亮")
        check((marked?.redComponent ?? 0) > 0.8, "暗色模式 markedTextAttributes 前景色应足够明亮")
    }

    print("field_check OK")
}

MainActor.assumeIsolated {
    runTests()
}
