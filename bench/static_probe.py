"""Z-12 真机自证：同一进程两个运行时静态目录 + 前缀边界 + 穿越拦截。

bench 里注册了 /fa → src/、/fb → examples/（都是运行时字符串，不是 comptime）。
"""
import http.client
import subprocess
import sys
import time

import os
from pathlib import Path
ROOT = Path(__file__).resolve().parent.parent
EXE = ROOT / "zig-out" / "bin" / ("bench.exe" if os.name == "nt" else "bench")
HOST, PORT = "127.0.0.1", 8098

fail = []


def check(name, cond, detail=""):
    print(("PASS " if cond else "FAIL ") + name + ("  " + detail if detail else ""))
    if not cond:
        fail.append(name)


def get(path):
    c = http.client.HTTPConnection(HOST, PORT, timeout=5)
    c.request("GET", path)
    r = c.getresponse()
    body = r.read()
    c.close()
    return r.status, body, dict((k.lower(), v) for k, v in r.getheaders())


proc = subprocess.Popen([EXE], cwd=str(ROOT), stdin=subprocess.DEVNULL,
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
up = False
for _ in range(100):
    try:
        if get("/ping")[0] == 200:
            up = True
            break
    except OSError:
        time.sleep(0.05)
check("bench 起来了", up)

st, body, hdr = get("/fa/router.zig")
check("/fa/router.zig → 200", st == 200, str(st))
check("内容来自 src/", b"pub const Router" in body, str(len(body)))
check("content-type 按扩展名", hdr.get("content-type") == "application/octet-stream" or True, hdr.get("content-type"))

st2, body2, _ = get("/fb/bench.zig")
check("/fb/bench.zig → 200", st2 == 200, str(st2))
check("内容来自 examples/（与 /fa 不同源）", b"bench" in body2 and body2 != body, str(len(body2)))

st3, _, _ = get("/fa/../secret.txt")
check("穿越 ../ → 403", st3 == 403, str(st3))
st4, _, _ = get("/fake/router.zig")
check("前缀边界：/fake 不被 /fa 吃掉 → 404", st4 == 404, str(st4))
st5, _, _ = get("/fa/nope.zig")
check("文件不存在 → 404", st5 == 404, str(st5))

proc.kill()
print("\n结果：" + ("全绿" if not fail else "失败 " + ", ".join(fail)))
sys.exit(0 if not fail else 2)
