#!/usr/bin/env python3
"""Traffic driver of the soak (README "Traffic", "SLIs and SLOs"): replays the
week schedule on the wall clock, open loop, forever, and is the client that
measures the SLIs. Standard library only; runs in a pod (python slim image).

Clock: the schedule's offsets are seconds from Monday 00:00 UTC of a trace
week (trace_week.py). At wall time t the driver sends the requests whose
offset equals t's seconds since its own Monday 00:00 UTC, so week 2 of the
soak replays week 1 exactly. A restart resumes at the current time: what was
due while it was down is not sent (the gap shows as SoakTelemetryAbsent and
in the per-request log).

Each request: streaming completion through ROUTER_URL, exactly `gen` tokens
(ignore_eos, min_tokens), a prompt of `ctx` words that starts with the
request's index in the week (unique, identical in both weeks), header
x-llm-d-inference-objective = workload. First attempt only, no retries.
Outcome: error (not HTTP 200, connection error, or stream without a final
chunk), slow (available but TTFT > T or TPOT > P), good.

Surge (chaos C7): if CONTROL_DIR/surge holds "FACTOR UNTIL_EPOCH", every
scheduled request is sent FACTOR times (integer) until UNTIL_EPOCH.

Probe: one request (16 words, 4 tokens) every 30 s on the same path, counted
apart (soak_probe_total), not part of the SLIs.

Outputs: Prometheus text on :9100/metrics, and one JSON line per request in
DATA_DIR/requests-YYYY-MM-DD.jsonl (UTC day of sending).
"""
import bisect
import concurrent.futures as cf
import gzip
import http.client
import http.server
import json
import os
import random
import threading
import time
import urllib.parse

ROUTER_URL = os.environ.get("ROUTER_URL", "http://router-epp.soak:8081")
MODEL = os.environ.get("MODEL", "Qwen/Qwen2.5-0.5B-Instruct")
SCHEDULE = os.environ.get("SCHEDULE", "/soak/schedule.csv.gz")
DATA_DIR = os.environ.get("DATA_DIR", "/soak/data")
CONTROL_DIR = os.environ.get("CONTROL_DIR", "/soak/control")
T = float(os.environ["SLO_TTFT_S"])
P = float(os.environ["SLO_TPOT_S"])
MAX_WORKERS = int(os.environ.get("MAX_WORKERS", "512"))
LATE_S = 1.0
WEEK = 7 * 86400
WORKLOADS = ("chat", "code")
OUTCOMES = ("good", "slow", "error")
TTFT_BUCKETS = (0.1, 0.25, 0.5, 1.0, 2.0, 4.0, 8.0, 16.0, 32.0)

WORDS = (
    "cluster node pod replica service gateway router prefix cache token model "
    "request latency budget quota tenant region zone spot capacity scheduler "
    "queue kernel memory block policy cost alert probe rollout canary release "
    "image digest chart value secret network ingress egress volume storage disk "
    "metric trace span log event signal error retry backoff timeout drain "
    "taint label selector owner team project account invoice credit forecast "
    "decode prefill batch stream engine worker thread core socket host guest "
    "upgrade version pin patch review merge branch commit test suite runner"
).split()


class Metrics:
    def __init__(self):
        self.lock = threading.Lock()
        self.req = {(w, o): 0 for w in WORKLOADS for o in OUTCOMES}
        self.tokens = {(w, o): 0 for w in WORKLOADS for o in OUTCOMES}
        self.late = {w: 0 for w in WORKLOADS}
        self.sent = {w: 0 for w in WORKLOADS}
        self.ttft = {w: [0] * (len(TTFT_BUCKETS) + 1) for w in WORKLOADS}
        self.ttft_sum = {w: 0.0 for w in WORKLOADS}
        self.probe = {o: 0 for o in ("ok", "error")}
        self.inflight = 0
        self.surge = 1
        self.started = time.time()

    def record(self, w, outcome, tokens, ttft):
        with self.lock:
            self.req[(w, outcome)] += 1
            self.tokens[(w, outcome)] += tokens
            if ttft is not None:
                i = bisect.bisect_left(TTFT_BUCKETS, ttft)
                self.ttft[w][i] += 1
                self.ttft_sum[w] += ttft

    def text(self):
        out = []
        with self.lock:
            out.append("# TYPE soak_requests_total counter")
            for (w, o), v in self.req.items():
                out.append(f'soak_requests_total{{workload="{w}",outcome="{o}"}} {v}')
            out.append("# TYPE soak_generated_tokens_total counter")
            for (w, o), v in self.tokens.items():
                out.append(f'soak_generated_tokens_total{{workload="{w}",outcome="{o}"}} {v}')
            out.append("# TYPE soak_requests_sent_total counter")
            for w, v in self.sent.items():
                out.append(f'soak_requests_sent_total{{workload="{w}"}} {v}')
            out.append("# TYPE soak_requests_late_total counter")
            for w, v in self.late.items():
                out.append(f'soak_requests_late_total{{workload="{w}"}} {v}')
            out.append("# TYPE soak_ttft_seconds histogram")
            for w in WORKLOADS:
                acc = 0
                for b, c in zip(TTFT_BUCKETS, self.ttft[w]):
                    acc += c
                    out.append(f'soak_ttft_seconds_bucket{{workload="{w}",le="{b}"}} {acc}')
                acc += self.ttft[w][-1]
                out.append(f'soak_ttft_seconds_bucket{{workload="{w}",le="+Inf"}} {acc}')
                out.append(f'soak_ttft_seconds_count{{workload="{w}"}} {acc}')
                out.append(f'soak_ttft_seconds_sum{{workload="{w}"}} {self.ttft_sum[w]:.6f}')
            out.append("# TYPE soak_probe_total counter")
            for o, v in self.probe.items():
                out.append(f'soak_probe_total{{outcome="{o}"}} {v}')
            out.append("# TYPE soak_inflight_requests gauge")
            out.append(f"soak_inflight_requests {self.inflight}")
            out.append("# TYPE soak_surge_factor gauge")
            out.append(f"soak_surge_factor {self.surge}")
            out.append("# TYPE soak_slo_threshold_seconds gauge")
            out.append(f'soak_slo_threshold_seconds{{sli="ttft"}} {T}')
            out.append(f'soak_slo_threshold_seconds{{sli="tpot"}} {P}')
        return "\n".join(out) + "\n"


M = Metrics()


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/metrics":
            self.send_response(404)
            self.end_headers()
            return
        body = M.text().encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


def prompt(index, n_words):
    rnd = random.Random(index)
    return f"Request {index}. " + " ".join(rnd.choice(WORDS) for _ in range(max(1, n_words)))


def complete(text, gen, workload):
    """One streaming completion. Returns (status, ttft, tpot, completion_tokens, error)."""
    u = urllib.parse.urlparse(ROUTER_URL)
    body = json.dumps({
        "model": MODEL, "prompt": text, "max_tokens": gen, "min_tokens": gen,
        "temperature": 0, "stream": True, "ignore_eos": True,
        "stream_options": {"include_usage": True},
    })
    t0 = time.perf_counter()
    ttft = None
    usage = None
    done = False
    conn = http.client.HTTPConnection(u.hostname, u.port or 80, timeout=300)
    try:
        conn.request("POST", "/v1/completions", body, {
            "Content-Type": "application/json", "x-llm-d-inference-objective": workload})
        resp = conn.getresponse()
        if resp.status != 200:
            resp.read()
            return resp.status, None, None, 0, f"http {resp.status}"
        for raw in resp:
            line = raw.strip()
            if not line.startswith(b"data:"):
                continue
            data = line[5:].strip()
            if data == b"[DONE]":
                done = True
                break
            chunk = json.loads(data)
            if ttft is None and chunk.get("choices"):
                ttft = time.perf_counter() - t0
            if chunk.get("usage"):
                usage = chunk["usage"]
        end = time.perf_counter()
    except Exception as e:  # connection reset, timeout, bad JSON: all are errors
        return 0, ttft, None, 0, type(e).__name__
    finally:
        conn.close()
    if not done or ttft is None or usage is None:
        return 200, ttft, None, 0, "incomplete stream"
    n = usage.get("completion_tokens", 0)
    tpot = (end - t0 - ttft) / (n - 1) if n > 1 else None
    return 200, ttft, tpot, n, None


def day_file(epoch):
    return os.path.join(DATA_DIR, time.strftime("requests-%Y-%m-%d.jsonl", time.gmtime(epoch)))


LOG_LOCK = threading.Lock()


def log_row(row):
    line = json.dumps(row, separators=(",", ":")) + "\n"
    with LOG_LOCK:
        with open(day_file(row["sent"]), "a") as f:
            f.write(line)


def run_one(index, copy, workload, ctx, gen, due):
    sent = time.time()
    lateness = sent - due
    with M.lock:
        M.inflight += 1
        M.sent[workload] += 1
        if lateness > LATE_S:
            M.late[workload] += 1
    status, ttft, tpot, n, err = complete(prompt(index, ctx), gen, workload)
    with M.lock:
        M.inflight -= 1
    if err:
        outcome = "error"
    elif ttft > T or (tpot is not None and tpot > P):
        outcome = "slow"
    else:
        outcome = "good"
    M.record(workload, outcome, n, ttft)
    log_row({"i": index, "c": copy, "w": workload, "sent": round(sent, 3), "late": round(lateness, 3),
             "ctx": ctx, "gen": gen, "status": status, "ttft": ttft and round(ttft, 4),
             "tpot": tpot and round(tpot, 5), "n": n, "o": outcome, "err": err})


def probe_loop():
    while True:
        status, ttft, _, _, err = complete(prompt(-1, 16), 4, "probe")
        with M.lock:
            M.probe["error" if err else "ok"] += 1
        time.sleep(30)


def load_schedule():
    offs, rows = [], []
    with gzip.open(SCHEDULE, "rt") as f:
        header = f.readline().strip().split(",")
        assert header == ["offset", "workload", "ctx", "gen"], header
        for line in f:
            o, w, c, g = line.rstrip().split(",")
            offs.append(float(o))
            rows.append((w, int(c), int(g)))
    return offs, rows


def surge_factor(now):
    try:
        factor, until = open(os.path.join(CONTROL_DIR, "surge")).read().split()
        return int(factor) if now < float(until) else 1
    except (OSError, ValueError):
        return 1


def week_start(epoch):
    # Monday 00:00 UTC of the week that contains epoch (1970-01-01 was a Thursday).
    days = int(epoch // 86400)
    return (days - (days + 3) % 7) * 86400


def main():
    os.makedirs(DATA_DIR, exist_ok=True)
    offs, rows = load_schedule()
    threading.Thread(target=http.server.ThreadingHTTPServer(("", 9100), Handler).serve_forever, daemon=True).start()
    threading.Thread(target=probe_loop, daemon=True).start()
    pool = cf.ThreadPoolExecutor(max_workers=MAX_WORKERS)
    print(json.dumps({"event": "start", "requests_per_week": len(rows), "T": T, "P": P, "router": ROUTER_URL}), flush=True)
    now = time.time()
    base = week_start(now)
    i = bisect.bisect_left(offs, now - base)
    while True:
        if i >= len(offs):
            base += WEEK
            i = 0
        due = base + offs[i]
        wait = due - time.time()
        if wait > 0:
            time.sleep(min(wait, 1.0))
            continue
        w, c, g = rows[i]
        factor = surge_factor(due)
        M.surge = factor
        for copy in range(factor):
            # The index is the position in the week: identical in both weeks.
            pool.submit(run_one, i, copy, w, c, g, due)
        i += 1


if __name__ == "__main__":
    main()
