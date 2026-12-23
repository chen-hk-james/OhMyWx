#!/bin/bash
# 重启 OhMyWx。
# wx-cli 是独立 LaunchAgent 常驻服务（install_wxcli.sh 安装），重启 App 不动它——
# 这正是解耦的意义：App 随便重启/重构建，服务一直在，TCC 授权一直有效。
# bridge(9300) 仍是 App 拉起的子进程，pkill 主进程带不走它（SIGTERM 不走
# applicationWillTerminate），孤儿进程从旧包路径运行会干扰 TCC，所以连它一起停。
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"

pkill -x OhMyWx 2>/dev/null
pkill -x WeChatDesk 2>/dev/null   # 兼容更名前的旧进程
lsof -ti :9300 | xargs kill 2>/dev/null
sleep 1
open "$DIR/dist/OhMyWx.app"
echo "restarted. (wx-cli 服务保持运行：http://127.0.0.1:9200)"
