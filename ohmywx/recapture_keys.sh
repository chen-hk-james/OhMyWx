#!/bin/bash
# 一键重抓微信数据库密钥（OhMyWx.app 打包版）
# 与 wx-cli-research/recapture_keys.sh 同源，差异：
#   1. wx-cli 二进制取自独立服务安装目录（App 不内嵌 wx-cli，避免 TCC 授权记到 App 头上）
#   2. SKIP_SERVER_RESTART=1 时跳过 server 重启（由 OhMyWx 应用托管）
# 前置条件（只需一次性，缺失时脚本会提示）：
#   1. ~/Library/Application Support/wx-mcp/WeChat-shadow.app   （先运行 setup_ohmywx.sh 自动创建）
#   2. 官方微信已登录（本脚本不动官方微信）
#
# 流程：退出影子 → 刷新 APFS 克隆到影子真实路径 → lldb 启动影子抓密钥
#       → 用户手机确认/扫码 → 42+ 密钥全部命中 → 重写 keys.toml → (重启 server) → 验证
#
# 注意：影子与官方微信同设备身份，影子登录后官方微信会被顶下线，属正常现象；
#       抓完脚本会杀掉影子，重开官方微信即可。
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"        # Resources/scripts/
RES="$(cd "$DIR/.." && pwd)"                # Resources/
SHADOW_APP="$HOME/Library/Application Support/wx-mcp/WeChat-shadow.app/Contents/MacOS/WeChat"
SHADOW_HOME="$HOME/Library/Containers/wx-mcp/WeChat-shadow-home"
OFFICIAL_DOCS="$HOME/Library/Containers/com.tencent.xinWeChat/Data/Documents"
DOCS_REL="Library/Containers/com.tencent.xinWeChat/Data/Documents"
SHADOW_DOCS="$SHADOW_HOME/$DOCS_REL"
OFFICIAL_ACCOUNT_DIR="$OFFICIAL_DOCS/xwechat_files"
KEYS_JSON="/tmp/wxkeys.json"
KEYS_TOML="$HOME/Library/Application Support/wx-cli/config/keys.toml"
WXCLI="$HOME/Library/Application Support/wx-cli/wx-cli"
PORT=9200
TIMEOUT=420

# --- 自动识别账号（xwechat_files 下最新活动的含 db_storage 目录）---
ACCOUNT=""
for d in "$OFFICIAL_ACCOUNT_DIR"/*/; do
  [ -d "${d}db_storage" ] || continue
  if [ -z "$ACCOUNT" ] || [ "$d" -nt "$OFFICIAL_ACCOUNT_DIR/$ACCOUNT" ]; then
    ACCOUNT="$(basename "$d")"
  fi
done
[ -n "$ACCOUNT" ] || { echo "找不到微信账号目录: $OFFICIAL_ACCOUNT_DIR 下无 db_storage"; exit 1; }
echo "识别到账号: $ACCOUNT"

# --- 自动识别微信版本（写进 keys.toml 元数据）---
WECHAT_VER="$(defaults read /Applications/WeChat.app/Contents/Info.plist CFBundleShortVersionString 2>/dev/null || echo unknown)"
echo "微信版本: $WECHAT_VER"

step() { echo; echo "== $* =="; }

# --- 前置检查 ---
[ -x "$SHADOW_APP" ] || { echo "缺少影子 app: ${SHADOW_APP}（请先运行安装包内 wx-cli服务安装/setup_ohmywx.sh 创建）"; exit 1; }
[ -x "$WXCLI" ] || { echo "缺少 wx-cli 二进制: $WXCLI"; exit 1; }
[ -d "$OFFICIAL_ACCOUNT_DIR/$ACCOUNT" ] || { echo "缺少官方账号目录: $OFFICIAL_ACCOUNT_DIR/$ACCOUNT"; exit 1; }

step "1/6 退出影子进程（不动官方微信）"
pkill -f "wx-mcp/WeChat-shadow.app" 2>/dev/null && sleep 2 || echo "  影子未在运行"

step "2/6 刷新数据克隆（官方 Documents → 影子真实路径）"
# 关键坑：沙盒重映射后影子真正读写的是 SHADOW_DOCS，wxkey 自己克隆的位置它看不到。
TS="$(date +%Y%m%d-%H%M%S)"
if [ -d "$SHADOW_DOCS" ]; then
    echo "  旧克隆挪为备份: ${SHADOW_DOCS}.bak-${TS}（确认无误后可手动删除）"
    mv "$SHADOW_DOCS" "${SHADOW_DOCS}.bak-$TS"
fi
mkdir -p "$SHADOW_DOCS"
# APFS 克隆（CoW，不占双倍空间）；排除运行时缓存/日志/插件（app_data 高达数 GB 且被微信实时改写，会导致 rsync 报 Interrupted system call）
rsync -a --exclude='app_data' --exclude='cacheDir' --exclude='Caches' \
      --exclude='app_data\confsdk' \
      "$OFFICIAL_DOCS/" "$SHADOW_DOCS/"
echo "  克隆完成"

step "3/6 启动影子并挂 LLDB 密钥钩子"
echo "  >>> 接下来影子微信会弹出登录界面，请在手机上确认登录（或扫码） <<<"
echo "  >>> 看到完整聊天列表即成功，脚本会自动完成其余步骤 <<<"
rm -f "$KEYS_JSON"
PYTHONPATH=$(/usr/bin/lldb -P) /usr/bin/python3 "$DIR/cryptor_hook.py" \
    --exe "$SHADOW_APP" \
    --child-home "$SHADOW_HOME" \
    --root "$OFFICIAL_ACCOUNT_DIR/$ACCOUNT" \
    --out "$KEYS_JSON" \
    --timeout "$TIMEOUT" || true

FOUND=$(/usr/bin/python3 -I -c "import json;print(json.load(open('$KEYS_JSON'))['found_count'])" 2>/dev/null || echo 0)
TOTAL=$(find "$OFFICIAL_ACCOUNT_DIR/$ACCOUNT/db_storage" -name '*.db' -not -path '*.factory*' -size +4095c | wc -l | tr -d ' ')
echo "  抓到 $FOUND / $TOTAL 个库密钥"
if [ "$FOUND" -lt "$TOTAL" ]; then
    echo "未抓全（可能需要更长时间或手机确认），可重跑本脚本"
    exit 1
fi

step "4/6 写入 keys.toml"
/usr/bin/python3 -I - "$KEYS_JSON" "$KEYS_TOML" "$ACCOUNT" "$WECHAT_VER" <<'EOF'
import json, os, sys, datetime
src, dst, account, version = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
data = json.load(open(src))["results"]
lines = [f'[accounts.{account}]', f'account_id = "{account}"',
         'data_key = ""',
         f'extracted_at = "{datetime.datetime.utcnow().strftime("%Y-%m-%dT%H:%M:%SZ")}"',
         f'wechat_version = "{version}"', '']
for rel, e in sorted(data.items()):
    lines += [f'[[accounts.{account}.enc_keys]]', f'enc_key = "{e["key_hex"]}"', f'salt = "{e["salt_hex"]}"', '']
os.makedirs(os.path.dirname(dst), exist_ok=True)
tmp = dst + ".tmp"
open(tmp, "w").write("\n".join(lines))
os.replace(tmp, dst)
os.chmod(dst, 0o600)
print(f"  写入 {len(data)} 个密钥 → {dst}")
EOF

# 抓完密钥务必结束影子微信（cryptor_hook 是 Detach 而非 Kill，影子残留会与官方微信抢同设备身份导致报「运行错误」）
pkill -f "wx-mcp/WeChat-shadow.app" 2>/dev/null || true

if [ "${SKIP_SERVER_RESTART:-0}" = "1" ]; then
    step "5/6 (已结束影子微信，跳过 server 重启，由 OhMyWx 应用负责)"
    step "6/6 完成"
    echo "密钥已更新。回到菜单栏 OhMyWx 图标查看。"
    exit 0
fi

step "5/6 重启 wx-cli server"
"$WXCLI" server stop --server-url "http://127.0.0.1:$PORT" 2>/dev/null || true
sleep 1
"$WXCLI" server run --port "$PORT" >/tmp/wx-cli-server.log 2>&1 &
sleep 3

step "6/6 验证"
"$WXCLI" sessions --server-url "http://127.0.0.1:$PORT" --limit 3 && echo && \
echo "完成：密钥已更新，wx-cli server 运行在 127.0.0.1:$PORT"
echo "提示：官方微信被顶下线的话，重开即可；影子备份目录 ${SHADOW_DOCS}.bak-* 可手动清理"
