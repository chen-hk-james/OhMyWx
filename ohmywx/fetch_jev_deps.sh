#!/bin/bash
# 拉取 jev 内置语音意图判别所需资源：
#   vendor/  纯 Python 依赖（onnxruntime/numpy/tokenizers/protobuf 的 py3.9 wheel 解包，~90MB）
#   jev/     bge-small-zh-v1.5 int8 ONNX + tokenizer（~24MB，HF Xenova 导出；魔搭无对应 ONNX 版，HF 直连实测可用）
# 一键安装管线在打包前调用本脚本即可（build_app.sh 会把两者拷进 app Resources）。
set -euo pipefail
SRC="$(cd "$(dirname "$0")/.." && pwd)"
cd "$SRC"

echo "== 下载 py3.9 wheels =="
WHEEL_DIR="$(mktemp -d "${TMPDIR:-/tmp}/jev-wheels.XXXX")"
/usr/bin/python3 -m pip download onnxruntime tokenizers protobuf "numpy>=2,<2.3" \
  --only-binary=:all: --no-deps -d "$WHEEL_DIR" -q -i https://pypi.org/simple
mkdir -p vendor
for w in "$WHEEL_DIR"/*.whl; do
  unzip -q -o "$w" -d vendor
done

echo "== 下载 bge-small-zh-v1.5 ONNX =="
mkdir -p jev
curl -fL --retry 3 -o jev/model_int8.onnx \
  "https://huggingface.co/Xenova/bge-small-zh-v1.5/resolve/main/onnx/model_int8.onnx"
curl -fL --retry 3 -o jev/tokenizer.json \
  "https://huggingface.co/Xenova/bge-small-zh-v1.5/resolve/main/tokenizer.json"
# protos.json 已在仓库中（原型句/阈值，误判样本积累后手工维护）

echo "完成：vendor/ + jev/ 已就绪（wheel 临时目录 $WHEEL_DIR 可手动清理）"
