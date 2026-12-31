#!/bin/bash
# 构造含分支/合并/tag/中文路径的临时仓库，编译并运行 GitTreeService 提交图解析自检
set -e
cd "$(dirname "$0")/../.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# 隔离系统与全局 git 配置，夹具只依赖下面设置的作者身份与初始分支
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=Check GIT_AUTHOR_EMAIL=check@example.com
export GIT_COMMITTER_NAME=Check GIT_COMMITTER_EMAIL=check@example.com
g() { git -C "$1" -c init.defaultBranch=main -c commit.gpgsign=false -c advice.detachedHead=false "${@:2}"; }

# 夹具仓库：$T/repo
mkdir -p "$T/repo" "$T/empty" "$T/outside"
g "$T/repo" init -q
echo one > "$T/repo/a.txt"
g "$T/repo" add -A && g "$T/repo" commit -qm "first commit"
g "$T/repo" tag v1.0

# 另一分支上的提交：验证 --all 与图形连线
g "$T/repo" checkout -qb feature
echo feature > "$T/repo/b.txt"
g "$T/repo" add -A && g "$T/repo" commit -qm "add b"

# 主分支：重命名（R）
g "$T/repo" checkout -q main
g "$T/repo" mv a.txt renamed.txt
g "$T/repo" commit -qm "rename a"
g "$T/repo" merge -q --no-ff feature -m "merge feature"

# 删除（D）、修改（M）、中文路径
g "$T/repo" rm -q b.txt && g "$T/repo" commit -qm "remove b"
echo revised >> "$T/repo/renamed.txt" && g "$T/repo" commit -qam "edit renamed"
echo 中文 > "$T/repo/中文名.txt"
# 引号/反斜杠/制表符路径：git 在非 -z 模式下会把它们 C 引号转义，这里用来回归 -z 解析
printf q > "$T/repo/back\\slash.txt"
printf q > "$T/repo/quo\"te.txt"
printf q > "$T/repo/ta	b.txt"
g "$T/repo" add -A && g "$T/repo" commit -qm "add chinese name"

# 空仓库：init 后还没有任何提交
g "$T/empty" init -q

mkdir -p "$T/repo/sub"
swiftc \
    Sources/BitXplore/Services/GitTreeService.swift \
    scripts/gittree_check/main.swift \
    -o "$T/gittree_check"
"$T/gittree_check" "$T"
