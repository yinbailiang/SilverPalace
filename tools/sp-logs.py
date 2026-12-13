#!/usr/bin/env python3
"""白银之城 / HeSDK 日志解密工具。

日志格式：AES-256-CBC，前 16 字节为 IV，其余为密文（无 padding）。
密钥优先从启动器/游戏二进制中的 base64 字符串自动提取，并用真实日志验证。
"""

import argparse
import base64
import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

# 已知版本的内置兜底密钥（16 进制）。
KNOWN_KEYS = [
    "214a1b26a34224b5ea4667de66184a19a1850752ca3fc4f1aa2829c6e334dbf2",
]

# 密钥通常出现在这些字符串附近。
MARKERS = [
    b"HeSDKLogReport",
    b"com.happyelements.splaunchercn",
    b"getLogFiles",
    b"silverpalacelaunch",
]

B64_RE = re.compile(rb"[A-Za-z0-9+/]{43}=")
WINDOW = 256 * 1024
MAX_BIN_SIZE = 64 * 1024 * 1024


def eprint(*args):
    print(*args, file=sys.stderr, flush=True)


def resolve_root(arg):
    if arg:
        return Path(arg).expanduser().resolve()
    env = os.environ.get("SILVERPALACE_ROOT")
    if env:
        return Path(env).expanduser().resolve()
    cwd = Path.cwd()
    if (cwd / "flake.nix").is_file() and (cwd / "silver_palace").is_dir():
        return cwd.resolve()
    return (Path.home() / "Desktop/SilverPalace").resolve()


def find_log_dir(root):
    logs = root / "silver_palace" / "SilverPalace" / "Saved" / "Logs"
    # 游戏使用的目录名带一个拼写错误（elemets），两种都兼容。
    for name in ("com.happyelemets.sdk.logs", "com.happyelements.sdk.logs"):
        d = logs / name
        if d.is_dir():
            return d
    return logs / "com.happyelemets.sdk.logs"


def openssl_bin():
    p = shutil.which("openssl")
    if not p:
        eprint("错误: 找不到 openssl")
        sys.exit(2)
    return p


def decrypt_bytes(key, data):
    if len(data) <= 16:
        return b""
    iv, ct = data[:16], data[16:]
    ct = ct[: len(ct) // 16 * 16]
    if not ct:
        return b""
    r = subprocess.run(
        [
            openssl_bin(), "enc", "-d", "-aes-256-cbc",
            "-K", key.hex(), "-iv", iv.hex(), "-nopad",
        ],
        input=ct,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )
    return r.stdout if r.returncode == 0 else b""


def looks_plain(data):
    head = data[:512].replace(b"\x00", b"").lstrip()
    return head.startswith(b"{") or head.startswith(b"[")


def validate_key(key, sample):
    """用一段真实日志验证密钥。"""
    if looks_plain(sample):
        return True
    plain = decrypt_bytes(key, sample[: 16 + 8192]).replace(b"\x00", b"")
    if not plain:
        return False
    return (
        b'"clientTime"' in plain
        or b'"level"' in plain
        or plain.lstrip().startswith(b"{")
    )


def normalize_key(value):
    value = value.strip()
    if re.fullmatch(r"[0-9a-fA-F]{64}", value):
        return bytes.fromhex(value)
    try:
        raw = base64.b64decode(value, validate=True)
    except Exception:
        raise SystemExit("无效密钥：需要 64 位十六进制或 44 位 base64")
    if len(raw) != 32:
        raise SystemExit("无效密钥：解码后不是 32 字节")
    return raw


def key_candidates(root):
    """从二进制中提取 32 字节 base64 候选。"""
    launcher = root / "prefix" / "drive_c" / "Program Files" / "SilverPalaceLauncherCN"
    game = root / "silver_palace"

    priority = [
        "launchbase_dynamic.dll",
        "SilverPalaceMonitorCN.exe",
        "Uninstaller.exe",
        "SilverPalaceLauncherCN.exe",
    ]
    bins = []
    if launcher.is_dir():
        for name in priority:
            bins.extend(sorted(launcher.rglob(name)))
        for p in sorted(launcher.rglob("*")):
            if p.suffix.lower() in (".exe", ".dll") and p not in bins:
                bins.append(p)
    for rel in (
        "SilverPalaceClient.exe",
        "SilverPalace/Binaries/Win64/SilverPalaceClient-Win64-Shipping.exe",
    ):
        p = game / rel
        if p.is_file():
            bins.append(p)

    seen = set()
    for path in bins:
        try:
            if path.stat().st_size > MAX_BIN_SIZE:
                continue
            data = path.read_bytes()
        except OSError:
            continue

        offsets = []
        for marker in MARKERS:
            start = 0
            for _ in range(8):
                i = data.find(marker, start)
                if i < 0:
                    break
                offsets.append(i)
                start = i + 1

        spans = (
            [(max(0, o - WINDOW), min(len(data), o + WINDOW)) for o in offsets]
            if offsets
            else [(0, len(data))]
        )

        for lo, hi in spans:
            for m in B64_RE.finditer(data, lo, hi):
                try:
                    key = base64.b64decode(m.group(0), validate=True)
                except Exception:
                    continue
                if len(key) == 32 and key not in seen:
                    seen.add(key)
                    yield key, path.name


def load_logs(logdir):
    if not logdir.is_dir():
        return []
    logs = [p for p in logdir.glob("*.log") if p.is_file()]
    return sorted(logs, key=lambda p: p.stat().st_mtime)


def discover_key(root, logdir, override=None, verbose=False):
    logs = [p for p in load_logs(logdir) if p.stat().st_size > 16]
    sample = logs[-1].read_bytes() if logs else None

    if sample is not None and looks_plain(sample):
        return None, "plaintext"

    if override:
        key = normalize_key(override)
        if sample is not None and not validate_key(key, sample):
            raise SystemExit("指定的密钥无法解密现有日志")
        return key, "--key"

    cache = root / "logs" / ".sdk-key"
    if cache.is_file():
        try:
            key = normalize_key(cache.read_text().strip())
        except Exception:
            key = None
        if key and (sample is None or validate_key(key, sample)):
            return key, f"cache:{cache}"

    if sample is not None:
        tried = 0
        for key, name in key_candidates(root):
            tried += 1
            if validate_key(key, sample):
                try:
                    cache.parent.mkdir(parents=True, exist_ok=True)
                    cache.write_text(key.hex() + "\n")
                except OSError:
                    pass
                return key, f"scan:{name}"
        if verbose:
            eprint(f"[key] 已尝试 {tried} 个候选，均未通过验证")

    for hexkey in KNOWN_KEYS:
        key = bytes.fromhex(hexkey)
        if sample is None or validate_key(key, sample):
            return key, "builtin"

    if sample is None:
        raise SystemExit("没有找到可用的日志，无法确定密钥")
    raise SystemExit("未能自动提取密钥，请用 --key 手动指定")


def plaintext_bytes(path, key):
    data = path.read_bytes()
    if looks_plain(data):
        return data.replace(b"\x00", b"")
    if key is None:
        raise SystemExit(f"{path.name}: 日志是密文，但没有可用密钥")
    return decrypt_bytes(key, data).replace(b"\x00", b"")


def split_entries(text, remainder=False):
    """把连续拼接的 JSON 对象拆成逐行 JSON。"""
    dec = json.JSONDecoder()
    out = []
    i = 0
    n = len(text)
    while i < n:
        while i < n and text[i] in " \t\r\n":
            i += 1
        if i >= n:
            break
        try:
            obj, end = dec.raw_decode(text, i)
        except json.JSONDecodeError:
            if remainder:
                tail = text[i:].strip()
                if tail:
                    out.append(tail)
            break
        out.append(json.dumps(obj, ensure_ascii=False))
        i = end
    return out


def entries_of(path, key, remainder=False):
    data = plaintext_bytes(path, key)
    text = data.decode("utf-8", "replace")
    entries = split_entries(text, remainder=remainder)
    if not entries and text.strip() and remainder:
        entries = [text.strip()]
    return entries


def cmd_list(logdir, key, source):
    logs = load_logs(logdir)
    print(f"日志目录: {logdir}")
    print(f"密钥: {key.hex() if key else '无（明文）'}  [{source}]")
    if not logs:
        print("没有日志")
        return
    for p in reversed(logs):
        st = p.stat()
        print(f"{time.strftime('%Y-%m-%d %H:%M:%S', time.localtime(st.st_mtime))}  {st.st_size:>10}  {p.name}")


def cmd_export(logs, key, outdir):
    outdir.mkdir(parents=True, exist_ok=True)
    total = 0
    for p in logs:
        entries = entries_of(p, key, remainder=True)
        out = outdir / (p.name + ".jsonl")
        out.write_text("\n".join(entries) + ("\n" if entries else ""), encoding="utf-8")
        total += len(entries)
        eprint(f"[export] {p.name}: {len(entries)} 条 -> {out}")
    eprint(f"[export] 共 {len(logs)} 个文件, {total} 条记录")


def cmd_follow(logdir, key):
    current = None
    printed = 0
    while True:
        logs = load_logs(logdir)
        if not logs:
            time.sleep(1)
            continue
        newest = logs[-1]
        if current != newest.name:
            current = newest.name
            printed = 0
            eprint(f"[follow] {newest}")
        entries = entries_of(newest, key, remainder=False)
        for entry in entries[printed:]:
            print(entry, flush=True)
        printed = len(entries)
        time.sleep(1)


def main():
    ap = argparse.ArgumentParser(
        prog="silverpalace-logs",
        description="白银之城 HeSDK 日志自动解密工具",
    )
    ap.add_argument("--root", help="项目根目录（默认自动探测）")
    ap.add_argument("--key", help="手动指定密钥（64 位 hex 或 44 位 base64）")
    ap.add_argument("--out", help="导出目录（默认 <root>/logs/sdk）")
    ap.add_argument("--key-only", action="store_true", help="只打印密钥")
    ap.add_argument("-l", "--list", action="store_true", help="列出日志")
    ap.add_argument("-c", "--cat", action="store_true", help="打印最新日志")
    ap.add_argument("-t", "--tail", type=int, metavar="N", help="打印最新日志的最后 N 条")
    ap.add_argument("-f", "--follow", action="store_true", help="持续跟踪最新日志")
    ap.add_argument("-v", "--verbose", action="store_true", help="输出调试信息")
    args = ap.parse_args()

    root = resolve_root(args.root)
    logdir = find_log_dir(root)
    if not logdir.is_dir():
        raise SystemExit(f"日志目录不存在: {logdir}")

    key, source = discover_key(root, logdir, args.key, args.verbose)
    if args.verbose:
        eprint(f"[key] {key.hex() if key else '(明文)'} 来源={source}")

    if args.key_only:
        if key is None:
            print("日志未加密，无需密钥")
        else:
            print(key.hex())
        return

    logs = load_logs(logdir)
    if args.list:
        cmd_list(logdir, key, source)
        return

    if args.follow:
        cmd_follow(logdir, key)
        return

    if args.cat or args.tail is not None:
        if not logs:
            raise SystemExit("没有日志")
        entries = entries_of(logs[-1], key)
        if args.tail is not None:
            entries = entries[-max(args.tail, 0):]
        for entry in entries:
            print(entry)
        return

    if not logs:
        raise SystemExit("没有日志")
    outdir = Path(args.out).expanduser().resolve() if args.out else root / "logs" / "sdk"
    cmd_export(logs, key, outdir)
    eprint(f"[key] {key.hex() if key else '(明文)'} 来源={source}")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
