#!/usr/bin/env python3
"""Small requests against one entry point, for what loadgen.py does not
measure: the cost of the hop (latency mode), availability while the endpoint
picker is down (steady mode) and routing between two pools (pools mode).

Runs in a pod, as loadgen.py does. Standard library only. Prints one JSON
line per request ("req") and one summary ("summary"); timestamps are epoch
seconds from the node's clock, the same clock run.sh writes its events with.
"""
import argparse
import concurrent.futures as cf
import http.client
import json
import math
import re
import threading
import time
import urllib.parse
import urllib.request


def one(url, model, header_model, timeout):
    u = urllib.parse.urlparse(url)
    body = json.dumps({"model": model, "prompt": "ping", "max_tokens": 1,
                       "temperature": 0, "ignore_eos": True})
    headers = {"Content-Type": "application/json"}
    if header_model:
        # What the Body-Based Router would set from the body; set by the
        # client here (README, limits).
        headers["X-Gateway-Base-Model-Name"] = header_model
    t = time.time()
    t0 = time.perf_counter()
    conn = http.client.HTTPConnection(u.hostname, u.port or 80, timeout=timeout)
    try:
        conn.request("POST", "/v1/completions", body, headers)
        r = conn.getresponse()
        data = r.read()
        out = {"t": t, "code": r.status, "ms": (time.perf_counter() - t0) * 1000, "model": model}
        if r.status != 200:
            out["error"] = data[:200].decode(errors="replace")
        return out
    except Exception as exc:  # a failed request is a result
        return {"t": t, "code": 0, "ms": (time.perf_counter() - t0) * 1000, "model": model,
                "error": str(exc)[:200]}
    finally:
        conn.close()


def pct(xs, p):
    if not xs:
        return None
    xs = sorted(xs)
    return round(xs[min(len(xs) - 1, math.ceil(p / 100 * len(xs)) - 1)], 3)


def successes(target):
    with urllib.request.urlopen(f"http://{target}/metrics", timeout=10) as r:
        text = r.read().decode()
    n = 0.0
    for line in text.splitlines():
        m = re.match(r"^vllm:request_success_total(\{[^}]*\})?\s+([0-9.eE+-]+)", line)
        if m:
            n += float(m.group(2))
    return n


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", required=True, choices=["latency", "steady", "pools"])
    ap.add_argument("--arm", required=True)
    ap.add_argument("--url", required=True)
    ap.add_argument("--model", required=True)
    ap.add_argument("--requests", type=int, default=300, help="latency and pools modes")
    ap.add_argument("--warmup", type=int, default=20, help="latency mode, not counted")
    ap.add_argument("--rate", type=float, default=5.0, help="steady mode, requests per second")
    ap.add_argument("--seconds", type=float, default=120.0, help="steady mode, duration")
    ap.add_argument("--model-b", default="", help="pools mode: second pool's model")
    ap.add_argument("--pods-a", default="", help="pools mode: ip:port of pool A servers")
    ap.add_argument("--pods-b", default="", help="pools mode: ip:port of pool B servers")
    ap.add_argument("--timeout", type=float, default=10.0)
    a = ap.parse_args()
    rows = []

    if a.mode == "latency":
        # One request at a time: the added latency of the hop, not queueing.
        for _ in range(a.warmup):
            one(a.url, a.model, "", a.timeout)
        for _ in range(a.requests):
            r = one(a.url, a.model, "", a.timeout)
            rows.append(r)
            print(json.dumps({"req": r}), flush=True)
    elif a.mode == "steady":
        # Open loop at a fixed rate: a slow or failing gateway does not slow
        # the probe down, so the outage window keeps its request count.
        lock = threading.Lock()
        with cf.ThreadPoolExecutor(64) as ex:
            futs = []
            start = time.perf_counter()
            i = 0
            while time.perf_counter() - start < a.seconds:
                futs.append(ex.submit(one, a.url, a.model, "", a.timeout))
                i += 1
                time.sleep(max(0.0, start + i / a.rate - time.perf_counter()))
            for f in cf.as_completed(futs):
                r = f.result()
                with lock:
                    rows.append(r)
                    print(json.dumps({"req": r}), flush=True)
    else:
        pods_a, pods_b = a.pods_a.split(","), a.pods_b.split(",")
        before = {p: successes(p) for p in pods_a + pods_b}
        sent = {"a": 0, "b": 0}
        for i in range(a.requests):
            if i % 2:
                r = one(a.url, a.model_b, a.model_b, a.timeout); r["pool"] = "b"
            else:
                r = one(a.url, a.model, "", a.timeout); r["pool"] = "a"
            sent[r["pool"]] += 1
            rows.append(r)
            print(json.dumps({"req": r}), flush=True)
        time.sleep(2)
        after = {p: successes(p) for p in pods_a + pods_b}
        served = {"a": sum(after[p] - before[p] for p in pods_a),
                  "b": sum(after[p] - before[p] for p in pods_b)}

    ok = [r for r in rows if r["code"] == 200]
    summary = {
        "mode": a.mode, "arm": a.arm, "requests": len(rows), "ok": len(ok),
        "failed": len(rows) - len(ok),
        "failures": dict(__import__("collections").Counter(
            f'{r["code"]} {r.get("error", "")[:80]}'.strip() for r in rows if r["code"] != 200)),
        "ms_p50": pct([r["ms"] for r in ok], 50), "ms_p90": pct([r["ms"] for r in ok], 90),
        "ms_p99": pct([r["ms"] for r in ok], 99),
    }
    if a.mode == "pools":
        summary.update(sent=sent, served=served)
    print(json.dumps({"summary": summary}), flush=True)


if __name__ == "__main__":
    main()
