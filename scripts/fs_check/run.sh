#!/bin/bash
# FileSystemService 粘贴/替换/失败收集自检：同目录复制粘贴不删源、跨目录替换保目标、失败不丢原目标
set -e
cd "$(dirname "$0")/../.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

swiftc \
    Sources/BitXplore/Services/FileSystemService.swift \
    Sources/BitXplore/Services/ZipArchive.swift \
    Sources/BitXplore/Models/FileItem.swift \
    scripts/fs_check/main.swift \
    -o "$T/fs_check"
"$T/fs_check" "$T"
