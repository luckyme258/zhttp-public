"""Z-15 真机自证：404 / 405 / 413 / 500 的 JSON 与 HTML 两套固定形态。

判据（每条独立可失败）：
1. 默认（不带 Accept / Accept: */*）→ JSON，体逐字节等于固定串，content-type = application/json
2. Accept: text/html → HTML，体逐字节等于固定模板，content-type = text/html
3. 500 的 HTML 体不含错误名 "Boom"
4. 四条错误的 status 各对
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


def req(method, path, accept=None, body=None):
    c = http.client.HTTPConnection(HOST, PORT, timeout=10)
    headers = {"accept": accept} if accept else {}
    c.request(method, path, body=body, headers=headers)
    r = c.getresponse()
    data = r.read()
    ct = dict((k.lower(), v) for k, v in r.getheaders()).get("content-type", "")
    c.close()
    return r.status, data, ct


def html_tpl(code, title):
    return ("<!doctype html>\n<meta charset=\"utf-8\">\n<title>%d %s</title>\n<h1>%d %s</h1>\n"
            % (code, title, code, title)).encode()


CASES = [
    ("404 未知路径", "GET", "/does-not-exist", 404, "not found", "Not Found"),
    ("405 方法不对", "POST", "/ping", 405, "method not allowed", "Method Not Allowed"),
    ("500 handler 抛错", "GET", "/boom", 500, "internal", "Internal Server Error"),
]

proc = subprocess.Popen([EXE], cwd=str(ROOT), stdin=subprocess.DEVNULL,
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
up = False
for _ in range(100):
    try:
        if req("GET", "/ping")[0] == 200:
            up = True
            break
    except OSError:
        time.sleep(0.05)
check("bench 起来了", up)

for name, method, path, code, json_code, title in CASES:
    st, body, ct = req(method, path)
    check(name + " · JSON status", st == code, str(st))
    check(name + " · JSON content-type", ct.startswith("application/json"), ct)
    check(name + " · JSON 逐字节", body == ('{"error":"%s"}' % json_code).encode(), body.decode("utf-8", "replace"))
    st2, body2, ct2 = req(method, path, accept="text/html,application/xhtml+xml")
    check(name + " · HTML status", st2 == code, str(st2))
    check(name + " · HTML content-type", ct2.startswith("text/html"), ct2)
    check(name + " · HTML 逐字节", body2 == html_tpl(code, title), body2.decode("utf-8", "replace"))

# 413：只声明 content-length = 9 MB、一个字节都不发（Config.max_body = 8 MB）。
# 服务端应当在读 body 之前就回 413，所以这里可以用裸 socket 先把头发出去再读响应。
def oversized(accept=None):
    import socket
    s = socket.create_connection((HOST, PORT), timeout=5)
    head = "POST /upload HTTP/1.1\r\nHost: %s\r\nContent-Length: %d\r\n" % (HOST, 9 * 1024 * 1024)
    if accept:
        head += "Accept: %s\r\n" % accept
    head += "\r\n"
    s.sendall(head.encode())
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = s.recv(4096)
        if not chunk:
            break
        data += chunk
    s.close()
    raw = data.decode("iso-8859-1")
    status = int(raw.split(" ")[1])
    ct = ""
    for line in raw.split("\r\n")[1:]:
        if line.lower().startswith("content-type:"):
            ct = line.split(":", 1)[1].strip()
    body = data.split(b"\r\n\r\n", 1)[1] if b"\r\n\r\n" in data else b""
    return status, body, ct

st, body, ct = oversized()
check("413 · JSON status", st == 413, str(st))
check("413 · JSON content-type", ct.startswith("application/json"), ct)
check("413 · JSON 逐字节", body == b'{"error":"payload too large"}', body[:60].decode("utf-8", "replace"))

st2, body2, ct2 = oversized("text/html")
check("413 · HTML status", st2 == 413, str(st2))
check("413 · HTML content-type", ct2.startswith("text/html"), ct2)
check("413 · HTML 逐字节", body2 == html_tpl(413, "Payload Too Large"), body2[:80].decode("utf-8", "replace"))

proc.kill()
print("\n结果：" + ("全绿" if not fail else "失败 " + ", ".join(fail)))
sys.exit(0 if not fail else 2)
