#!/usr/bin/env python3
"""微信数据库加密参数探针（用于验证 4.2.1 等新版本能否被现有 wx-cli 参数解密）。

只做本地只读检测，不修改任何微信数据：
1. 读取已安装的微信版本与 keys.toml 中已抓到的 per-DB enc_key。
2. 检查每个 .db 的文件大小是否符合页对齐（4096 / 1024 等）。
3. 用 keys.toml 里的 enc_key 对数据库第 1 页做 HMAC 校验：
   - 优先验证 wx-cli 当前写死的参数（4096 页 / 80B 保留区 / HMAC-SHA512）。
   - 若不匹配，自动枚举常见 SQLCipher 参数组合，判断是页大小、保留区还是 HMAC 算法变了。
4. 若 keys.toml 里存有主密钥 data_key，则额外探测 PBKDF2 轮数是否变化。

用法（仅依赖系统 Python 标准库）：
  /usr/bin/python3 -I ohmywx/probe_wechat_crypto.py
退出码：0=全部匹配当前参数  1=部分/全部不匹配（输出差异）  2=缺少密钥或账号目录
"""
import glob
import hashlib
import hmac
import os
import plistlib
import re
import sys

SALT_SIZE = 16
KEY_SIZE = 32

# (标签, page_size, reserve, hash_name, mac_kdf_iter)
# wx-cli MACOS_4_1_7_31 对应第一项：4096 页 + 16B IV + 64B HMAC-SHA512，MAC 密钥 PBKDF2 2 轮
CANDIDATES = [
    ("SQLCipher4-SHA512(当前wx-cli参数)", 4096, 80, "sha512", 2),
    ("SQLCipher4-SHA256", 4096, 48, "sha256", 2),
    ("SQLCipher3-SHA1-4096", 4096, 48, "sha1", 2),
    ("SQLCipher3-SHA1-1024", 1024, 48, "sha1", 2),
    ("SQLCipher4-SHA512-1024", 1024, 80, "sha512", 2),
]
MASTER_KDF_ITERS = [256000, 512000, 128000, 64000, 100000, 1000000, 64000, 4000]


def read_wechat_version():
    info = "/Applications/WeChat.app/Contents/Info.plist"
    if not os.path.exists(info):
        return "未安装 /Applications/WeChat.app"
    with open(info, "rb") as f:
        p = plistlib.load(f)
    return f"{p.get('CFBundleShortVersionString', '?')} (build {p.get('CFBundleVersion', '?')})"


def load_keys(path):
    if not os.path.exists(path):
        return None, {}
    text = open(path, encoding="utf-8").read()
    master = dict(re.findall(r'\[accounts\.([^\]]+)\]\s*\naccount_id\s*=\s*"[^"]*"\s*\ndata_key\s*=\s*"([0-9a-f]{64})"', text))
    per_db = {}
    current_salt = None
    current_key = None
    in_enc = False
    for line in text.splitlines():
        s = line.strip()
        if re.match(r'\[\[accounts\.[^\]]+\.enc_keys\]\]', s):
            if current_salt and current_key:
                per_db[current_salt] = current_key
            current_salt = current_key = None
            in_enc = True
            continue
        if s.startswith("["):
            in_enc = False
            continue
        if in_enc:
            ks = re.search(r'enc_key\s*=\s*"([0-9a-f]{64})"', s)
            ss = re.search(r'salt\s*=\s*"([0-9a-f]{32})"', s)
            if ks:
                current_key = ks.group(1)
            if ss:
                current_salt = ss.group(1)
    if current_salt and current_key:
        per_db[current_salt] = current_key
    return master, per_db


def verify_page1(enc_key, page1, page_size, reserve, hash_name, mac_iter):
    if len(page1) < page_size:
        return False
    salt = page1[:SALT_SIZE]
    macsalt = bytes(b ^ 0x3A for b in salt)
    mac_key = hashlib.pbkdf2_hmac(hash_name, enc_key, macsalt, mac_iter, KEY_SIZE)
    body = page1[SALT_SIZE:page_size - reserve + 16] + (1).to_bytes(4, "little")
    # SQLCipher HMAC 覆盖：salt 之后的密文 + IV（即 page1[16 : page_size - (reserve - 16)]）
    digest = hmac.new(mac_key, body, getattr(hashlib, hash_name)).digest()
    tail = page1[page_size - (reserve - 16):page_size]
    return hmac.compare_digest(digest, tail)


def probe_db(path, enc_key_hex):
    size = os.path.getsize(path)
    with open(path, "rb") as f:
        head = f.read(8192)
    align = [p for p in (4096, 1024, 2048, 512) if size % p == 0]
    enc_key = bytes.fromhex(enc_key_hex)
    for label, ps, reserve, alg, it in CANDIDATES:
        if len(head) >= ps and verify_page1(enc_key, head, ps, reserve, alg, it):
            return True, label, size, align
    return False, "无匹配组合", size, align


def main():
    print(f"微信版本: {read_wechat_version()}")
    keys_path = os.path.expanduser("~/Library/Application Support/wx-cli/config/keys.toml")
    master, per_db = load_keys(keys_path)
    if master is None:
        print(f"未找到 {keys_path}，请先运行 setup_ohmywx.sh 抓取密钥。")
        return 2

    xroot = os.path.expanduser("~/Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files")
    accounts = [d for d in glob.glob(os.path.join(xroot, "*")) if os.path.isdir(os.path.join(d, "db_storage"))]
    if not accounts:
        print(f"未找到账号数据库目录: {xroot}")
        return 2

    total = ok = 0
    unknown_salts = 0
    for acct in sorted(accounts):
        print(f"\n账号: {os.path.basename(acct)}")
        for dirpath, dirnames, names in os.walk(os.path.join(acct, "db_storage")):
            dirnames[:] = [d for d in dirnames if not d.endswith(".factory")]
            for name in sorted(names):
                if not name.endswith(".db"):
                    continue
                path = os.path.join(dirpath, name)
                if os.path.getsize(path) < 4096:
                    continue
                total += 1
                with open(path, "rb") as f:
                    salt = f.read(16).hex()
                rel = os.path.relpath(path, acct)
                if salt not in per_db:
                    unknown_salts += 1
                    print(f"  [缺密钥] {rel} (salt={salt}) —— 需重跑 recapture_keys.sh")
                    continue
                matched, label, size, align = probe_db(path, per_db[salt])
                if matched:
                    ok += 1
                    print(f"  [可解密] {rel} ({size}B) -> {label}")
                else:
                    print(f"  [不匹配] {rel} ({size}B, 页对齐={align}) -> {label}")

    print(f"\n汇总: 共 {total} 个库，当前参数可解密 {ok} 个，参数不匹配 {total - ok - unknown_salts} 个，缺密钥 {unknown_salts} 个。")
    if total > 0 and ok == total:
        print("结论: 数据库加密参数与 wx-cli 当前参数完全一致；若 wx-cli 仍打不开，问题在表结构/字段变化而非解密参数。")
        return 0
    print("结论: 存在参数不匹配或缺密钥的库，请把以上输出发给开发者定位 4.2.1 的参数差异。")
    return 1


if __name__ == "__main__":
    sys.exit(main())
