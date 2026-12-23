#!/bin/bash
# wx-cli GUI 启动器：server 没起就拉起，然后打开浏览器界面
# 用法: bash wx-gui.sh    （以后就用这一条）
DIR="$(cd "$(dirname "$0")" && pwd)"
WXCLI="$DIR/wx-cli/target/release/wx-cli"
PORT=9200
URL="http://127.0.0.1:$PORT"

if curl -s --max-time 2 "$URL/api/v1/health" >/dev/null; then
  echo "server 已在运行 ($URL)"
else
  echo "启动 wx-cli server ($PORT)…"
  "$WXCLI" server run --port "$PORT" >/tmp/wx-cli-server.log 2>&1 &
  for i in $(seq 1 15); do
    sleep 1
    curl -s --max-time 1 "$URL/api/v1/health" >/dev/null && break
  done
  curl -s --max-time 2 "$URL/api/v1/health" >/dev/null || { echo "server 启动失败，看 /tmp/wx-cli-server.log"; exit 1; }
fi
open "$DIR/wx-gui.html"
echo "GUI 已在浏览器打开。关闭浏览器标签即退出 GUI；server 继续后台运行。"
