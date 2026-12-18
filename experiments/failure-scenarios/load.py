#!/usr/bin/env python3
"""Open-loop load for the failure scenarios (README), from a pod in the
cluster, through the Gateway. Standard library only.

  --phases "0.5:120,3:600,0.5:180"   Poisson arrivals, RATE x C1 req/s for S
                                     seconds, phase after phase
  --c1 C1                            the calibrated capacity of one replica
  --lengths FILE                     (context words, generated tokens) pairs,
                                     drawn at random (../slo-autoscaling profile.py)
  --classes interactive=0.5,batch    each request gets a class with those
                                     probabilities (the rest to the last) and
                                     sends it in x-llm-d-inference-objective;
                                     none = no header (every request priority 0)
  --sampled 0.5                      share of requests whose W3C traceparent
                                     has the sampled flag (-01); the others
                                     carry one with -00. Every request carries
                                     a trace id the client chose, so client
                                     rows and traces join by id.

Every request asks for exactly `generated` tokens (ignore_eos), streams, and
is good when HTTP 200, a first chunk came, TTFT <= --ttft-slo and, with more
than one output token, TPOT <= --tpot-slo (the rule of ../trace-replay).
Each row has the wall-clock send time `t` (epoch s), so the report cuts
windows around the events run.sh writes (fault, outage, deadline).
Output: one JSON line per request ("req"), then one "summary".
"""
import argparse
import concurrent.futures as cf
import http.client
import json
import random
import secrets
import threading
import time
import urllib.parse

WORDS = (
    "cluster node pod replica service gateway router prefix cache token model "
    "request latency budget quota tenant region zone spot capacity scheduler "
    "queue kernel memory block policy cost alert probe rollout canary release "
    "metric trace span log event signal error retry backoff timeout drain"
).split()


def one(url, model, text, gen, headers, timeout):
    u = urllib.parse.urlparse(url)
    body = json.dumps({
        "model": model, "prompt": text, "max_tokens": gen, "min_tokens": gen,
        "temperature": 0, "stream": True, "ignore_eos": True,
        "stream_options": {"include_usage": True},
    })
    t0 = time.perf_counter()
    ttft, usage, resp = None, None, None
    conn = http.client.HTTPConnection(u.hostname, u.port or 80, timeout=timeout)
    try:
        conn.request("POST", "/v1/completions", body, {"Content-Type": "application/json", **headers})
        resp = conn.getresponse()
        if resp.status != 200:
            return {"code": resp.status, "error": resp.read(200).decode(errors="replace"),
                    "e2e": time.perf_counter() - t0,
                    "dropped": resp.getheader("x-llm-d-request-dropped-reason") or resp.getheader("x-gateway-request-dropped-reason")}
        while True:
            line = resp.readline()
            if not line:
                break
            if not line.startswith(b"data:") or line.startswith(b"data: [DONE]"):
                continue
            if ttft is None:
                ttft = time.perf_counter() - t0
            try:
                d = json.loads(line[5:])
                if d.get("usage"):
                    usage = d["usage"]
            except ValueError:
                pass
        e2e = time.perf_counter() - t0
    except Exception as exc:  # a failed request is a result
        r = {"code": 0, "error": f"{type(exc).__name__}: {exc}"[:200], "e2e": time.perf_counter() - t0}
        if resp is not None and resp.status == 200:
            r["after_200"] = True
            r["ttft"] = ttft
        return r
    finally:
        conn.close()
    r = {"code": 200, "ttft": ttft, "e2e": e2e}
    ct = (usage or {}).get("completion_tokens") or gen
    r["completion_tokens"] = ct
    if ttft is not None and ct > 1:
        r["tpot"] = (e2e - ttft) / (ct - 1)
    return r


def good(r, t, p):
    if r.get("code") != 200 or r.get("ttft") is None:
        return False
    if r["ttft"] > t:
        return False
    return r.get("tpot") is None or r["tpot"] <= p


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", required=True)
    ap.add_argument("--url", required=True)
    ap.add_argument("--model", required=True)
    ap.add_argument("--phases", required=True)
    ap.add_argument("--c1", type=float, required=True)
    ap.add_argument("--lengths", required=True)
    ap.add_argument("--classes", default="none")
    ap.add_argument("--sampled", type=float, default=0.0)
    ap.add_argument("--ttft-slo", type=float, required=True)
    ap.add_argument("--tpot-slo", type=float, required=True)
    ap.add_argument("--timeout", type=float, default=120)
    ap.add_argument("--seed", type=int, default=20261217)
    ap.add_argument("--workers", type=int, default=1024)
    a = ap.parse_args()
    rnd = random.Random(a.seed)
    pairs = json.load(open(a.lengths))

    plan, t = [], 0.0
    start = 0.0
    for ph in a.phases.split(","):
        x, s = ph.split(":")
        rate, end = float(x) * a.c1, start + float(s)
        t = max(t, start)
        while rate > 0:
            t += rnd.expovariate(rate)
            if t >= end:
                break
            plan.append((t, *rnd.choice(pairs)))
        t, start = end, end
    classes = [None] * len(plan)
    if a.classes != "none":
        mix = [(n, float(p)) for n, p in (x.split("=") for x in a.classes.split(",")[:-1])]
        last = a.classes.split(",")[-1].split("=")[0]
        crnd = random.Random(a.seed + 1)
        for i in range(len(plan)):
            u, acc, classes[i] = crnd.random(), 0.0, last
            for n, p in mix:
                acc += p
                if u < acc:
                    classes[i] = n
                    break
    srnd = random.Random(a.seed + 2)
    sampled = [srnd.random() < a.sampled for _ in plan]

    lock = threading.Lock()
    counts = {"n": 0, "good": 0, "codes": {}}

    def run(i, off, ctx, gen, t_send):
        trace_id = secrets.token_hex(16)
        headers = {"traceparent": f"00-{trace_id}-{secrets.token_hex(8)}-{'01' if sampled[i] else '00'}"}
        if classes[i]:
            headers["x-llm-d-inference-objective"] = classes[i]
        text = f"Request {i}. " + " ".join(rnd.choice(WORDS) for _ in range(max(1, ctx)))
        r = one(a.url, a.model, text, gen, headers, a.timeout)
        r.update(name=a.name, i=i, t=round(t_send, 3), offset=round(off, 3), context=ctx, generated=gen,
                 cls=classes[i], trace_id=trace_id, sampled=sampled[i])
        r["good"] = good(r, a.ttft_slo, a.tpot_slo)
        with lock:
            counts["n"] += 1
            counts["good"] += r["good"]
            counts["codes"][str(r["code"])] = counts["codes"].get(str(r["code"]), 0) + 1
            print(json.dumps({"req": r}), flush=True)

    t0 = time.perf_counter()
    w0 = time.time()
    print(json.dumps({"start": w0, "planned": len(plan), "phases": a.phases, "c1": a.c1}), flush=True)
    with cf.ThreadPoolExecutor(a.workers) as ex:
        for i, (off, c, g) in enumerate(plan):
            d = off - (time.perf_counter() - t0)
            if d > 0:
                time.sleep(d)
            ex.submit(run, i, off, c, g, w0 + (time.perf_counter() - t0))
    print(json.dumps({"summary": {"name": a.name, "requests": counts["n"], "good": counts["good"],
                                  "codes": counts["codes"], "start": w0, "end": time.time()}}), flush=True)


if __name__ == "__main__":
    main()
