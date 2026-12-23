#!/bin/bash
# OhMyWx 空 Mac 一键安装脚本（Apple Silicon，无 Homebrew / 第三方 pip 依赖）
# 步骤：检查微信与 Xcode CLT → 安装 wx-cli 常驻服务 → 影子微信 + cryptor_hook 抓密钥 → 重启验证
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"

echo "== 1/4 检查运行环境（仅支持 Apple Silicon）=="
if [[ "$(uname -m)" != "arm64" ]]; then
  echo "错误：当前安装包仅支持 Apple Silicon（M 系列）Mac。"
  exit 1
fi

if [ ! -d "/Applications/WeChat.app" ]; then
  echo "未检测到微信 Mac 版。请先安装微信 4.x 到「应用程序」并登录一次，再重新运行本脚本："
  echo "  https://weixin.qq.com/"
  exit 1
fi

if ! xcode-select -p >/dev/null 2>&1 || [ ! -x /usr/bin/lldb ] || [ ! -x /usr/bin/python3 ]; then
  echo "未安装 Xcode 命令行工具（提供 /usr/bin/python3 与 LLDB）。"
  echo "正在弹出系统安装窗口，请点击「安装」；安装完成后重新运行本脚本即可。"
  xcode-select --install >/dev/null 2>&1 || true
  exit 1
fi
echo "  环境检查通过"

echo
echo "== 2/4 安装 wx-cli 本地消息服务 =="
# 关键：绝不能直接执行 DMG 里的任何文件（.sh 会弹「Apple无法验证」，二进制会 Killed: 9）。
# 先把安装文件整体拷到本地可写目录，去掉隔离属性并重签二进制，之后只运行本地副本。
LOCAL_BIN_DIR="$HOME/Library/Application Support/wx-cli"
STAGE_DIR="$LOCAL_BIN_DIR/installer"
mkdir -p "$STAGE_DIR"
# 兼容 DMG 同目录布局与开发仓库布局
SRC_WXCLI="$DIR/wx-cli"; [ -x "$SRC_WXCLI" ] || SRC_WXCLI="$DIR/../wx-cli/target/release/wx-cli"
SRC_HOOK="$DIR/cryptor_hook.py"; [ -f "$SRC_HOOK" ] || SRC_HOOK="$DIR/../cryptor_hook.py"
SRC_RECAP="$DIR/recapture_keys.sh"; [ -f "$SRC_RECAP" ] || SRC_RECAP="$DIR/../recapture_keys.sh"
cp "$DIR/install_wxcli.sh" "$SRC_WXCLI" "$SRC_HOOK" "$SRC_RECAP" "$STAGE_DIR/"
# 附带只读加密参数探针（用于验证 4.2.1 等新版本数据库参数是否变化），装完保留在 installer 目录
if [ -f "$DIR/probe_wechat_crypto.py" ]; then
  cp "$DIR/probe_wechat_crypto.py" "$STAGE_DIR/"
fi
chmod +x "$STAGE_DIR/install_wxcli.sh" "$STAGE_DIR/recapture_keys.sh" "$STAGE_DIR/wx-cli"
xattr -dr com.apple.quarantine "$LOCAL_BIN_DIR" 2>/dev/null || true
codesign --force --sign - "$STAGE_DIR/wx-cli"
# 空机此时还没有数据库密钥，wx-cli 启动会报 no key 退出，属正常；先跳过健康等待，抓完密钥再重启
SKIP_HEALTH_CHECK=1 bash "$STAGE_DIR/install_wxcli.sh"

echo
echo "== 3/4 准备影子微信与数据库密钥 =="
SHADOW_BUNDLE="$HOME/Library/Application Support/wx-mcp/WeChat-shadow.app"
SHADOW_BIN="$SHADOW_BUNDLE/Contents/MacOS/WeChat"
KEYS_TOML="$LOCAL_BIN_DIR/config/keys.toml"
if [ ! -s "$KEYS_TOML" ]; then
  # 为什么不用 wxkey bootstrap：它用 PBKDF 盐值匹配猜密钥，影子容器未同步官方 Documents 时
  # 内存盐值与官方库目录对不上（matching_db_salt_calls=0）。这里直接 ad-hoc 重签影子副本，
  # 复用 App 同款的 recapture_keys.sh + cryptor_hook.py（hook CCCryptor/CCHmac 并用库首页 HMAC 校验），
  # 全程用户态运行，连管理员密码都不需要。
  if [ ! -x "$SHADOW_BIN" ]; then
    echo "创建影子微信副本（不修改 /Applications/WeChat.app）…"
    killall WeChat 2>/dev/null || true
    sleep 2
    mkdir -p "$(dirname "$SHADOW_BUNDLE")"
    [ -e "$SHADOW_BUNDLE" ] && mv "$SHADOW_BUNDLE" "$HOME/.Trash/WeChat-shadow.app.$(date +%Y%m%d-%H%M%S)"
    cp -R /Applications/WeChat.app "$STAGE_DIR/WeChat-shadow.app"
    mv "$STAGE_DIR/WeChat-shadow.app" "$SHADOW_BUNDLE"
    codesign --force --deep --sign - "$SHADOW_BUNDLE"
  fi
  echo "接下来会打开影子微信，请在手机上确认登录；看到聊天列表后会自动抓完全部密钥并关闭影子微信。"
  echo "（影子微信与官方微信同设备身份，登录时官方微信会被顶下线，属正常现象。）"
  SKIP_SERVER_RESTART=1 bash "$STAGE_DIR/recapture_keys.sh"
else
  echo "  数据库密钥已存在，跳过抓取（后续可在 App「通用 → 微信密钥」中重抓）。"
fi

echo
echo "== 4/4 启动 wx-cli 服务并验证 =="
launchctl kickstart -k "gui/$(id -u)/com.james.wx-cli"
echo "等待服务就绪（冷启动要解密消息数据库，约 10-30 秒）…"
READY=0
for i in $(seq 1 60); do
  if curl -s -m 2 http://127.0.0.1:9200/api/v1/health >/dev/null 2>&1; then
    READY=1
    break
  fi
  sleep 1
done
if [ "$READY" -ne 1 ]; then
  echo "服务 60 秒内未就绪，请查看日志：/tmp/wx-cli-launchd.log 和 ~/Library/Logs/wx-cli/server/stderr.log"
  exit 1
fi
echo "wx-cli 服务就绪 ✓"

# 自动把 OhMyWx.app 装入「应用程序」并去掉隔离属性（自签名未公证包，免去手动拖拽和「无法验证开发者」拦截）
SRC_APP="$DIR/../OhMyWx.app"
if [ -d "$SRC_APP" ]; then
  echo "正在安装 OhMyWx.app 到 /Applications …"
  killall OhMyWx 2>/dev/null || true
  if [ -e /Applications/OhMyWx.app ]; then
    mv /Applications/OhMyWx.app "$HOME/.Trash/OhMyWx.app.$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true
  fi
  if ditto "$SRC_APP" /Applications/OhMyWx.app 2>/dev/null; then
    xattr -dr com.apple.quarantine /Applications/OhMyWx.app 2>/dev/null || true
    echo "已安装到 /Applications/OhMyWx.app（已去除隔离属性，可直接双击打开）"
  else
    echo "自动拷贝到 /Applications 失败，请手动把 DMG 中的 OhMyWx.app 拖入「应用程序」。"
  fi
fi

echo "首次配置请进入 App「设置 → 模型」填写 API Key。"
echo "自动发送功能需在 App 内按提示授予「辅助功能」与「自动化」权限。"
