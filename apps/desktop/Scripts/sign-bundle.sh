#!/usr/bin/env bash
# sign-bundle.sh — 签名 ClaudeCodeBuddy.app。
# 用法：sign-bundle.sh <bundle-dir>
#
# 签名身份优先级：
#   1. 环境变量 CODESIGN_IDENTITY（CI 或手动指定）
#   2. 本地 Keychain 中的 "Developer ID Application:" 证书（Hardened Runtime + timestamp + entitlements，可公证）
#   3. 本地自签 dev 证书 "claude-code-buddy-dev"（TCC 跨重打包持久）
#   4. Ad-hoc 签名（--sign -）
set -euo pipefail

BUNDLE_DIR="$1"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
ENTITLEMENTS="$PROJECT_DIR/Sources/ClaudeCodeBuddy/Resources/ClaudeCodeBuddy.entitlements"
DEV_CERT_NAME="claude-code-buddy-dev"
KEYCHAIN="${CODESIGN_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"

IDENTITY="${CODESIGN_IDENTITY:-}"
IS_DEVELOPER_ID=0

if [ -n "$IDENTITY" ]; then
    if [[ "$IDENTITY" == *"Developer ID Application"* ]]; then
        IS_DEVELOPER_ID=1
    fi
else
    DEV_ID_LINE=$(security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null \
        | grep "Developer ID Application:" | head -n 1 || true)
    if [ -n "$DEV_ID_LINE" ]; then
        IDENTITY=$(echo "$DEV_ID_LINE" | sed -E 's/.*"([^"]+)".*/\1/')
        IS_DEVELOPER_ID=1
    elif security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null | grep -q "$DEV_CERT_NAME"; then
        IDENTITY="$DEV_CERT_NAME"
    fi
fi

if [ "$IS_DEVELOPER_ID" -eq 1 ]; then
    echo "==> Signing with Developer ID '$IDENTITY' (Hardened Runtime + timestamp)"
    # Inside-out signing: 先签嵌套 CLI，再签外层 .app（苹果公证要求，避免 --deep 误用 entitlements）
    if [ -f "$BUNDLE_DIR/Contents/MacOS/buddy" ]; then
        codesign --force --options runtime --timestamp \
            --sign "$IDENTITY" "$BUNDLE_DIR/Contents/MacOS/buddy"
    fi
    codesign --force --options runtime --timestamp \
        --entitlements "$ENTITLEMENTS" \
        --sign "$IDENTITY" "$BUNDLE_DIR"
    codesign --verify --deep --strict --verbose=2 "$BUNDLE_DIR"
    echo "==> Developer ID signed and verified"
elif [ -n "$IDENTITY" ]; then
    echo "==> Signing with identity '$IDENTITY' (TCC persists across rebuilds)"
    codesign --force --deep --sign "$IDENTITY" "$BUNDLE_DIR"
    echo "==> Signed with '$IDENTITY'"
else
    echo "==> Ad-hoc signing (no Developer ID or dev cert — TCC will reset each rebuild)"
    echo "    Tip: install a 'Developer ID Application' cert in Keychain, or run Scripts/setup-dev-signing.sh"
    codesign --force --deep --sign - "$BUNDLE_DIR"
    echo "==> Ad-hoc signed"
fi
