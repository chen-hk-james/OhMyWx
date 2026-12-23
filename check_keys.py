#!/usr/bin/env python3
"""检查微信数据库密钥覆盖率：比对磁盘上所有 .db 的盐值与 keys.toml 已存密钥。
新分片库（如 message_8.db）出现时盐值不在 keys.toml 里，本脚本会报出来。
账号目录自动识别（xwechat_files 下所有含 db_storage 的目录），多账号分别统计。

用法: python3 check_keys.py
退出码: 0=全覆盖  1=有缺失  2=keys.toml 不存在或找不到账号目录
"""
import os
import re
import sys

XWECHAT_FILES = os.path.expanduser(
    "~/Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files")
KEYS = os.path.expanduser("~/Library/Application Support/wx-cli/config/keys.toml")
PAGE_SIZE = 4096


def find_accounts():
    """xwechat_files 下所有含 db_storage 的目录 → [(account_id, root)]"""
    out = []
    if not os.path.isdir(XWECHAT_FILES):
        return out
    for name in sorted(os.listdir(XWECHAT_FILES)):
        root = os.path.join(XWECHAT_FILES, name)
        if os.path.isdir(root) and os.path.isdir(os.path.join(root, "db_storage")):
            out.append((name, root))
    return out


def scan_account(root, stored):
    total, missing = 0, []
    db_storage = os.path.join(root, "db_storage")
    for dirpath, dirnames, names in os.walk(db_storage):
        dirnames[:] = [d for d in dirnames if not d.endswith(".factory")]
        for name in names:
            if not name.endswith(".db"):
                continue
            path = os.path.join(dirpath, name)
            if os.path.getsize(path) < PAGE_SIZE:
                continue
            total += 1
            with open(path, "rb") as f:
                salt = f.read(16).hex()
            if salt not in stored:
                missing.append(os.path.relpath(path, root))
    return total, missing


def main():
    if not os.path.exists(KEYS):
        print(f"[check] keys.toml 不存在: {KEYS} —— 需要跑 recapture_keys.sh")
        return 2
    stored = set(re.findall(r'salt = "([0-9a-f]{32})"', open(KEYS).read()))

    accounts = find_accounts()
    if not accounts:
        print(f"[check] 找不到微信账号目录: {XWECHAT_FILES}")
        return 2

    any_missing = False
    for account, root in accounts:
        total, missing = scan_account(root, stored)
        print(f"[check] [{account}] 数据库 {total} 个，已覆盖 {total - len(missing)} 个")
        if missing:
            any_missing = True
            print(f"[check] 缺失密钥的库（通常是新分片）:")
            for m in missing:
                print(f"  - {m}")
    if any_missing:
        print("[check] 跑 recapture_keys.sh 重抓即可")
        return 1
    print("[check] 全覆盖，密钥状态健康")
    return 0


if __name__ == "__main__":
    sys.exit(main())
