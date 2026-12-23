#!/bin/bash
# 安装 wx-cli 为独立常驻服务（LaunchAgent），与 OhMyWx.app 解耦。
#
# 为什么独立：wx-cli 内嵌在 App 里时，它读微信数据库的 TCC 权限账记在 App 头上，
# App 每次重新构建哈希都变 → 授权失效 → 反复弹「想访问其他App的数据」。
# 独立安装后由 launchd 拉起，权限记在 wx-cli 自己头上：二进制不变，授权一次永久有效。
#
# 用法：
#   开发机：  ./install_wxcli.sh          （二进制取自 cargo target/release）
#   分发包：  和 wx-cli 二进制放同一目录运行（二进制取自脚本旁边）
set -euo pipefail

LABEL="com.james.wx-cli"
INSTALL_DIR="$HOME/Library/Application Support/wx-cli"
BIN="$INSTALL_DIR/wx-cli"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
UID_NUM="$(id -u)"
DIR="$(cd "$(dirname "$0")" && pwd)"

# 二进制来源：优先脚本同目录（分发包形态），否则开发机 cargo 产物
SRC_BIN=""
for c in "$DIR/wx-cli" "$DIR/../wx-cli/target/release/wx-cli"; do
  [ -x "$c" ] && SRC_BIN="$c" && break
done
[ -n "$SRC_BIN" ] || { echo "错误：找不到 wx-cli 二进制（脚本同目录或 cargo target/release）"; exit 1; }

mkdir -p "$INSTALL_DIR" "$HOME/Library/LaunchAgents"

# 1. 先拷到本地磁盘再处理：DMG 是只读的，在 DMG 上 xattr -d 会静默失败，
#    直接执行 DMG 里带隔离属性的未公证二进制会被 Gatekeeper 立即 Killed: 9
# 若源文件与目标已是同一文件（如从本地暂存目录直接运行）则跳过拷贝
if [ ! "$SRC_BIN" -ef "$BIN" ]; then
  cp "$SRC_BIN" "$BIN"
fi
chmod +x "$BIN"
xattr -dr com.apple.quarantine "$INSTALL_DIR" 2>/dev/null || true

# 2. 用稳定证书签名：TCC 授权按「证书」记而不是按二进制哈希记，以后升级 wx-cli 授权不失效
# 目标机器无自签名证书时重签 ad-hoc，确保跨机器签名有效
SIGNED=0
for cert in "WeChatDesk Dev" "OhMyWx Dev"; do
  if security find-identity -v -p codesigning 2>/dev/null | grep -q "$cert"; then
    codesign --force --sign "$cert" "$BIN" 2>/dev/null && SIGNED=1 && break
  fi
done
if [ "$SIGNED" -eq 0 ]; then
  codesign --force --sign - "$BIN"
fi

# 3. 收掉旧实例（用本地副本，绝不直接执行 DMG 里的二进制），再卸载旧 LaunchAgent（幂等）
"$BIN" server stop --server-url http://127.0.0.1:9200 2>/dev/null || true
launchctl bootout "gui/$UID_NUM/$LABEL" 2>/dev/null || true

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$BIN</string>
    <string>server</string>
    <string>run</string>
    <string>--port</string>
    <string>9200</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><false/>
  <key>StandardOutPath</key><string>/tmp/wx-cli-launchd.log</string>
  <key>StandardErrorPath</key><string>/tmp/wx-cli-launchd.log</string>
</dict>
</plist>
EOF

launchctl bootstrap "gui/$UID_NUM" "$PLIST"

# ── 版本校验 ────────────────────────────────────────────────────────────────
# 本脚本预期安装的 wx-cli 版本。发布新 dmg 前同步改这里；不一致只告警不阻断，
# 因为开发机上常装的是本地 cargo 产物。
EXPECT_WXCLI_VERSION="0.7.5"

# 磁盘上这份二进制的版本串。去掉 clap 的程序名前缀后与 health 的 cli_version 同格式，
# 可整串精确比对——不去正则刮内部结构，二进制换了或进程没重启都逃不过。
LOCAL_VERSION_STR="$("$BIN" --version 2>/dev/null | sed 's/^[^ ]* //' | head -n 1)"
LOCAL_WXCLI_VERSION="$(printf '%s' "$LOCAL_VERSION_STR" | awk '{print $1}')"

if [ -n "$LOCAL_WXCLI_VERSION" ] && [ "$LOCAL_WXCLI_VERSION" != "$EXPECT_WXCLI_VERSION" ]; then
  echo "⚠️  版本不匹配：预期 wx-cli ${EXPECT_WXCLI_VERSION}，实际 ${LOCAL_WXCLI_VERSION}。"
  echo "    App 按最低版本要求提示，建议重跑本脚本装配套版本。"
fi

# 在跑的服务必须与刚装的二进制是同一次构建，否则 App 连上的是旧进程：接口按老代码跑，
# 而版本串看着一样（真实踩过：二进制换了、服务没重启，界面显示名一直不更新）。
check_running_build() {
  local health run_ver
  health="$(curl -s -m 3 http://127.0.0.1:9200/api/v1/health 2>/dev/null)"
  [ -n "$health" ] || return 0
  run_ver="$(printf '%s' "$health" | sed -n 's/.*"cli_version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
  local run_id
  run_id="$(printf '%s' "$health" | sed -n 's/.*"build_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
  echo "运行中的服务：${run_ver:-版本未知}${run_id:+（build ${run_id}）}"
  if [ -n "$LOCAL_VERSION_STR" ] && [ "$run_ver" != "$LOCAL_VERSION_STR" ]; then
    echo "⚠️  在跑的服务是「${run_ver:-未知}」，刚安装的是「${LOCAL_VERSION_STR}」—— 服务没加载新二进制。"
    echo "    执行：\"$BIN\" server restart"
  fi
}

echo "已安装并启动：$BIN"
echo "本地二进制：${LOCAL_VERSION_STR:-版本未知}"
# 自动在 Finder 中选中 wx-cli 并打开完全磁盘访问页，用户直接拖入列表即可（无需在隐藏目录里手动找）
echo "正在打开 Finder 与「完全磁盘访问权限」设置页：请把 Finder 中选中的 wx-cli 拖进列表并打开开关。"
open -R "$BIN" 2>/dev/null || true
open "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles" 2>/dev/null || true

# 首次安装时密钥尚未抓取，wx-cli 会因 no key 暂时退出，由 setup_ohmywx.sh 抓完密钥后重启
if [ "${SKIP_HEALTH_CHECK:-0}" = "1" ]; then
  echo "已跳过服务健康检查（下一步抓取数据库密钥后会自动重启服务）。"
  exit 0
fi

echo "等待服务就绪（冷启动要解密消息数据库，约 10-30 秒）…"
for i in $(seq 1 60); do
  if curl -s -m 2 http://127.0.0.1:9200/api/v1/health >/dev/null 2>&1; then
    echo "wx-cli 服务就绪 ✓（登录后自动启动，App 退出不影响它）"
    check_running_build
    echo
    echo "若系统弹出「wx-cli 想访问其他App的数据」：点允许（只弹这一次）。"
    echo "想彻底不弹：把刚才 Finder 中选中的 wx-cli 拖进 系统设置 → 隐私与安全性 → 完全磁盘访问权限，并打开开关（${BIN}）"
    exit 0
  fi
  sleep 1
done
echo "服务 60 秒内未就绪，看日志：/tmp/wx-cli-launchd.log 和 ~/Library/Logs/wx-cli/server/stderr.log"
exit 1
