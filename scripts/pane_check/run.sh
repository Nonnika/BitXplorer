#!/bin/bash
# 编译并运行 Pane.tableGeneration / setFiles 与 TreeNode 加载自检
set -e
cd "$(dirname "$0")/../.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

swiftc \
    Sources/BitXplore/Models/Pane.swift \
    Sources/BitXplore/Models/TreeNode.swift \
    Sources/BitXplore/Models/FileItem.swift \
    Sources/BitXplore/Services/ZipArchive.swift \
    scripts/pane_check/main.swift \
    -o "$T/pane_check"
"$T/pane_check"
