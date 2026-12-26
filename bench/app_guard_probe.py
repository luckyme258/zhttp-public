"""Z-11 守卫自证：`ctx.app(T)` 类型写错必须当场 panic 并打印两端类型名，而不是错读内存。

做法：起 examples/app_guard.exe（监听 8790，Config.withApp(&g_store: Store)），
  1) GET /ok  → 200 且 {"n":5}      = 正常取回
  2) GET /bad → 进程 panic，stderr 含 "app_guard.Store" 与 "app_guard.Wrong"
  退出码必须非 0；进程退出后再也无响应。

只打端口 8790（本机回环），不碰产品端口。
"""
import json
import socket
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
EXE = ROOT / "zig-out" / "bin" / "app_guard.exe"
HOST = "127.0.0.1"
PORT = 8790
CASES = []


def req(path):
    url = f"http://{HOST}:{PORT}{path}"
    with urllib.request.urlopen(url, timeout=3) as r:
        return r.status, r.read()


def alive():
    try:
        with socket.create_connection((HOST, PORT), timeout=0.3):
            return True
    except OSError:
        return False


def check(name, ok, detail=""):
    CASES.append({"case": name, "pass": bool(ok), "detail": detail})
    print(("ok   " if ok else "FAIL ") + name + ("  " + detail if detail else ""))


def main():
    if not EXE.exists():
        print(f"missing {EXE}; 先 zig build", file=sys.stderr)
        return 2

    err_log = ROOT / "bench" / "tmp" / "app_guard.err.log"
    out_log = ROOT / "bench" / "tmp" / "app_guard.out.log"
    err_log.parent.mkdir(parents=True, exist_ok=True)
    with open(err_log, "w", encoding="utf-8") as ef, open(out_log, "w", encoding="utf-8") as of:
        p = subprocess.Popen([str(EXE)], stdout=of, stderr=ef, cwd=str(ROOT))

    t0 = time.time()
    while time.time() - t0 < 5:
        if alive():
            break
        time.sleep(0.1)

    try:
        status, body = req("/ok")
        check("/ok 200 + 同一指针的值", status == 200 and body == b'{"n":5}\n', f"status={status} body={body!r}")
    except Exception as e:  # noqa: BLE001
        check("/ok 200 + 同一指针的值", False, repr(e))

    # /bad 会 panic：进程直接退出，客户端收到连接断开
    panicked = False
    try:
        req("/bad")
        check("/bad 触发 panic", False, "竟然返回了响应，守卫失效")
    except Exception as e:  # noqa: BLE001
        panicked = True
        check("/bad 触发 panic", True, type(e).__name__)

    try:
        code = p.wait(timeout=5)
    except subprocess.TimeoutExpired:
        p.kill()
        code = -999
    check("/bad 后进程退出且退出码非 0", code != 0 and code != -999, f"exit={code}")

    time.sleep(0.2)
    txt = err_log.read_text(encoding="utf-8", errors="replace") if err_log.exists() else ""
    has_want = "app_guard.Store" in txt
    has_got = "app_guard.Wrong" in txt
    check("stderr 打出两端类型名", has_want and has_got, f"Store={has_want} Wrong={has_got}")
    snippet = [ln for ln in txt.splitlines() if "类型不匹配" in ln or "app_guard." in ln][:3]
    if snippet:
        print("      " + " | ".join(s.strip() for s in snippet))

    ok = all(c["pass"] for c in CASES)
    if not p.poll():
        p.kill()
    print(json.dumps({"when": time.strftime("%Y%m%d-%H%M"), "result": "PASS" if ok else "FAIL", "cases": CASES}, ensure_ascii=False))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
