#!/bin/bash
# 分发前签名 + 公证 + 装订（staple）
# 前提：Apple Developer Program 会员（$99/年）+ 本机装有 "Developer ID Application" 证书
#       notarytool 凭证已存 keychain: xcrun notarytool store-credentials "ohmywx-notary" \
#         --apple-id <Apple ID> --team-id <Team ID> --password <App 专用密码>
#
# 用法: ./notarize.sh "Developer ID Application: 你的名字 (TEAMID)"
# 注意：必须在 build_app.sh 之后执行；重签 App 后必须重新打 DMG 再公证 DMG，
#       否则公证的仍是重签前的旧 App。
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$(cd "$DIR/.." && pwd)"   # 仓库根（wx-cli 源码树所在级）
IDENTITY="${1:?用法: ./notarize.sh \"Developer ID Application: ...\" [DMG路径]}"
APP="$DIR/dist/OhMyWx.app"
# 默认取 dist 下最新生成的带时间戳 DMG，也可通过第 2 个参数指定
DMG="${2:-$(ls -t "$DIR"/dist/OhMyWx-*.dmg 2>/dev/null | head -1 || true)}"
[ -n "$DMG" ] || DMG="$DIR/dist/OhMyWx.dmg"
TS="$(date +%Y%m%d-%H%M%S)"

[ -d "$APP" ] || { echo "先跑 ./build_app.sh"; exit 1; }

echo "== 1/5 Developer ID 重签 App 与 wx-cli =="
codesign --force --deep --timestamp --options runtime --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP" 2>&1 | tail -2

STAGE="$DIR/build/notary-stage"
mkdir -p "$STAGE/wx-cli服务安装"
cp "$SRC/wx-cli/target/release/wx-cli" "$STAGE/wx-cli服务安装/wx-cli"
cp "$DIR/install_wxcli.sh" "$DIR/setup_ohmywx.sh" "$STAGE/wx-cli服务安装/"
cp "$DIR/recapture_keys.sh" "$SRC/cryptor_hook.py" "$STAGE/wx-cli服务安装/"
chmod +x "$STAGE/wx-cli服务安装/install_wxcli.sh" "$STAGE/wx-cli服务安装/setup_ohmywx.sh" "$STAGE/wx-cli服务安装/recapture_keys.sh"
codesign --force --timestamp --options runtime --sign "$IDENTITY" "$STAGE/wx-cli服务安装/wx-cli"

cat > "$STAGE/安装 OhMyWx.command" <<'EOF'
#!/bin/bash
DIR="$(cd "$(dirname "$0")" && pwd)"
bash "$DIR/wx-cli服务安装/setup_ohmywx.sh"
echo
read -n 1 -s -r -p "按任意键关闭窗口…" || true
EOF
chmod +x "$STAGE/安装 OhMyWx.command"
[ -f "$DIR/INSTALL.md" ] && cp "$DIR/INSTALL.md" "$STAGE/安装指南.md"
cat > "$STAGE/README-安装说明.txt" <<'EOF'
OhMyWx 安装说明（Apple Silicon Mac / macOS 13+）
================================================
全程本地运行，无需 Homebrew，无需任何第三方 pip 包。

0. 前置条件（空 Mac 必装）：
   - 微信 4.x Mac 版（https://weixin.qq.com/），安装后打开并登录一次。
   - Xcode 命令行工具：一键脚本会自动弹出安装窗口（提供 /usr/bin/python3 与 LLDB）。
   - 手机微信：抓密钥时需确认一次影子微信登录（无需管理员密码）。

1. 一键安装服务与密钥：
   双击 DMG 根目录的「安装 OhMyWx.command」，按提示操作即可。

2. 授权（只需一次）：
   若系统弹出「wx-cli 想访问其他App的数据」→ 点允许。
   想彻底不弹：安装脚本会自动在 Finder 中选中 wx-cli 并打开完全磁盘访问页，
   直接把选中的 wx-cli 拖进列表并打开开关即可。

3. 安装 App：
   把 OhMyWx.app 拖进 Applications。如需自动发送回复，按 App 内提示开启「辅助功能」与「自动化」权限。
   最后进入 App「设置 → 模型」填写 LLM 的 API Key 即可使用。
EOF
ditto "$APP" "$STAGE/OhMyWx.app"
ln -sfn /Applications "$STAGE/Applications"

echo "== 2/5 重新打包 DMG（含已重签的 App 与 wx-cli）=="
[ -f "$DMG" ] && mv "$DMG" "$HOME/.Trash/OhMyWx.dmg.$TS"
hdiutil create -volname "OhMyWx" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
mv "$STAGE" "$HOME/.Trash/notary-stage.$TS"

echo "== 3/5 公证 DMG（上传 Apple，需几分钟）=="
xcrun notarytool submit "$DMG" --keychain-profile "ohmywx-notary" --wait

echo "== 4/5 装订 App 与 DMG =="
xcrun stapler staple "$APP"
xcrun stapler staple "$DMG"

echo "== 5/5 验证 Gatekeeper =="
spctl -a -vv "$APP"
spctl -a -vv -t open --context context:primary-signature "$DMG"

echo "完成。现在 dmg 可分发。"
