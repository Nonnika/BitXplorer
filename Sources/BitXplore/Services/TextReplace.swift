import Darwin
import Foundation

/// 命令面板的批量改名：`%s/路径/目标/替换`，把文件名中的目标文字替换掉，如 `%s/.\/1.png/$FILENAME/1+$FILENAME` 把 1.png 改为 1+1.png
/// - 字段以 `/` 分隔；`\/` `\$` `\*` `\\` 表示字面字符，其余 `\x` 原样保留
/// - 路径：一个文件路径（相对当前目录），或 `$(命令)` 嵌入另一条面板命令取其结果，如 `$(/*.md/f)`；只改文件，文件夹跳过
/// - 变量：`$FILENAME` 当前处理文件的名字、`$SUFFIX` 其扩展名（1.png 为 png）——这两个只用于目标 / 替换；`$DATETIME(格式)` 今天的日期，
///   格式中 `yy` `mm` `dd` 为 2005 09 01，单个 `y` `m` `d` 为 05 9 1，其余字符原样输出（`\x` 输出字面 x）；省略括号即 `yy-mm-dd`
/// - 目标区分大小写，文件名中所有匹配处都替换：`*` 为通配（任意长度），`$REGX(正则)` 嵌入正则表达式，其余按字面；
///   二者只用于目标，可与文字、变量混用，如 `IMG_$REGX(\d+)`。替换文本按字面插入（不支持 $1 分组引用）
/// - 改名后与已有文件或同批其他文件重名、名称不合法时跳过该文件，不覆盖
struct TextReplace: Hashable, Sendable {
    /// 字段被切成的片段：字面文字、变量、通配与正则
    enum Piece: Hashable, Sendable {
        case text(String), fileName, suffix, dateTime(String), command(String), wildcard, regex(String)
    }

    enum ParseError: Error, Hashable {
        /// 还没输完（字段不足、括号未闭合、变量名打了一半），显示语法提示而非报错
        case incomplete
        case invalid(String)
    }

    struct Change: Hashable, Sendable {
        let url: URL
        let newName: String
        /// 不能改名的原因（重名、名称不合法、改名失败）；nil 为可改 / 已改
        var problem: String?
    }

    let paths: [Piece], target: [Piece], replacement: [Piece]

    /// 已知变量名：输入到一半（`$FILE`）时据此判断「还没输完」而非报错
    private static let variables = ["FILENAME", "SUFFIX", "DATETIME", "REGX"]

    // MARK: - 解析

    /// 解析 `%s/` 之后的部分
    static func parse(_ input: some StringProtocol) -> Result<TextReplace, ParseError> {
        Result { () throws(ParseError) in
            var rest = Substring(input)
            var fields: [[Piece]] = []
            var more = true
            while more {
                let field: [Piece]
                (field, more) = try readField(&rest)
                fields.append(field)
            }
            if fields.count == 4, fields[3].isEmpty { fields.removeLast() }  // 允许结尾多一个 /
            guard fields.count >= 3 else { throw .incomplete }
            guard fields.count == 3 else { throw .invalid("字段过多：文本中的 / 需写作 \\/") }
            let (paths, target, replacement) = (fields[0], fields[1], fields[2])
            guard !paths.isEmpty else { throw .invalid("缺少文件路径") }
            if paths.contains(.fileName) || paths.contains(.suffix) { throw .invalid("$FILENAME、$SUFFIX 只能用于目标与替换文本") }
            if paths.count > 1, paths.contains(where: \.isCommand) { throw .invalid("$(命令) 需独占路径字段") }
            if paths.contains(where: \.isRegex) { throw .invalid("$REGX(…) 只能用于目标文本") }
            return try make(paths: paths, target: target, replacement: replacement)
        }
    }

    /// 右键「神奇重命名」：只有目标与替换两段，`/` 是普通字符，其余写法与 `%s` 相同；文件由调用方给出（见 `rename`）
    static func parse(target: String, replacement: String) -> Result<TextReplace, ParseError> {
        Result { () throws(ParseError) in
            var t = Substring(target), r = Substring(replacement)
            return try make(paths: [], target: readField(&t, splitsOnSlash: false).0,
                            replacement: readField(&r, splitsOnSlash: false).0)
        }
    }

    /// 三段都切好后的最后一道检查：变量、正则能出现在哪个字段，正则能不能编译
    private static func make(paths: [Piece], target: [Piece], replacement: [Piece]) throws(ParseError) -> TextReplace {
        guard !target.isEmpty else { throw .invalid("要替换的文本不能为空") }
        if (target + replacement).contains(where: \.isCommand) { throw .invalid("$(命令) 只能用于路径字段") }
        if replacement.contains(where: \.isRegex) { throw .invalid("$REGX(…) 只能用于目标文本") }
        let op = TextReplace(paths: paths, target: target, replacement: replacement)
        // 正则写错在这里就报出来；变量会被转义，用任意文件名试编译即可
        do { _ = try NSRegularExpression(pattern: op.targetPattern(fileName: "x", now: .now)) } catch {
            throw .invalid("正则表达式有误：\(error.localizedDescription)")
        }
        return op
    }

    /// 读一个字段到未转义、不在括号里的 `/`；返回是否还有下一字段
    private static func readField(
        _ s: inout Substring, splitsOnSlash: Bool = true
    ) throws(ParseError) -> ([Piece], Bool) {
        var pieces: [Piece] = []
        var text = ""
        while let ch = s.popFirst() {
            switch ch {
            case "/" where splitsOnSlash:
                if !text.isEmpty { pieces.append(.text(text)) }
                return (pieces, true)
            case "\\":
                guard let next = s.popFirst() else { text.append(ch); break }
                if !"/$*\\".contains(next) { text.append(ch) }
                text.append(next)
            case "*":
                if !text.isEmpty { pieces.append(.text(text)) }
                text = ""
                pieces.append(.wildcard)
            case "$":
                if !text.isEmpty { pieces.append(.text(text)) }
                text = ""
                pieces.append(try readVariable(&s))
            default:
                text.append(ch)
            }
        }
        if !text.isEmpty { pieces.append(.text(text)) }
        return (pieces, false)
    }

    private static func readVariable(_ s: inout Substring) throws(ParseError) -> Piece {
        if s.first == "(" { return .command(try readGroup(&s)) }
        let name = String(s.prefix { $0.isASCII && $0.isLetter })
        s.removeFirst(name.count)
        switch name {
        case "FILENAME": return .fileName
        case "SUFFIX": return .suffix
        case "DATETIME": return .dateTime(s.first == "(" ? try readGroup(&s) : "yy-mm-dd")
        case "REGX":
            if s.first == "(" { return .regex(try readGroup(&s)) }
            throw s.isEmpty ? .incomplete : .invalid("$REGX 需写成 $REGX(正则表达式)")
        case _ where s.isEmpty && variables.contains(where: { $0.hasPrefix(name) }): throw .incomplete
        case "": throw .invalid("$ 后需接变量名或 (命令)，字面的 $ 写作 \\$")
        default: throw .invalid("未知变量 $\(name)：可用 $FILENAME、$SUFFIX、$DATETIME(格式)、$REGX(正则)、$(命令)")
        }
    }

    /// 读 `(…)` 内的原文（支持嵌套括号，`\x` 原样保留交给内层命令）
    private static func readGroup(_ s: inout Substring) throws(ParseError) -> String {
        s.removeFirst()
        var depth = 1, raw = ""
        while let ch = s.popFirst() {
            if ch == "\\", let next = s.popFirst() {
                raw += "\\\(next)"
                continue
            }
            if ch == "(" { depth += 1 }
            if ch == ")" { depth -= 1 }
            if depth == 0 { return raw }
            raw.append(ch)
        }
        throw .incomplete
    }

    // MARK: - 展开与匹配

    /// 把片段展开成字符串：变量换成当前值，通配与正则按字面（只有目标里的 `*` 才是通配）
    private static func expand(_ pieces: [Piece], fileName: String, now: Date) -> String {
        expand(pieces, fileName: fileName, now: now,
               components: Calendar.current.dateComponents([.year, .month, .day], from: now))
    }

    /// 同上，`components` 由调用方算好复用，省得每个文件都查一遍日历
    private static func expand(_ pieces: [Piece], fileName: String, now: Date, components: DateComponents) -> String {
        pieces.map { piece in
            switch piece {
            case .text(let text): text
            case .fileName: fileName
            case .suffix: (fileName as NSString).pathExtension
            case .dateTime(let pattern): format(now, pattern, components: components)
            case .command(let raw): "$(\(raw))"  // parse 已保证不会出现在文本里
            case .wildcard: "*"  // 只有目标里 * 是通配，路径与替换里是字面的 *
            case .regex(let pattern): pattern  // parse 已保证只出现在目标里
            }
        }.joined()
    }

    /// 目标对应的正则：文字与变量转义，`*` 为 `.*`，`$REGX(…)` 原样嵌入
    private func targetPattern(fileName: String, now: Date) -> String {
        targetPattern(fileName: fileName, now: now,
                      components: Calendar.current.dateComponents([.year, .month, .day], from: now))
    }

    private func targetPattern(fileName: String, now: Date, components: DateComponents) -> String {
        target.map { piece in
            switch piece {
            case .wildcard: ".*"
            case .regex(let pattern): "(?:\(pattern))"
            default: NSRegularExpression.escapedPattern(
                for: Self.expand([piece], fileName: fileName, now: now, components: components)
            )
            }
        }.joined()
    }

    /// 把文件名中所有非空匹配换成替换文本（字面插入）；跳过空匹配，否则 `*` 会在末尾再匹配一次空串
    func newName(for name: String, now: Date) -> String {
        let components = Calendar.current.dateComponents([.year, .month, .day], from: now)
        let pattern = targetPattern(fileName: name, now: now, components: components)
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return name }
        return newName(for: name, now: now, regex: regex, components: components)
    }

    /// 同上，正则由调用方给出（整批无 `$FILENAME` / `$SUFFIX` 时只需编译一次）
    private func newName(
        for name: String, now: Date, regex: NSRegularExpression, components: DateComponents
    ) -> String {
        let replacement = Self.expand(self.replacement, fileName: name, now: now, components: components)
        var out = "", last = name.startIndex
        let matches = regex.matches(in: name, range: NSRange(name.startIndex..., in: name))
        for match in matches where match.range.length > 0 {
            guard let range = Range(match.range, in: name) else { continue }
            out += name[last..<range.lowerBound] + replacement
            last = range.upperBound
        }
        return out + name[last...]
    }

    /// `$DATETIME(格式)` 的日期格式化：`yy` 为 2005、单个 `y` 为 05；`mm`/`dd` 补零，单个 `m`/`d` 不补零；`\x` 输出字面 x
    static func format(_ date: Date, _ pattern: String) -> String {
        format(date, pattern, components: Calendar.current.dateComponents([.year, .month, .day], from: date))
    }

    private static func format(_ date: Date, _ pattern: String, components c: DateComponents) -> String {
        let (year, month, day) = (c.year ?? 0, c.month ?? 0, c.day ?? 0)
        var out = "", rest = Substring(pattern)
        while let ch = rest.first {
            if ch == "\\", rest.count > 1 {
                out.append(rest.dropFirst().first!)
                rest.removeFirst(2)
                continue
            }
            let run = rest.prefix { $0 == ch }
            rest.removeFirst(run.count)
            let isDoubled = run.count > 1
            switch ch.lowercased() {
            case "y": out += isDoubled ? String(year) : String(format: "%02d", year % 100)
            case "m": out += isDoubled ? String(format: "%02d", month) : String(month)
            case "d": out += isDoubled ? String(format: "%02d", day) : String(day)
            default: out += run
            }
        }
        return out
    }

    // MARK: - 改名

    /// 列出每个文件的新名字，`write` 为真时同时改名。
    /// `command` 执行 `$(…)` 内的面板命令，`resolve` 解析普通路径。改名时重新检查重名，预览后新出现的同名文件不会被覆盖
    func run(
        now: Date = .now, write: Bool,
        command: (String) throws(ParseError) -> [URL],
        resolve: (String) -> URL?
    ) throws(ParseError) -> [Change] {
        let urls: [URL]
        if case .command(let raw)? = paths.first {
            urls = try command(raw)
        } else {
            let path = Self.expand(paths, fileName: "", now: now)
            guard let url = resolve(path) else { throw .invalid("找不到「\(path)」") }
            if Self.isFolder(url) { throw .invalid("「\(url.lastPathComponent)」是文件夹，路径须指向文件") }
            urls = [url]
        }
        return rename(urls, now: now, write: write)
    }

    /// 对给定文件先按路径排序做确定性规划（冲突基于批次起始的磁盘快照），`write` 为真时再按计划执行改名
    func rename(_ urls: [URL], now: Date = .now, write: Bool) -> [Change] {
        let fm = FileManager.default
        let components = Calendar.current.dateComponents([.year, .month, .day], from: now)
        // 目标不含 $FILENAME / $SUFFIX 时每个文件的正则完全相同：整批只编译一次并复用
        let usesFileName = target.contains { piece in
            switch piece { case .fileName, .suffix: return true; default: return false }
        }
        let sharedRegex: NSRegularExpression? = usesFileName
            ? nil
            : (try? NSRegularExpression(pattern: targetPattern(fileName: "", now: now, components: components)))
        var seen = Set<URL>(), taken = Set<String>(), changes: [Change] = []
        var caseSensitiveCache: [String: Bool] = [:]
        func volumeIsCaseSensitive(_ url: URL) -> Bool {
            let dir = url.deletingLastPathComponent().path
            if let cached = caseSensitiveCache[dir] { return cached }
            let sensitive = (try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
                .volumeSupportsCaseSensitiveNames ?? false
            caseSensitiveCache[dir] = sensitive
            return sensitive
        }
        let ordered = urls.sorted { $0.standardizedFileURL.path < $1.standardizedFileURL.path }
        for url in ordered {
            if Task.isCancelled { break }
            guard seen.insert(url.standardizedFileURL).inserted, !Self.isFolder(url) else { continue }
            let name = url.lastPathComponent
            let newName: String
            if let sharedRegex {
                newName = self.newName(for: name, now: now, regex: sharedRegex, components: components)
            } else {
                newName = self.newName(for: name, now: now)
            }
            guard newName != name else { continue }
            let destination = url.deletingLastPathComponent().appendingPathComponent(newName)
            let key = volumeIsCaseSensitive(url) ? destination.path : destination.path.lowercased()
            var change = Change(url: url, newName: newName)
            if newName.isEmpty || newName.contains("/") || newName.contains(":") || newName == "." || newName == ".." {
                change.problem = "名称不合法"
            } else if taken.contains(key) {
                change.problem = "与同批文件重名"
            } else if fm.fileExists(atPath: destination.path), !Self.isSameEntry(url, destination) {
                change.problem = "已存在同名文件"
            } else {
                taken.insert(key)
            }
            changes.append(change)
        }
        guard write else { return changes }
        for index in changes.indices where changes[index].problem == nil {
            if Task.isCancelled { break }
            let url = changes[index].url
            let destination = url.deletingLastPathComponent().appendingPathComponent(changes[index].newName)
            do {
                try fm.moveItem(at: url, to: destination)
            } catch {
                changes[index].problem = "改名失败"
            }
        }
        return changes
    }

    /// 目标是否就是源文件本身（大小写不敏感卷上的仅改大小写），用 inode 身份避免把大小写敏感卷上的真实同名文件当自身
    private static func isSameEntry(_ source: URL, _ destination: URL) -> Bool {
        guard source.path.lowercased() == destination.path.lowercased() else { return false }
        var sourceStat = stat(), destinationStat = stat()
        guard lstat(source.path, &sourceStat) == 0, lstat(destination.path, &destinationStat) == 0 else {
            return false
        }
        return sourceStat.st_dev == destinationStat.st_dev && sourceStat.st_ino == destinationStat.st_ino
    }

    /// 路径是文件夹时跳过（只改文件）
    private static func isFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }
}

// MARK: - 片段判断与提示文案

private extension TextReplace.Piece {
    var isCommand: Bool { if case .command = self { true } else { false } }
    var isRegex: Bool { if case .regex = self { true } else { false } }
}

extension TextReplace.ParseError {
    var message: String {
        switch self {
        case .incomplete: "%s/路径/目标/替换"
        case .invalid(let message): message
        }
    }
}
