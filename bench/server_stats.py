"""服务端自证：读 zhttp 自己打的 `bench <path> <µs>`（Config.bench_timing），排除 TCP 连接成本。

用法：python bench/server_stats.py [--out bench/results/x.json]
"""
import argparse
import http.client
import socket
import json
import statistics
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
EXE = ROOT / "zig-out" / "bin" / "bench.exe"
BOUNDARY = "----zhttpbenchboundary"
PORT = 8098

LIMITS = {"ping_p50_us": 200.0, "json_p95_us": 3000.0, "static_p95_us": 2000.0,
          "upload_p95_us": 12000.0, "load8_p95_us": 5000.0}


def hit(method: str, path: str, body: bytes | None = None, headers: dict | None = None) -> None:
    conn = http.client.HTTPConnection("127.0.0.1", PORT, timeout=30)
    # 别用 SO_LINGER 发 RST：实测会让服务端 respond 撞 ECONNRESET，ping p50 从 157µs 涨到 250µs+
    conn.request(method, path, body=body, headers=headers or {})
    resp = conn.getresponse()
    resp.read()
    conn.close()


def _load_worker(rounds: int) -> None:
    for _ in range(rounds):
        for attempt in range(3):
            try:
                hit("GET", "/load")
                break
            except (ConnectionResetError, ConnectionAbortedError, OSError):
                # Windows 上大量短连接偶发 RST（本地端口/TIME_WAIT 压力），重连重试，不当作服务端错误
                if attempt == 2:
                    raise


def multipart() -> tuple[bytes, dict]:
    # 拆仓后本仓不再有产品样本：上传正文一律自己造，684 KB 与产品样本同尺寸，
    # 跨机器可复现（别去引用别仓的文件，那会让数字随别仓变化）。
    payload = (b"<a href=\"http://example.com\">x</a>\n" * 24000)[:684 * 1024]
    body = (
        f"--{BOUNDARY}\r\n"
        'Content-Disposition: form-data; name="file"; filename="favorites_likebox.html"\r\n'
        "Content-Type: text/html\r\n\r\n"
    ).encode() + payload + f"\r\n--{BOUNDARY}--\r\n".encode()
    return body, {"Content-Type": f"multipart/form-data; boundary={BOUNDARY}"}


def percentile(values: list[float], q: float) -> float:
    values = sorted(values)
    return values[min(len(values) - 1, int(q * len(values)))]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="")
    ap.add_argument("--quick", action="store_true")
    args = ap.parse_args()

    # 上一轮残留的 bench 会占着 8098，新进程绑定失败后测到的其实是僵尸进程（会测出假数字）
    subprocess.run(
        ["powershell", "-NoProfile", "-Command",
         "Get-Process bench -ErrorAction SilentlyContinue | Stop-Process -Force"],
        capture_output=True,
    )
    time.sleep(0.3)

    log = ROOT / "bench" / "results" / "_server_stderr.log"
    log.parent.mkdir(parents=True, exist_ok=True)
    log.write_text("", encoding="utf-8")
    log_file = open(log, "w", encoding="utf-8")
    proc = subprocess.Popen(
        [str(EXE)], cwd=str(ROOT),
        stdout=subprocess.DEVNULL, stderr=log_file, text=True,
    )
    time.sleep(0.6)
    if proc.poll() is not None:
        log_file.close()
        print(f"bench 启动失败（8098 可能被占用），退出码 {proc.returncode}")
        return 2

    # 认领端口：必须是我们自己的子进程在监听，否则测到的可能是残留进程
    own = subprocess.run(
        ["powershell", "-NoProfile", "-Command",
         "(Get-NetTCPConnection -LocalPort 8098 -State Listen | Select-Object -First 1).OwningProcess"],
        capture_output=True, text=True,
    ).stdout.strip()
    if own != str(proc.pid):
        proc.terminate()
        log_file.close()
        print(f"8098 监听者 pid={own} 不是本次 bench pid={proc.pid}，拒绝测假数字")
        return 2
    # 样本自检（拆仓时踩过：静态根指到已删除的 likebox/web，/static/app.js 静默 404，
    # 于是“static P95 789 µs”其实是 404 的假数字）。对不上尺寸就直接判失败。
    for path, want in (("/static/app.js", 100 * 1024), ("/json", 60 * 1024)):
        try:
            conn = http.client.HTTPConnection("127.0.0.1", PORT, timeout=10)
            conn.request("GET", path)
            resp = conn.getresponse()
            body = resp.read()
            st = resp.status
            conn.close()
        except Exception as exc:  # noqa: BLE001
            st, body = 0, b""
            print(f"{path} 连不上：{exc}")
            proc.terminate()
            log_file.close()
            return 3
        if st != 200 or len(body) < want:
            print(f"{path} 样本不对：status={st} bytes={len(body)}（期望 200 且 ≥{want}）")
            proc.terminate()
            log_file.close()
            return 3

    n = {"ping": 200 if args.quick else 2000, "json": 50 if args.quick else 500,
         "static": 50 if args.quick else 500, "upload": 10 if args.quick else 100}
    try:
        for _ in range(50):
            hit("GET", "/ping")
        for _ in range(n["ping"]):
            hit("GET", "/ping")
        for _ in range(n["json"]):
            hit("GET", "/json")
        for _ in range(n["static"]):
            hit("GET", "/static/app.js")
        body, headers = multipart()
        for _ in range(n["upload"]):
            hit("POST", "/upload", body, headers)
        # 8 客户端并发用 8 个独立进程（Python 单进程 8 线程会被 GIL 限住，测的不是服务端）
        import multiprocessing as mp

        rounds = 50 if args.quick else 250
        ctx = mp.get_context("spawn")
        ps = [ctx.Process(target=_load_worker, args=(rounds,)) for _ in range(8)]
        for pr in ps:
            pr.start()
        for pr in ps:
            pr.join()
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
        log_file.close()
        out = log.read_text(encoding="utf-8")

    # 服务端自证输出三段：`bench <path> <total_us> <body_us>`。
    # 验收只认总耗时减读体耗时（= 服务端算力）；读体耗时单独作为 body_wait 记录，
    # 它是 Windows 回环上等客户端推 684KB 的时间，和框架算力无关。
    buckets: dict[str, list[float]] = {}
    waits: dict[str, list[float]] = {}
    for line in out.splitlines():
        if not line.startswith("bench "):
            continue
        parts = line.split(" ")
        if len(parts) != 4:
            continue
        _, path, total_s, body_s = parts
        total = float(total_s)
        body = float(body_s)
        buckets.setdefault(path, []).append(total - body)
        waits.setdefault(path, []).append(body)

    metrics = {}
    for path, values in buckets.items():
        metrics[path] = {
            "n": len(values),
            "p50_us": round(percentile(values, 0.5), 1),
            "p95_us": round(percentile(values, 0.95), 1),
            "p99_us": round(percentile(values, 0.99), 1),
            "max_us": round(max(values), 1),
            "body_wait_p95_us": round(percentile(waits.get(path, [0.0]), 0.95), 1),
        }

    checks = {
        "ping_p50_us": metrics.get("/ping", {}).get("p50_us"),
        "json_p95_us": metrics.get("/json", {}).get("p95_us"),
        "static_p95_us": metrics.get("/static/app.js", {}).get("p95_us"),
        "upload_p95_us": metrics.get("/upload", {}).get("p95_us"),
        "load8_p95_us": metrics.get("/load", {}).get("p95_us"),
    }
    verdict = {}
    for key, limit in LIMITS.items():
        value = checks[key]
        verdict[key] = {"value": value, "limit": limit, "pass": value is not None and value <= limit}

    result = {"when": time.strftime("%Y-%m-%d %H:%M:%S"), "server_side": metrics, "verdict": verdict,
              "all_pass": all(v["pass"] for v in verdict.values())}
    print(json.dumps(result, ensure_ascii=False, indent=1))
    if args.out:
        Path(args.out).parent.mkdir(parents=True, exist_ok=True)
        Path(args.out).write_text(json.dumps(result, ensure_ascii=False, indent=1), encoding="utf-8")
    return 0 if result["all_pass"] else 1


if __name__ == "__main__":
    sys.exit(main())
