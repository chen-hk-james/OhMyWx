#!/bin/bash
# 聊天助手启动器：检查依赖 → 启动 bridge → 打开页面
DIR="$(cd "$(dirname "$0")" && pwd)"

# 1. wx-cli server 必须在跑
if ! curl -s --max-time 2 http://127.0.0.1:9200/api/v1/health >/dev/null; then
  echo "wx-cli server 未启动，先跑: $DIR/wx-gui.sh 或 wx-cli server run --port 9200"
  exit 1
fi

# 2. bridge 没在跑就拉起
if ! curl -s --max-time 2 http://127.0.0.1:9300/api/config >/dev/null; then
  echo "启动 wx-assistant bridge (9300)…"
  nohup /usr/bin/python3 -I "$DIR/wx-assistant.py" >/tmp/wx-assistant.log 2>&1 &
  for i in $(seq 1 10); do
    sleep 1
    curl -s --max-time 1 http://127.0.0.1:9300/api/config >/dev/null && break
  done
  curl -s --max-time 2 http://127.0.0.1:9300/api/config >/dev/null || { echo "bridge 启动失败，看 /tmp/wx-assistant.log"; exit 1; }
fi

open "http://127.0.0.1:9300/"
echo "聊天助手已打开。首次使用请先在 ⚙ 设置里填 API Key。"
