#!/bin/bash
# 编译并运行 HighlightedField 输入法（IME）与语法高亮自检
set -e
cd "$(dirname "$0")/../.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

swiftc \
    Sources/BitXplore/Views/HighlightedField.swift \
    Sources/BitXplore/Services/CommandSyntax.swift \
    scripts/field_check/main.swift \
    -o "$T/field_check"
"$T/field_check"
