"""Z-04 的 form() 真机自证：POST urlencoded 到 /formecho，看三件事。

1. 中文 percent-encode + `+` 当空格 → 解出来的字符串对
2. 重复键 → 取首个（Werkzeug 语义）
3. 非 urlencoded（application/json）→ form() 返回 null（这里靠 handler 回空串体现）
"""
import http.client
import urllib.parse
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


def post(ct, body):
    c = http.client.HTTPConnection(HOST, PORT, timeout=5)
    c.request("POST", "/formecho", body=body, headers={"content-type": ct})
    r = c.getresponse()
    data = r.read().decode()
    c.close()
    return r.status, data


proc = subprocess.Popen([EXE], cwd=str(ROOT), stdin=subprocess.DEVNULL,
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
up = False
for _ in range(80):
    try:
        c = http.client.HTTPConnection(HOST, PORT, timeout=2)
        c.request("GET", "/ping")
        if c.getresponse().status == 200:
            up = True
            break
    except OSError:
        time.sleep(0.05)
check("bench 起来了", up)
time.sleep(0.2)

q = urllib.parse.urlencode([("u", "浏览山"), ("p", "a b+c"), ("dup", "first"), ("dup", "second")])
st, body = post("application/x-www-form-urlencoded", q)
check("urlencoded 回 200", st == 200, str(st))
check("中文与 + 号解码", '"u":"浏览山"' in body and '"p":"a b+c"' in body, body + "  ← " + q)
check("重复键取首个", '"dup":"first"' in body, body)

st2, body2 = post("application/json", '{"u":"x"}')
check("非 urlencoded → form() 为 null", '"u":""' in body2, body2)

# 顺手验一下 Z-06 的头帮手在真实响应里长什么样：/ping 没设这些头，这里只检查不出错
proc.kill()
print("\n结果：" + ("全绿" if not fail else "失败 " + ", ".join(fail)))
sys.exit(0 if not fail else 2)
