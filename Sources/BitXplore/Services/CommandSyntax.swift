import Foundation

/// 命令面板的语法高亮：把输入切成带类别的片段（按字符偏移）。
/// 规则跟随路径前往（`>> 路径`）、FileSearch（`/名称/范围/类型`）与 TextReplace（`%s/路径/目标/替换`）的解析，只管着色；改语法时两边一起改
enum CommandSyntax {
    /// token 的着色类别，由 `HighlightedField` 映射成具体颜色
    enum Kind: Hashable, Sendable { case keyword, separator, variable, escape, wildcard, argument, error }
    /// 一个 token：`range` 为字符（非字节）偏移，只覆盖输入的原字符
    struct Token: Hashable, Sendable {
        let range: Range<Int>
        let kind: Kind
    }

    /// 把整条面板命令切成 token
    static func tokens(_ text: String) -> [Token] {
        var highlighter = Highlighter(chars: Array(text))
        highlighter.command(0, highlighter.chars.count)
        return highlighter.tokens
    }

    /// 「神奇重命名」的查找 / 替换框：只有一段文字，`/` 是普通字符，变量与转义同 `%s`；`*` 只在查找框里是通配
    static func fieldTokens(_ text: String, isTarget: Bool) -> [Token] {
        var highlighter = Highlighter(chars: Array(text))
        highlighter.replace(0, highlighter.chars.count, splitsOnSlash: false, wildcardField: isTarget ? 0 : -1)
        return highlighter.tokens
    }
}

// MARK: - 高亮器（按字符偏移切 token）

private struct Highlighter {
    typealias Kind = CommandSyntax.Kind
    /// `%s` 或「神奇重命名」字段角色，用于校验变量的合法位置
    enum ReplaceField { case path, target, replacement }
    let chars: [Character]
    var tokens: [CommandSyntax.Token] = []

    /// 记一个 token；空区间不记
    mutating func add(_ start: Int, _ end: Int, _ kind: Kind) {
        if start < end { tokens.append(.init(range: start..<end, kind: kind)) }
    }

    /// 一条面板命令：`%s/` 替换、`>>` 前往路径、`/` 搜索，其余按路径只标 `\x` 转义
    mutating func command(_ start: Int, _ end: Int) {
        var i = start
        while i < end, chars[i].isWhitespace { i += 1 }
        let text = String(chars[i..<end])
        if text.hasPrefix("%s/") {
            add(i, i + 2, .keyword)
            replace(i + 2, end)
        } else if text.hasPrefix(">>") {
            add(i, i + 2, .keyword)
            pathEscapes(i + 2, end)
        } else if text.hasPrefix("/") {
            search(i, end)
        } else {
            pathEscapes(i, end)
        }
    }

    /// 只有 `\x` 算转义，其余不着色
    private mutating func pathEscapes(_ start: Int, _ end: Int) {
        var i = start
        while i < end {
            if chars[i] == "\\", i + 1 < end {
                add(i, i + 2, .escape)
                i += 1
            }
            i += 1
        }
    }

    /// FileSearch 先按 `/` 切段再处理转义，所以 `\/` 不算转义
    mutating func search(_ start: Int, _ end: Int) {
        add(start, start + 1, .separator)
        var i = start + 1
        let nameEnd = chars[i..<end].firstIndex(of: "/") ?? end
        let name = String(chars[i..<nameEnd])
        if name.hasPrefix("$REGX(") {
            // 整段正则：结尾的 ) 之前都是表达式；形状或正则不合法时整段标红
            let shapeValid = name.hasSuffix(")") && name.count > 6
            let pattern = shapeValid ? String(name.dropFirst(6).dropLast()) : ""
            let regexValid = shapeValid
                && (try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)) != nil
            if regexValid {
                let close = nameEnd - 1
                add(i, i + 6, .variable)
                group(i + 5, close) { _ in .argument }
                add(close, nameEnd, .variable)
            } else {
                add(i, nameEnd, .error)
            }
            i = nameEnd
        }
        while i < end, chars[i] != "/" {
            if chars[i] == "\\", i + 1 < end, chars[i + 1] != "/" {
                add(i, i + 2, .escape)
                i += 2
                continue
            }
            if chars[i] == "*" { add(i, i + 1, .wildcard) }
            i += 1
        }
        var hasSeenScope = false, hasSeenKind = false
        while i < end {
            add(i, i + 1, .separator)
            i += 1
            let s = i
            while i < end, chars[i] != "/" { i += 1 }
            let option = String(chars[s..<i]).trimmingCharacters(in: .whitespaces).lowercased()
            guard !option.isEmpty else { continue }
            let isValid: Bool
            if option == "g" {
                isValid = !hasSeenScope
                if isValid { hasSeenScope = true }
            } else if option == "f" || option == "d" {
                isValid = !hasSeenKind
                if isValid { hasSeenKind = true }
            } else if option.hasPrefix("d:") {
                isValid = !hasSeenScope && (Int(option.dropFirst(2)) ?? 0) >= 1
                if isValid { hasSeenScope = true }
            } else {
                isValid = false
            }
            add(s, i, isValid ? .keyword : .error)
        }
    }

    /// `wildcardField`：数到第几个 `/` 之后的 `*` 是通配。`%s` 从紧跟的 `/` 开始，路径为 1、目标为 2
    mutating func replace(_ start: Int, _ end: Int, splitsOnSlash: Bool = true, wildcardField: Int = 2) {
        var i = start, field = 0
        while i < end {
            let role: ReplaceField
            if splitsOnSlash {
                role = field <= 1 ? .path : (field == 2 ? .target : .replacement)
            } else {
                role = wildcardField == 0 ? .target : .replacement
            }
            switch chars[i] {
            case "/" where splitsOnSlash:
                add(i, i + 1, .separator)
                field += 1
                i += 1
            case "*":
                if field == wildcardField { add(i, i + 1, .wildcard) }
                i += 1
            case "\\":
                if i + 1 < end, "/$*\\".contains(chars[i + 1]) { add(i, i + 2, .escape) }
                i += 2
            case "$":
                i = variable(i, end, field: role)
            default:
                i += 1
            }
        }
    }

    /// `$(命令)`、`$FILENAME`、`$SUFFIX`、`$DATETIME(格式)`、`$REGX(正则)`，返回其后的位置；按字段角色与正则语法标出解析会拒绝的片段
    mutating func variable(_ start: Int, _ end: Int, field: ReplaceField) -> Int {
        var i = start + 1
        if i < end, chars[i] == "(" {
            let close = groupEnd(i, end)
            let after = min(close + 1, end)
            guard field == .path else {
                add(start, after, .error)
                return after
            }
            add(start, i + 1, .variable)
            command(i + 1, close)
            add(close, after, .variable)
            return after
        }
        while i < end, chars[i].isASCII, chars[i].isLetter { i += 1 }
        let name = String(chars[start + 1..<i])
        let known = ["FILENAME", "SUFFIX", "DATETIME", "REGX"]
        guard known.contains(name) else {
            if i == end, known.contains(where: { $0.hasPrefix(name) }) {
                add(start, i, .variable)
            } else {
                add(start, max(i, start + 1), .error)
            }
            return i
        }
        switch name {
        case "FILENAME", "SUFFIX":
            add(start, i, field == .path ? .error : .variable)
            return i
        case "REGX":
            if i < end, chars[i] == "(" {
                let close = groupEnd(i, end)
                let after = min(close + 1, end)
                let pattern = String(chars[(i + 1)..<close])
                let regexValid = close == end || (try? NSRegularExpression(pattern: pattern)) != nil
                guard field == .target, regexValid else {
                    add(start, after, .error)
                    return after
                }
                add(start, i, .variable)
                add(i, i + 1, .variable)
                group(i, close) { _ in .argument }
                add(close, after, .variable)
                return after
            }
            // 变量名后直接结束是「还没输完」，不算错误；后面还有字符则解析会报 $REGX 需写成 $REGX(…)
            add(start, i, i == end ? .variable : .error)
            return i
        default:
            add(start, i, .variable)
            guard i < end, chars[i] == "(" else { return i }
            let close = groupEnd(i, end)
            let after = min(close + 1, end)
            add(i, i + 1, .variable)
            group(i, close) { "ymdYMD".contains($0) ? .keyword : .argument }
            add(close, after, .variable)
            return after
        }
    }

    /// 括号内的内容（`open` 为左括号位置，不含）：`\x` 为转义，其余按 `kind` 着色
    mutating func group(_ open: Int, _ close: Int, kind: (Character) -> Kind) {
        var j = open + 1
        while j < close {
            if chars[j] == "\\", j + 1 < close {
                add(j, j + 2, .escape)
                j += 2
                continue
            }
            add(j, j + 1, kind(chars[j]))
            j += 1
        }
    }

    /// 与 `(` 配对的 `)` 的位置（跳过 `\x`），未闭合返回 end
    func groupEnd(_ open: Int, _ end: Int) -> Int {
        var depth = 0, i = open
        while i < end {
            if chars[i] == "\\" {
                i += 2
                continue
            }
            if chars[i] == "(" { depth += 1 }
            if chars[i] == ")" {
                depth -= 1
                if depth == 0 { return i }
            }
            i += 1
        }
        return end
    }
}
