#!/bin/bash
# 构建 OhMyWx.app + dmg
# 产物: dist/OhMyWx.app  dist/OhMyWx-YYYYMMDD-HHMMSS.dmg（带时间戳，避免调试时新旧包混淆）
# 旧产物一律 mv 到 ~/.Trash（不 rm；放回收站是为了让 LaunchServices/Spotlight 不再索引到旧副本，
# 否则多个同 bundle id 副本会让 TCC 授权互相覆盖，反复弹「想访问其他App的数据」）
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$(cd "$DIR/.." && pwd)"   # 仓库根（wx-assistant.py / tests / doc / wx-cli 所在级）
APPNAME="OhMyWx"
BUNDLE_ID="com.james.ohmywx"
DIST="$DIR/dist"
TS="$(date +%Y%m%d-%H%M%S)"
DMG="$DIST/$APPNAME-$TS.dmg"

mkdir -p "$DIR/build"

# 0. 单元测试（打包前必须先通过；合成数据，不碰真实 keys/微信库/LLM）
echo "== 运行单元测试 =="
/usr/bin/python3 -m unittest discover -s "$SRC/tests" -p "test_*.py" -t "$SRC" || {
  echo "!! 单元测试未通过，中止打包" >&2
  exit 1
}
echo "== 编译检查 =="
/usr/bin/python3 -m py_compile "$SRC/wx-assistant.py" || {
  echo "!! wx-assistant.py 语法检查失败，中止打包" >&2
  exit 1
}

# 清旧 App 与无时间戳旧 DMG：mv 不 rm（带时间戳的历史 DMG 保留在 dist 便于回溯）
for old in "$DIST/$APPNAME.app" "$DIST/$APPNAME.dmg" "$DIST/WeChatDesk.app" "$DIST/WeChatDesk.dmg"; do
  [ -e "$old" ] && mv "$old" "$HOME/.Trash/$(basename "$old").$TS"
done

# 1. 图标
echo "== 生成图标 =="
swiftc -O "$DIR/make_icon.swift" -o "$DIR/build/make_icon"
"$DIR/build/make_icon" "$DIR/build/icon_1024.png"
ICONSET="$DIR/build/AppIcon.iconset"
mkdir -p "$ICONSET"
for sz in 16 32 128 256 512; do
  sips -z $((sz*2)) $((sz*2)) "$DIR/build/icon_1024.png" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
  sips -z $sz $sz "$DIR/build/icon_1024.png" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$DIR/build/AppIcon.icns"

# 2. 主程序
echo "== 编译主程序 =="
swiftc -O "$DIR/main.swift" -o "$DIR/build/$APPNAME" -framework WebKit

# 3. 组装 .app（悬浮窗已合并进主程序，无需独立 wx-float 二进制）
echo "== 组装 $APPNAME.app =="
APP="$DIST/$APPNAME.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/scripts"
cp "$DIR/build/$APPNAME" "$APP/Contents/MacOS/"
cp "$DIR/build/AppIcon.icns" "$APP/Contents/Resources/"
# wx-cli 不内嵌：它是独立 LaunchAgent 服务（install_wxcli.sh 安装），
# 内嵌会让它读微信库的 TCC 权限账记到 App 头上，重构建即失效、反复弹授权窗
cp "$SRC/wx-assistant.py" "$SRC/wx-assistant.html" "$SRC/wx-settings.html" "$APP/Contents/Resources/"
cp "$SRC/wx-gui.html" "$SRC/doc/微信消息智能助手_Dashboard页面.html" "$APP/Contents/Resources/"
cp "$SRC/doc/ohmywx-api-skill.md" "$APP/Contents/Resources/"
cp "$SRC/check_keys.py" "$APP/Contents/Resources/"
# 内置 jev 语音意图判别（bge int8 ONNX + 原型句库 + 纯 Python 依赖，py3.9 wheel 解包）
mkdir -p "$APP/Contents/Resources/jev"
cp "$SRC/jev/model_int8.onnx" "$SRC/jev/tokenizer.json" "$SRC/jev/protos.json" "$APP/Contents/Resources/jev/"
[ -d "$SRC/vendor" ] && cp -R "$SRC/vendor" "$APP/Contents/Resources/vendor"
cp "$DIR/recapture_keys.sh" "$APP/Contents/Resources/scripts/"
cp "$SRC/cryptor_hook.py" "$APP/Contents/Resources/scripts/"
chmod +x "$APP/Contents/MacOS/$APPNAME" \
         "$APP/Contents/Resources/scripts/recapture_keys.sh"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>OhMyWx</string>
  <key>CFBundleDisplayName</key><string>OhMyWx</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleShortVersionString</key><string>1.0.0</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleExecutable</key><string>$APPNAME</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSMicrophoneUsageDescription</key><string>用于语音输入指令，本地 Whisper 转写，音频不上传。</string>
</dict>
</plist>
EOF

# 5. 签名（默认本机自签名证书 "WeChatDesk Dev"：身份稳定，TCC 权限授一次永久有效，
#    不再因重编译反复弹「想访问其他App的数据」；正式分发用 SIGN_IDENTITY 传 Developer ID）
IDENTITY="${SIGN_IDENTITY:-WeChatDesk Dev}"
echo "== 签名 (identity: $IDENTITY) =="
codesign --force --deep --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP" 2>&1 | tail -2

# 6. dmg（app + wx-cli 服务安装器 + README + /Applications 快捷方式）
echo "== 打包 dmg =="
STAGE="$DIR/build/dmg-stage"
mkdir -p "$STAGE/wx-cli服务安装"
cp "$SRC/wx-cli/target/release/wx-cli" "$STAGE/wx-cli服务安装/"
cp "$DIR/install_wxcli.sh" "$DIR/setup_ohmywx.sh" "$STAGE/wx-cli服务安装/"
cp "$DIR/recapture_keys.sh" "$SRC/cryptor_hook.py" "$STAGE/wx-cli服务安装/"
cp "$DIR/probe_wechat_crypto.py" "$STAGE/wx-cli服务安装/"
chmod +x "$STAGE/wx-cli服务安装/install_wxcli.sh" "$STAGE/wx-cli服务安装/setup_ohmywx.sh" "$STAGE/wx-cli服务安装/recapture_keys.sh"
codesign --force --sign "$IDENTITY" "$STAGE/wx-cli服务安装/wx-cli" 2>/dev/null || true
cat > "$STAGE/安装 OhMyWx.command" <<'EOF'
#!/bin/bash
DIR="$(cd "$(dirname "$0")" && pwd)"
bash "$DIR/wx-cli服务安装/setup_ohmywx.sh"
echo
read -n 1 -s -r -p "按任意键关闭窗口…" || true
EOF
chmod +x "$STAGE/安装 OhMyWx.command"
cp "$DIR/INSTALL.md" "$STAGE/安装指南.md"
cat > "$STAGE/README-安装说明.txt" <<'EOF'
OhMyWx 安装说明（Apple Silicon Mac / macOS 13+）
================================================
全程本地运行，无需 Homebrew，无需任何第三方 pip 包。

0. 前置条件（空 Mac 必装）：
   - 微信 4.x Mac 版（https://weixin.qq.com/），安装后打开并登录一次。
   - Xcode 命令行工具：一键脚本会自动弹出安装窗口（提供 /usr/bin/python3 与 LLDB）。
   - 手机微信：抓密钥时需确认一次影子微信登录（无需管理员密码）。

1. 一键安装服务与密钥：
   方式 A：双击 DMG 根目录的「安装 OhMyWx.command」。
   方式 B（若提示无法验证开发者）：在终端执行：
     bash /Volumes/OhMyWx/wx-cli服务安装/setup_ohmywx.sh
   脚本会自动：检查环境 → 安装 wx-cli 常驻服务 → 创建影子微信并抓取密钥。

2. 授权（只需一次）：
   - 若系统弹出「wx-cli 想访问其他App的数据」→ 点允许。
   - 想彻底不弹：安装脚本会自动在 Finder 中选中 wx-cli 并打开
     「系统设置 → 隐私与安全性 → 完全磁盘访问权限」，
     直接把 Finder 中选中的 wx-cli 拖进列表并打开开关即可。

3. 安装 App：
   把 OhMyWx.app 拖进 Applications。
   若系统提示「无法验证开发者」（本包为自签名、未做 Apple 公证）：
   到「系统设置 → 隐私与安全性」底部点「仍要打开」。
   如需自动发送回复，按 App 内提示开启「辅助功能」与「自动化」权限。
   最后进入 App「设置 → 模型」填写 LLM 的 API Key 即可使用。
EOF
ditto "$APP" "$STAGE/$APPNAME.app"
ln -sfn /Applications "$STAGE/Applications"
hdiutil create -volname "$APPNAME" -srcfolder "$STAGE" \
  -ov -format UDZO "$DMG" >/dev/null
mv "$STAGE" "$HOME/.Trash/dmg-stage.$TS"  # 留档不删；挪出索引范围，避免旧 app 副本干扰 TCC

echo
echo "完成:"
echo "  $APP"
echo "  $DMG"
echo
echo "本机直接跑: open \"$APP\""
echo "分发前需公证: SIGN_IDENTITY=\"Developer ID Application: XXX\" ./notarize.sh"
