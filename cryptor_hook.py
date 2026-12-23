#!/usr/bin/env python3
"""Attach to a running (ad-hoc signed) WeChat and capture SQLCipher page keys
by hooking CommonCrypto entry points. Every encrypted page read passes the raw
AES key through CCCryptorCreate*/CCCrypt; candidates are verified locally
against DB page-1 HMAC, so only real keys are kept.

Usage:
  PYTHONPATH=$(/usr/bin/lldb -P) python3 cryptor_hook.py \
      --pid <pid> --root .../xwechat_files/<wxid> --out /tmp/wxkeys.json [--timeout 180]
"""
import argparse
import hashlib
import hmac
import json
import os
import sys
import time

import lldb

PAGE_SIZE = 4096
SALT_SIZE = 16
KEY_SIZE = 32
HMAC_SIZE = 64

HOOK_SYMBOLS = ["CCCryptorCreateWithMode", "CCCryptorCreate", "CCCrypt", "CCHmac", "CCKeyDerivationPBKDF"]

KDF_ITER = 256000


def build_db_maps(root):
    dbs = []
    db_storage = os.path.join(root, "db_storage")
    for dirpath, dirnames, names in os.walk(db_storage):
        dirnames[:] = [d for d in dirnames if not d.endswith(".factory")]
        for name in names:
            if not name.endswith(".db"):
                continue
            path = os.path.join(dirpath, name)
            if os.path.getsize(path) < PAGE_SIZE:
                continue
            with open(path, "rb") as f:
                page1 = f.read(PAGE_SIZE)
            rel = os.path.relpath(path, root)
            dbs.append({"rel": rel, "page1": page1, "salt": page1[:SALT_SIZE]})
    return dbs


def verify_enc_key(enc_key, page1):
    salt = page1[:SALT_SIZE]
    macsalt = bytes([b ^ 0x3A for b in salt])
    mac_key = hashlib.pbkdf2_hmac("sha512", enc_key, macsalt, 2, KEY_SIZE)
    body = page1[SALT_SIZE:PAGE_SIZE - HMAC_SIZE] + (1).to_bytes(4, "little")
    digest = hmac.new(mac_key, body, hashlib.sha512).digest()
    return hmac.compare_digest(digest, page1[PAGE_SIZE - HMAC_SIZE:PAGE_SIZE])


def verify_mac_key(mac_key, page1):
    body = page1[SALT_SIZE:PAGE_SIZE - HMAC_SIZE] + (1).to_bytes(4, "little")
    digest = hmac.new(mac_key, body, hashlib.sha512).digest()
    return hmac.compare_digest(digest, page1[PAGE_SIZE - HMAC_SIZE:PAGE_SIZE])


def read_mem(process, addr, size):
    err = lldb.SBError()
    data = process.ReadMemory(addr, size, err)
    if not err.Success() or len(data) != size:
        return b""
    return bytes(data)


def reg_u(frame, name):
    return frame.FindRegister(name).GetValueAsUnsigned()


def hook_regs(fn):
    """(key_reg, keylen_reg) for arm64 calling convention, by callee name."""
    if "CCKeyDerivationPBKDF" in fn:
        return "PBKDF", None
    if "CCCryptorCreateWithMode" in fn:
        return "x5", "x6"
    if "CCCryptorCreate" in fn:
        return "x4", "x5"
    if "CCHmac" in fn:
        return "x1", "x2"
    if "CCCrypt" in fn:
        return "x3", "x4"
    return None, None


def handle_pbkdf(state, frame):
    # CCKeyDerivationPBKDF(alg, password, passwordLen, salt, saltLen, prf, rounds, dk, dkLen)
    password_len = reg_u(frame, "x2")
    rounds = reg_u(frame, "x6")
    state["counters"]["pbkdf"] = state["counters"].get("pbkdf", 0) + 1
    if rounds != KDF_ITER or password_len != KEY_SIZE:
        return
    password = read_mem(state["process"], reg_u(frame, "x1"), KEY_SIZE)
    if len(password) != KEY_SIZE or password in state["tried_master"]:
        return
    state["tried_master"].add(password)
    state["counters"]["master_candidates"] = state["counters"].get("master_candidates", 0) + 1
    # salt-agnostic: derive per-DB keys from this master candidate and verify
    for db in state["dbs"]:
        if db["rel"] in state["found"]:
            continue
        enc_key = hashlib.pbkdf2_hmac("sha512", password, db["salt"], KDF_ITER, KEY_SIZE)
        if verify_enc_key(enc_key, db["page1"]):
            state["found"][db["rel"]] = {"key_hex": enc_key.hex(), "salt_hex": db["salt"].hex(), "mode": "password"}
            print(f"[hook] FOUND via master for {db['rel']} ({len(state['found'])}/{len(state['dbs'])})", flush=True)
            write_result(state)


def write_result(state):
    result = {"found_count": len(state["found"]), "results": state["found"]}
    tmp = state["out"] + ".tmp"
    with open(tmp, "w") as f:
        json.dump(result, f, indent=2)
    os.replace(tmp, state["out"])
    os.chmod(state["out"], 0o600)


def handle_candidate(state, cand):
    if cand in state["tried"]:
        return
    state["tried"].add(cand)
    state["counters"]["candidates"] += 1
    for db in state["dbs"]:
        if db["rel"] in state["found"]:
            continue
        if verify_enc_key(cand, db["page1"]):
            state["found"][db["rel"]] = {"key_hex": cand.hex(), "salt_hex": db["salt"].hex(), "mode": "enc_key"}
            print(f"[hook] FOUND enc_key for {db['rel']} ({len(state['found'])}/{len(state['dbs'])})", flush=True)
            write_result(state)
        elif verify_mac_key(cand, db["page1"]):
            state["found"][db["rel"]] = {"key_hex": cand.hex(), "salt_hex": db["salt"].hex(), "mode": "mac_key_only"}
            print(f"[hook] found mac_key for {db['rel']} (not sufficient alone)", flush=True)
            write_result(state)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pid", type=int)
    ap.add_argument("--exe", help="launch this executable under the debugger instead of attaching")
    ap.add_argument("--child-home", default="", help="HOME/CFFIXED_USER_HOME for --exe launch")
    ap.add_argument("--root", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--timeout", type=float, default=180)
    args = ap.parse_args()

    dbs = build_db_maps(args.root)
    print(f"[hook] {len(dbs)} DBs loaded from {args.root}", flush=True)

    debugger = lldb.SBDebugger.Create()
    debugger.SetAsync(True)
    listener = debugger.GetListener()

    if args.exe:
        target = debugger.CreateTarget(args.exe)
        if not target.IsValid():
            print("[hook] invalid target", flush=True)
            sys.exit(2)
        launch_info = lldb.SBLaunchInfo([])
        if args.child_home:
            launch_info.SetEnvironmentEntries(
                ["HOME=" + args.child_home, "CFFIXED_USER_HOME=" + args.child_home], True)
        process = target.Launch(launch_info, lldb.SBError())
        if not process.IsValid():
            print("[hook] launch failed", flush=True)
            sys.exit(2)
        print(f"[hook] launched pid {process.GetProcessID()}", flush=True)
    else:
        target = debugger.CreateTarget("")
        err = lldb.SBError()
        process = target.AttachToProcessWithID(listener, args.pid, err)
        if not err.Success():
            print(f"[hook] attach failed: {err.GetCString()}", flush=True)
            sys.exit(2)
        print(f"[hook] attached to pid {args.pid}", flush=True)

    resolved = 0
    for sym in HOOK_SYMBOLS:
        bp = target.BreakpointCreateByName(sym)
        # Pending is fine in launch mode: the breakpoint binds when dyld loads
        # libcommonCrypto after launch.
        n = bp.GetNumLocations() if bp.IsValid() else 0
        resolved += 1
        print(f"[hook] breakpoint on {sym} ({n} loc{' , pending' if n == 0 else ''})", flush=True)

    state = {"process": process, "dbs": dbs, "found": {}, "tried": set(),
             "tried_master": set(),
             "counters": {"hits": 0, "candidates": 0}, "out": args.out}

    deadline = time.time() + args.timeout
    event = lldb.SBEvent()
    last_report = time.time()
    process.Continue()
    try:
        while time.time() < deadline:
            if len(state["found"]) == len(dbs):
                break
            if not listener.WaitForEvent(1, event):
                if time.time() - last_report > 20:
                    c = state["counters"]
                    print(f"[hook] ... hits={c['hits']} candidates={c['candidates']} found={len(state['found'])}/{len(dbs)}", flush=True)
                    last_report = time.time()
                continue
            if not lldb.SBProcess.EventIsProcessEvent(event):
                continue
            st = lldb.SBProcess.GetStateFromEvent(event)
            if st in (lldb.eStateExited, lldb.eStateCrashed, lldb.eStateDetached):
                break
            if st != lldb.eStateStopped or lldb.SBProcess.GetRestartedFromEvent(event):
                continue
            for i in range(process.GetNumThreads()):
                thread = process.GetThreadAtIndex(i)
                if thread.GetStopReason() != lldb.eStopReasonBreakpoint:
                    continue
                frame = thread.GetFrameAtIndex(0)
                fn = frame.GetFunctionName() or ""
                keyreg, lenreg = hook_regs(fn)
                if not keyreg:
                    continue
                state["counters"]["hits"] += 1
                if keyreg == "PBKDF":
                    handle_pbkdf(state, frame)
                    continue
                key_len = reg_u(frame, lenreg)
                if key_len != KEY_SIZE:
                    continue
                cand = read_mem(process, reg_u(frame, keyreg), KEY_SIZE)
                if len(cand) == KEY_SIZE:
                    handle_candidate(state, cand)
            process.Continue()
    finally:
        write_result(state)
        try:
            process.Detach()
        except Exception:
            pass
        c = state["counters"]
        print(f"[hook] done: hits={c['hits']} candidates={c['candidates']} found={len(state['found'])}/{len(dbs)}", flush=True)


if __name__ == "__main__":
    main()
