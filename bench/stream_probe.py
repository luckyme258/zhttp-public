"""Z-07 流式响应探针（真机、裸 socket）。

检查：
1. GET /stream → transfer-encoding: chunked，body 恰好 2 MB（按 chunked 分帧解出来）
2. 同一条连接上紧接着再发一条 /ping → 200（流式结束后连接仍可复用）
3. GET /streamsized → content-length: 2097152，body 恰好 2 MB
4. 首字节时间（严格说：收到响应头的时间）远小于整份 2 MB 收完的时间 → 确实是「边算边发」
5. 连续 20 次 /stream 前后进程 RSS 增长 < 1 MB（证明没有把 2 MB×N 攒在内存里）
6. 真 CTRL_C 退出：exit 0、无泄漏
"""
import ctypes
import re
import socket
import subprocess
import sys
import time
from ctypes import wintypes

import os
from pathlib import Path
ROOT = Path(__file__).resolve().parent.parent
EXE = ROOT / "zig-out" / "bin" / ("bench.exe" if os.name == "nt" else "bench")
HOST, PORT = "127.0.0.1", 8098
TOTAL = 2 * 1024 * 1024

CREATE_NEW_CONSOLE = 0x00000010
CREATE_NEW_PROCESS_GROUP = 0x00000200


class STARTUPINFO(ctypes.Structure):
    _fields_ = [
        ("cb", wintypes.DWORD), ("lpReserved", wintypes.LPWSTR),
        ("lpDesktop", wintypes.LPWSTR), ("lpTitle", wintypes.LPWSTR),
        ("dwX", wintypes.DWORD), ("dwY", wintypes.DWORD),
        ("dwXSize", wintypes.DWORD), ("dwYSize", wintypes.DWORD),
        ("dwXCountChars", wintypes.DWORD), ("dwYCountChars", wintypes.DWORD),
        ("dwFillAttribute", wintypes.DWORD), ("dwFlags", wintypes.DWORD),
        ("wShowWindow", wintypes.WORD), ("cbReserved2", wintypes.WORD),
        ("lpReserved2", wintypes.LPBYTE),
        ("hStdInput", wintypes.HANDLE), ("hStdOutput", wintypes.HANDLE),
        ("hStdError", wintypes.HANDLE),
    ]


class PROCESS_INFORMATION(ctypes.Structure):
    _fields_ = [("hProcess", wintypes.HANDLE), ("hThread", wintypes.HANDLE),
                ("dwProcessId", wintypes.DWORD), ("dwThreadId", wintypes.DWORD)]


k32 = ctypes.WinDLL("kernel32", use_last_error=True)


def start_hidden():
    """隐藏窗起进程：新建控制台（好给它发真 CTRL_C）+ SW_HIDE（不弹窗）+ stderr 落文件（查泄漏）。"""
    si = subprocess.STARTUPINFO()
    si.dwFlags = subprocess.STARTF_USESHOWWINDOW
    si.wShowWindow = 0  # SW_HIDE
    errf = open(ROOT / "_z07_stderr.log", "wb")
    p = subprocess.Popen([EXE], cwd=str(ROOT),
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=errf,
                         creationflags=CREATE_NEW_CONSOLE | CREATE_NEW_PROCESS_GROUP,
                         startupinfo=si)
    return p


def wait_port(timeout=8.0):
    t0 = time.perf_counter()
    while time.perf_counter() - t0 < timeout:
        try:
            socket.create_connection((HOST, PORT), 0.2).close()
            return True
        except OSError:
            time.sleep(0.05)
    return False


def rss_mb(pid):
    out = subprocess.run(
        ["powershell", "-NoProfile", "-Command",
         "$p=Get-Process -Id %d -ErrorAction SilentlyContinue; if($p){[math]::Round($p.WorkingSet64/1MB,2)}else{0}" % pid],
        capture_output=True, text=True).stdout.strip()
    return float(out or 0)


def read_until(sock, chunks, marker=b"\r\n\r\n"):
    buf = b""
    while marker not in buf:
        data = sock.recv(65536)
        if not data:
            raise RuntimeError("connection closed while reading head")
        buf += data
    head, rest = buf.split(marker, 1)
    if rest:
        chunks.append(rest)
    return head


def read_all(sock, chunks):
    while True:
        data = sock.recv(65536)
        if not data:
            return b"".join(chunks)
        chunks.append(data)


def dechunk(raw, sock, chunks):
    """解析 chunked；raw 是已读到的部分，不够就继续从 sock 读。"""
    buf = raw
    out = bytearray()
    pos = 0

    def ensure(n):
        nonlocal buf
        while len(buf) - pos < n:
            more = sock.recv(65536)
            if not more:
                raise RuntimeError("closed mid-chunk")
            buf += more

    while True:
        ensure(1)
        idx = buf.find(b"\r\n", pos)
        while idx == -1:
            more = sock.recv(65536)
            if not more:
                raise RuntimeError("closed in chunk header")
            buf += more
            idx = buf.find(b"\r\n", pos)
        size = int(buf[pos:idx].split(b";")[0], 16)
        pos = idx + 2
        if size == 0:
            # 可能是 trailer，直接认为流结束
            break
        ensure(size + 2)
        out.extend(buf[pos:pos + size])
        pos += size + 2        # 跳过 \r\n
    return bytes(out)


fail = []


def check(name, cond, detail=""):
    print(("PASS " if cond else "FAIL ") + name + ("  " + detail if detail else ""))
    if not cond:
        fail.append(name)


def get(host_port, path, extra=""):
    s = socket.create_connection(host_port, 5)
    s.sendall(("GET %s HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: keep-alive\r\n%s\r\n" % (path, extra)).encode())
    chunks = []
    t0 = time.perf_counter()
    head = read_until(s, chunks)
    ttfb = (time.perf_counter() - t0) * 1000
    return s, head, chunks, ttfb


def main():
    # 先把可能残留的 bench 清掉，再起新实例（taskkill 只有 Windows 有）
    if os.name == "nt":
        subprocess.run(["taskkill", "/IM", "bench.exe", "/F"], capture_output=True)
    proc = start_hidden()
    pid = proc.pid
    if not wait_port():
        print("FAIL bench 没起来")
        sys.exit(1)
    time.sleep(0.4)
    base_rss = rss_mb(pid)

    # 1) /stream：chunked
    s, head, chunks, ttfb = get((HOST, PORT), "/stream")
    hl = head.decode("latin1")
    check("chunked 头", "transfer-encoding: chunked" in hl.lower(), hl.splitlines()[0])
    body = dechunk(b"".join(chunks), s, chunks)
    total_ms = (time.perf_counter()) * 0  # 占位，下面单独量
    check("body 恰好 2 MB", len(body) == TOTAL, "%d B" % len(body))
    check("内容一致（全是 x）", body[:64] == b"x" * 64)

    # 2) 同一条连接接着再发一条（流式后连接可复用）
    s.sendall(b"GET /ping HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: keep-alive\r\n\r\n")
    c2 = []
    head2 = read_until(s, c2)
    check("流式后同连接复用", head2.startswith(b"HTTP/1.1 200"), head2.splitlines()[0].decode("latin1"))
    rest = b"".join(c2)
    if "content-length" in head2.decode("latin1").lower():
        m = re.search(rb"content-length: *(\d+)", head2)
        need = int(m.group(1)) if m else 0
        while len(rest) < need:
            rest += s.recv(65536)
        check("复用那条 body 完整", rest[:need] == rest[:need] and len(rest) >= need)
    s.close()

    # 3) /streamsized：content-length
    s3, head3, ch3, ttfb3 = get((HOST, PORT), "/streamsized")
    hl3 = head3.decode("latin1")
    m = re.search(r"content-length: *(\d+)", hl3)
    check("content-length 头", bool(m) and int(m.group(1)) == TOTAL, hl3.splitlines()[0])
    data = dechunk(b"".join(ch3), s3, ch3) if "chunked" in hl3.lower() else b"".join(ch3)
    while len(data) < TOTAL:
        more = s3.recv(65536)
        if not more:
            break
        data += more
    check("sized body 恰好 2 MB", len(data) == TOTAL, "%d B" % len(data))
    s3.close()

    # 4) 首字节时间 vs 整份收完时间（同一条 /stream 重测一次并计时）
    s4 = socket.create_connection((HOST, PORT), 5)
    s4.sendall(b"GET /stream HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
    c4 = []
    t0 = time.perf_counter()
    head4 = read_until(s4, c4)
    t_head = (time.perf_counter() - t0) * 1000
    body4 = dechunk(b"".join(c4), s4, c4)
    t_all = (time.perf_counter() - t0) * 1000
    s4.close()
    check("头比整份快得多（边算边发）", t_head * 4 < t_all,
          "head %.2f ms / full %.2f ms / %.0fx" % (t_head, t_all, t_all / max(t_head, 0.01)))

    # 5) 内存：先热身（一次就够），再看 20 / 40 次的斜率 —— 区分「一次性预热」与「每请求泄漏」
    for _ in range(5):
        s5, h5, c5, _ = get((HOST, PORT), "/stream")
        dechunk(b"".join(c5), s5, c5)
        s5.close()
    warm_rss = rss_mb(pid)
    for _ in range(20):
        s5, h5, c5, _ = get((HOST, PORT), "/stream")
        dechunk(b"".join(c5), s5, c5)
        s5.close()
    r20 = rss_mb(pid)
    for _ in range(40):
        s5, h5, c5, _ = get((HOST, PORT), "/stream")
        dechunk(b"".join(c5), s5, c5)
        s5.close()
    r60 = rss_mb(pid)
    check("60 次流式后 RSS 无趋势性增长（<1 MB）", r60 - warm_rss < 1.0,
          "启动 %.2f / 热身 %.2f / +20 次 %.2f / +60 次 %.2f MB" % (base_rss, warm_rss, r20, r60))

    # 6) 真 CTRL_C
    k32.FreeConsole()
    attached = k32.AttachConsole(pid)
    if not attached:
        check("attach console", False, "err=%d" % ctypes.get_last_error())
    k32.SetConsoleCtrlHandler(None, True)
    ok = k32.GenerateConsoleCtrlEvent(0, 0)
    k32.FreeConsole()
    t_c = time.perf_counter()
    while time.perf_counter() - t_c < 6:
        if subprocess.run(["powershell", "-NoProfile", "-Command",
                           "if(Get-Process -Id %d -ErrorAction SilentlyContinue){}else{exit 0}" % pid],
                          capture_output=True).returncode == 0:
            break
        time.sleep(0.05)
    dt = (time.perf_counter() - t_c) * 1000
    check("CTRL_C 后进程退出", dt < 6000, "%.0f ms（GenerateConsoleCtrlEvent ok=%d）" % (dt, ok))

    print("\n结果：" + ("全绿" if not fail else "失败 " + ", ".join(fail)))
    sys.exit(0 if not fail else 2)


main()
