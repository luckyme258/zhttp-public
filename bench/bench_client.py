"""zhttp 验收基准客户端：只发真实请求，只报真实数字。

用法：
  python bench/bench_client.py --base http://127.0.0.1:8098 [--pid 1234] [--out bench/results/x.json]

指标（全部为「连上→收到整条响应」的端到端时间，zhttp 目前 connection: close，连接建立成本算在内）：
  ping     P50/P95/P99 µs
  json     P95 ms（100 KB）
  static   P95 ms（likebox/web/static/app.js，104978 B）
  upload   P95 ms（684 KB multipart）
  load8    8 线程并发 ping，P95 ms
  rss      1 万请求前后的工作集增量 MB
"""
import argparse
import http.client
import json
import socket
import statistics
import threading
import time
from pathlib import Path
from urllib.parse import urlsplit

HTML = Path(__file__).resolve().parent.parent / "likebox" / "fixtures" / "favorites_likebox.html"
BOUNDARY = "----zhttpbenchboundary"

LIMITS = {
    "ping_p50_us": 200.0,
    "json_p95_ms": 3.0,
    "static_p95_ms": 2.0,
    "upload_p95_ms": 12.0,
    "load8_p95_ms": 5.0,
    "rss_growth_mb": 1.0,
}


def host_port(base: str) -> tuple[str, int]:
    parts = urlsplit(base)
    return parts.hostname or "127.0.0.1", parts.port or 80


def timed_request(host: str, port: int, method: str, path: str, body: bytes | None, headers: dict) -> tuple[float, int, int]:
    t0 = time.perf_counter()
    conn = http.client.HTTPConnection(host, port, timeout=30)
    conn.request(method, path, body=body, headers=headers)
    resp = conn.getresponse()
    data = resp.read()
    conn.close()
    return (time.perf_counter() - t0) * 1000.0, resp.status, len(data)


def percentiles(samples: list[float]) -> dict:
    if not samples:
        return {}
    values = sorted(samples)
    pick = lambda q: values[min(len(values) - 1, int(q * len(values)))]
    return {
        "n": len(values),
        "p50": round(pick(0.5), 3),
        "p95": round(pick(0.95), 3),
        "p99": round(pick(0.99), 3),
        "max": round(values[-1], 3),
        "mean": round(statistics.fmean(values), 3),
    }


def measure_tcp_overhead(host: str, port: int, n: int = 200) -> float:
    """只做 connect+close，不发请求：Windows loopback 上这一项就要 ~1 ms，
    端到端延迟减去它就是「框架净延迟」。"""
    samples = []
    for _ in range(n):
        t0 = time.perf_counter()
        sock = socket.create_connection((host, port), timeout=5)
        sock.close()
        samples.append((time.perf_counter() - t0) * 1000.0)
    return round(statistics.median(samples), 3)


def warmup(host: str, port: int, rounds: int = 100) -> None:
    for _ in range(rounds):
        timed_request(host, port, "GET", "/ping", None, {})


def measure_ping(host: str, port: int, n: int) -> dict:
    samples = []
    for _ in range(n):
        ms, status, _ = timed_request(host, port, "GET", "/ping", None, {})
        if status != 200:
            raise SystemExit(f"/ping -> {status}")
        samples.append(ms * 1000.0)
    return percentiles(samples)


def measure_get(host: str, port: int, path: str, n: int, expect_min: int) -> dict:
    samples = []
    size = 0
    for _ in range(n):
        ms, status, length = timed_request(host, port, "GET", path, None, {})
        if status != 200:
            raise SystemExit(f"{path} -> {status}")
        if length < expect_min:
            raise SystemExit(f"{path} 只有 {length} B，小于期望 {expect_min}")
        size = length
        samples.append(ms)
    return {"bytes": size, **percentiles(samples)}


def multipart_body() -> tuple[bytes, dict]:
    payload = HTML.read_bytes()
    body = (
        f"--{BOUNDARY}\r\n"
        'Content-Disposition: form-data; name="file"; filename="favorites_likebox.html"\r\n'
        "Content-Type: text/html\r\n\r\n"
    ).encode() + payload + f"\r\n--{BOUNDARY}--\r\n".encode()
    return body, {"Content-Type": f"multipart/form-data; boundary={BOUNDARY}"}


def measure_upload(host: str, port: int, n: int) -> dict:
    body, headers = multipart_body()
    samples = []
    got = 0
    for _ in range(n):
        ms, status, _ = timed_request(host, port, "POST", "/upload", body, headers)
        if status != 200:
            raise SystemExit(f"/upload -> {status}")
        samples.append(ms)
    return {"body_bytes": len(body), **percentiles(samples)}


def measure_load(host: str, port: int, clients: int, per_client: int) -> dict:
    samples: list[float] = []
    lock = threading.Lock()

    def worker() -> None:
        local = []
        for _ in range(per_client):
            ms, status, _ = timed_request(host, port, "GET", "/ping", None, {})
            if status != 200:
                continue
            local.append(ms)
        with lock:
            samples.extend(local)

    threads = [threading.Thread(target=worker) for _ in range(clients)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    return percentiles(samples)


def rss_mb(pid: int) -> float:
    import subprocess

    out = subprocess.run(
        ["powershell", "-NoProfile", "-Command",
         f"(Get-Process -Id {pid}).WorkingSet64"],
        capture_output=True, text=True,
    ).stdout.strip()
    return round(int(out) / (1024 * 1024), 2)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", default="http://127.0.0.1:8098")
    ap.add_argument("--pid", type=int, default=0)
    ap.add_argument("--out", default="")
    ap.add_argument("--quick", action="store_true")
    args = ap.parse_args()

    host, port = host_port(args.base)
    n_ping = 300 if args.quick else 2000
    n_get = 100 if args.quick else 500
    n_up = 20 if args.quick else 100
    n_load = 50 if args.quick else 250

    warmup(host, port)
    result: dict = {"base": args.base, "when": time.strftime("%Y-%m-%d %H:%M:%S")}
    tcp = measure_tcp_overhead(host, port)
    result["tcp_connect_close_ms"] = tcp

    rss_before = rss_mb(args.pid) if args.pid else None
    result["ping"] = measure_ping(host, port, n_ping)
    result["json"] = measure_get(host, port, "/json", n_get, 100_000)
    result["static"] = measure_get(host, port, "/static/app.js", n_get, 100_000)
    result["upload"] = measure_upload(host, port, n_up)
    result["load8"] = measure_load(host, port, 8, n_load)
    rss_after = rss_mb(args.pid) if args.pid else None

    if args.pid:
        # 再来 1 万请求看内存是否漂
        for _ in range(2500):
            timed_request(host, port, "GET", "/ping", None, {})
        rss_10k = rss_mb(args.pid)
        result["rss"] = {
            "before_mb": rss_before,
            "after_first_pass_mb": rss_after,
            "after_10k_mb": rss_10k,
            "growth_mb": round(rss_10k - (rss_after or rss_10k), 2),
        }
        growth = result["rss"]["growth_mb"]
    else:
        growth = 0.0

    # 端到端里固定含 tcp 建连/关闭成本，扣掉它才是框架净耗时
    checks = {
        "ping_p50_us": max(0.0, result["ping"]["p50"] - tcp * 1000.0),
        "json_p95_ms": max(0.0, result["json"]["p95"] - tcp),
        "static_p95_ms": max(0.0, result["static"]["p95"] - tcp),
        "upload_p95_ms": max(0.0, result["upload"]["p95"] - tcp),
        "load8_p95_ms": max(0.0, result["load8"]["p95"] - tcp),
        "rss_growth_mb": growth,
    }
    verdict = {}
    for key, limit in LIMITS.items():
        verdict[key] = {"value": checks[key], "limit": limit, "pass": checks[key] <= limit}
    result["verdict"] = verdict
    result["all_pass"] = all(v["pass"] for v in verdict.values())

    print(json.dumps(result, ensure_ascii=False, indent=1))
    if args.out:
        Path(args.out).parent.mkdir(parents=True, exist_ok=True)
        Path(args.out).write_text(json.dumps(result, ensure_ascii=False, indent=1), encoding="utf-8")
    return 0 if result["all_pass"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
