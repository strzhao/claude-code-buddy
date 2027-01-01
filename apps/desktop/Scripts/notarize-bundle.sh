#!/usr/bin/env bash
# notarize-bundle.sh — 提交已用 Developer ID 签名的 .app 到 Apple 公证并 staple 票据。
# 用法：notarize-bundle.sh <bundle-dir>
#
# 凭据来源（按优先级）：
#   1. 环境变量 APPLE_ASC_KEY_PATH + APPLE_ASC_KEY_ID + APPLE_ASC_ISSUER_ID（CI 推荐）
#   2. 环境变量 NOTARYTOOL_PROFILE（xcrun notarytool store-credentials 存的 keychain profile）
#   3. 本地 ~/.hm/secrets/asc-api.json（本机零配置）
set -euo pipefail

BUNDLE_DIR="$1"
if [ ! -d "$BUNDLE_DIR" ]; then
    echo "ERROR: bundle not found: $BUNDLE_DIR" >&2
    exit 1
fi

AUTH_ARGS=()
if [ -n "${APPLE_ASC_KEY_PATH:-}" ] && [ -n "${APPLE_ASC_KEY_ID:-}" ] && [ -n "${APPLE_ASC_ISSUER_ID:-}" ]; then
    AUTH_ARGS=(--key "$APPLE_ASC_KEY_PATH" --key-id "$APPLE_ASC_KEY_ID" --issuer "$APPLE_ASC_ISSUER_ID")
elif [ -n "${NOTARYTOOL_PROFILE:-}" ]; then
    AUTH_ARGS=(--keychain-profile "$NOTARYTOOL_PROFILE")
elif [ -f "$HOME/.hm/secrets/asc-api.json" ]; then
    KEY_PATH=$(/usr/bin/python3 -c 'import json,os; d=json.load(open(os.path.expanduser("~/.hm/secrets/asc-api.json"))); print(d["key_path"])')
    KEY_ID=$(/usr/bin/python3 -c 'import json,os; d=json.load(open(os.path.expanduser("~/.hm/secrets/asc-api.json"))); print(d["key_id"])')
    ISSUER_ID=$(/usr/bin/python3 -c 'import json,os; d=json.load(open(os.path.expanduser("~/.hm/secrets/asc-api.json"))); print(d["issuer_id"])')
    AUTH_ARGS=(--key "$KEY_PATH" --key-id "$KEY_ID" --issuer "$ISSUER_ID")
else
    echo "ERROR: no notarytool credentials found." >&2
    echo "Set APPLE_ASC_KEY_PATH/KEY_ID/ISSUER_ID, NOTARYTOOL_PROFILE, or ~/.hm/secrets/asc-api.json." >&2
    exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
ZIP_PATH="$TMP_DIR/$(basename "$BUNDLE_DIR").zip"

echo "==> Zipping $(basename "$BUNDLE_DIR") for notarization..."
ditto -c -k --keepParent "$BUNDLE_DIR" "$ZIP_PATH"

echo "==> Submitting to Apple Notary Service (waiting for completion)..."
xcrun notarytool submit "$ZIP_PATH" "${AUTH_ARGS[@]}" --wait

echo "==> Stapling notarization ticket..."
xcrun stapler staple "$BUNDLE_DIR"
xcrun stapler validate "$BUNDLE_DIR"

echo "==> Verifying Gatekeeper acceptance..."
spctl -a -vvv -t exec "$BUNDLE_DIR"
echo "==> Notarization complete and verified!"
