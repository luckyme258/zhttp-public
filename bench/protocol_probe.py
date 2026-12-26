"""Z-19/20/21 真机自证：Date / HEAD 降级 / 405 Allow / 条件 GET 304 / Range 206+416。

判据分 5 组，任一组失败都能定位到唯一原因：
  G1 Date      —— 每个响应带 Date，且能解析成 RFC1123、与本地墙钟差 <= 5 min
  G2 HEAD      —— HEAD 与 GET 同 content-length、零 body；HEAD 走 GET 路由（未单独注册）
  G3 405 Allow —— POST 到只有 GET 的路径：405 + allow 含 GET、HEAD
  G4 304       —— If-None-Match / If-Modified-Since 命中回 304 且 body 空
  G5 Range     —— 206 + content-range 正确；越界 416 + bytes */size
"""
import email.utils
import http.client
import subprocess
import sys
import time

import os
from pathlib import Path
ROOT = Path(__file__).resolve().parent.parent
EXE = ROOT / "zig-out" / "bin" / ("bench.exe" if os.name == "nt" else "bench")
HOST, PORT = "127.0.0.1", 8098
TARGET = "/fa/httpdate.zig"  # src 下真实存在的文件，内容已知

fail = []


def check(name, cond, detail=""):
    print(("PASS " if cond else "FAIL ") + name + ("  " + detail if detail else ""))
    if not cond:
        fail.append(name)


def req(method, path, headers=None, body=None):
    c = http.client.HTTPConnection(HOST, PORT, timeout=5)
    c.request(method, path, body=body, headers=headers or {})
    r = c.getresponse()
    payload = r.read()
    hdr = dict((k.lower(), v) for k, v in r.getheaders())
    c.close()
    return r.status, payload, hdr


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
if not up:
    proc.kill()
    print("结果：失败 bench 启动")
    sys.exit(2)

# ---------- G1 Date ----------
st, _, hdr = req("GET", "/ping")
date_hdr = hdr.get("date", "")
check("G1 /ping 带 date", bool(date_hdr), date_hdr)
skew = None
if date_hdr:
    try:
        parsed = email.utils.parsedate_to_datetime(date_hdr)
        skew = abs(time.time() - parsed.timestamp())
    except Exception as exc:  # noqa: BLE001
        check("G1 date 可解析", False, repr(exc))
if skew is not None:
    check("G1 date 与本地墙钟差 <= 300s", skew <= 300, "%.1fs" % skew)

# ---------- G2 HEAD ----------
st_g, body_g, h_g = req("GET", TARGET)
st_h, body_h, h_h = req("HEAD", TARGET)
check("G2 GET 200", st_g == 200, str(st_g))
check("G2 HEAD 200（GET 路由降级）", st_h == 200, str(st_h))
check("G2 HEAD 零 body", body_h == b"", "%d B" % len(body_h))
check("G2 HEAD content-length == GET body 长度",
      h_h.get("content-length") == str(len(body_g)),
      "%s vs %d" % (h_h.get("content-length"), len(body_g)))
check("G2 HEAD 与 GET content-type 一致",
      h_h.get("content-type") == h_g.get("content-type"),
      "%s vs %s" % (h_h.get("content-type"), h_g.get("content-type")))

# ---------- G3 405 Allow ----------
st_405, body_405, h_405 = req("POST", "/only-get", body=b"{}",
                              headers={"content-type": "application/json"})
allow = h_405.get("allow", "")
check("G3 POST /only-get → 405", st_405 == 405, str(st_405))
check("G3 allow 含 GET", "GET" in allow, allow)
check("G3 allow 含 HEAD（GET 在册自动补）", "HEAD" in allow, allow)
check("G3 405 body 仍是统一 JSON", b'"error":"method not allowed"' in body_405,
      body_405[:60].decode("utf-8", "replace"))

# ---------- G4 条件 GET ----------
etag = h_g.get("etag", "")
last_mod = h_g.get("last-modified", "")
check("G4 静态响应带 etag", bool(etag), etag)
check("G4 静态响应带 last-modified", bool(last_mod), last_mod)
st_304a, body_304a, h_304a = req("GET", TARGET, headers={"if-none-match": etag})
check("G4 If-None-Match → 304", st_304a == 304, str(st_304a))
check("G4 304 body 为空", body_304a == b"", "%d B" % len(body_304a))
check("G4 304 仍带 etag", h_304a.get("etag") == etag, h_304a.get("etag", ""))
st_304b, body_304b, _ = req("GET", TARGET, headers={"if-modified-since": last_mod})
check("G4 If-Modified-Since → 304", st_304b == 304, str(st_304b))
check("G4 IMS 304 body 为空", body_304b == b"", "%d B" % len(body_304b))
st_200, body_200, _ = req("GET", TARGET, headers={"if-none-match": '"nope"'})
check("G4 不匹配 etag → 200 整份", st_200 == 200 and body_200 == body_g, str(st_200))

# ---------- G5 Range ----------
st_206, body_206, h_206 = req("GET", TARGET, headers={"range": "bytes=0-9"})
check("G5 bytes=0-9 → 206", st_206 == 206, str(st_206))
check("G5 206 body = 前 10 字节", body_206 == body_g[:10], "%d B" % len(body_206))
check("G5 content-range = bytes 0-9/%d" % len(body_g),
      h_206.get("content-range") == "bytes 0-9/%d" % len(body_g),
      h_206.get("content-range", ""))
st_suf, body_suf, h_suf = req("GET", TARGET, headers={"range": "bytes=-10"})
check("G5 bytes=-10 后缀段 → 206 且等于末 10 字节",
      st_suf == 206 and body_suf == body_g[-10:], "%d %d" % (st_suf, len(body_suf)))
check("G5 accept-ranges: bytes", h_206.get("accept-ranges") == "bytes",
      h_206.get("accept-ranges", ""))
st_416, _, h_416 = req("GET", TARGET, headers={"range": "bytes=%d-" % (len(body_g) + 5)})
check("G5 越界 Range → 416", st_416 == 416, str(st_416))
check("G5 416 content-range = bytes */%d" % len(body_g),
      h_416.get("content-range") == "bytes */%d" % len(body_g),
      h_416.get("content-range", ""))
st_multi, body_multi, _ = req("GET", TARGET, headers={"range": "bytes=0-1,5-6"})
check("G5 多段被忽略 → 200 整份", st_multi == 200 and body_multi == body_g, str(st_multi))

proc.kill()
print("\n结果：" + ("全绿" if not fail else "失败 " + ", ".join(fail)))
sys.exit(0 if not fail else 2)
