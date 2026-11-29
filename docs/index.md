# BitXplore 文档

原生 SwiftUI + AppKit 打造的 macOS 双栏文件管理器（最低支持 macOS 27.0，零第三方依赖）：支持双栏视图、全键盘与 Vim 键位操作、直接浏览与拖入 ZIP 压缩包，以及命令面板。

## 文档目录

- **[命令手册](commands.md)**：命令面板（`>>` 前往路径、`/` 文件搜索、`%s` 批量改名）、右键「神奇重命名…」、实时语法高亮与快捷键 / Vim 键位速查。
- **[开发流程指南](development-guide.md)**：环境要求、日常调试、打包 `.app` / `.dmg` 与发布流程。

## 命令面板速览

按 `⌘⌥P`（或在文件列表中按 `:` / `/`）即可打开命令面板：

| 指令 | 作用 | 示例 |
|---|---|---|
| `>> <路径>` | 跳转目录或定位到文件 | `>> ~/Downloads` |
| `/<名称>[/范围][/类型]` | 当前目录下实时搜索（支持通配 `*` 与 `$REGX(...)`） | `/*.md/d:2/f` |
| `%s/<路径>/<目标>/<替换>` | 批量重命名并实时预览冲突 | `%s/$(/*.jpg/f)/.jpg/-$DATETIME(yymmdd).jpg` |

完整语法、变量、转义与安全机制请阅读 **[命令手册](commands.md)**。

## 相关链接

- [GitHub 仓库](https://github.com/Nonnika/BitXplorer)
- [下载安装包（Releases）](https://github.com/Nonnika/BitXplorer/releases)
