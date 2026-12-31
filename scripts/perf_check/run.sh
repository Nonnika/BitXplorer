#!/bin/bash
# 构造 20000 个文件的基准夹具，以 -O 编译并运行性能基准自检（目录列举 / 名称排序 / BFS 搜索）
set -e
cd "$(dirname "$0")/../.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# 夹具由 main.swift 在传入的临时目录里现场生成，跑完自行清理
swiftc -O \
    Sources/BitXplore/Models/FileItem.swift \
    Sources/BitXplore/Services/ZipArchive.swift \
    Sources/BitXplore/Services/FileSystemService.swift \
    Sources/BitXplore/Services/FileSearch.swift \
    scripts/perf_check/main.swift \
    -o "$T/perf_check"
"$T/perf_check" "$T"
