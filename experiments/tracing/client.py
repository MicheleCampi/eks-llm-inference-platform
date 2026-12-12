#!/usr/bin/env python3
"""Load with W3C trace context, then the traces read back from Jaeger.

Runs in the cluster (a pod). Every request carries a traceparent whose trace
id the client chose, so each client measurement (TTFT, end to end) joins its
trace exactly, without matching on time. Phases (README.md):
  low     30 requests, one at a time: the breakdown with no queue
  burst   96 requests, 16 at a time on 2 replicas: above capacity
  ab      3 blocks of 24 sampled and 24 unsampled requests, 4 at a time,
          order alternated per block: what tracing costs
Sampled requests carry flags 01, unsampled 00 (Envoy, EPP and vLLM follow the
client's decision, as a production edge would after its sampler).
Output: one JSON line per request ("req") and per phase ("summary").
Standard library only.
"""
import argparse
import concurrent.futures as cf
import http.client
import json
import os
import random
import sys
import time
import urllib.request

WORDS = (
    "cluster node pod replica service gateway router token model request "
    "latency budget quota tenant region zone capacity scheduler queue kernel "
    "memory block policy cost alert probe rollout canary release image digest "
    "metric trace span log event signal error retry timeout drain label owner "
    "decode prefill batch stream engine worker thread core socket upgrade"
).split()


def prompt(rng, n):
    return " ".join(rng.choice(WORDS) for _ in range(n)) + ". Summarize."


def one(url, model, text, max_tokens, sampled):
    tid, sid = os.urandom(16).hex(), os.urandom(8).hex()
    tp = f"00-{tid}-{sid}-{'01' if sampled else '00'}"
    body = json.dumps({"model": model, "prompt": text, "max_tokens": max_tokens,
                       "temperature": 0, "stream": True, "ignore_eos": True})
    host, port = url.split("//")[1].split(":")
    t0 = time.perf_counter()
    ttft, code, err = None, None, None
    conn = http.client.HTTPConnection(host, int(port), timeout=600)
    try:
        conn.request("POST", "/v1/completions", body,
                     {"Content-Type": "application/json", "traceparent": tp})
        resp = conn.getresponse()
        code = resp.status
        while True:
            line = resp.readline()
            if not line:
                break
            if ttft is None and line.startswith(b"data: ") and b'"text"' in line:
                ttft = time.perf_counter() - t0
    except Exception as e:  # noqa: BLE001 - every failure is a data point
        err = repr(e)
    finally:
        conn.close()
    return {"trace_id": tid, "sampled": sampled, "code": code, "error": err,
            "ttft_s": ttft, "e2e_s": time.perf_counter() - t0, "start": t0}


def run(url, model, rng, n, conc, sampled, words, max_tokens):
    texts = [prompt(rng, words) for _ in range(n)]
    with cf.ThreadPoolExecutor(conc) as ex:
        return list(ex.map(lambda t: one(url, model, t, max_tokens, sampled), texts))


def tag(span, key):
    for t in span.get("tags", []):
        if t["key"] == key:
            return t["value"]
    return None


def trace(jaeger, tid):
    try:
        with urllib.request.urlopen(f"{jaeger}/api/traces/{tid}", timeout=10) as r:
            data = json.load(r)["data"]
    except Exception:  # noqa: BLE001 - absent trace is a result
        return None
    return data[0] if data else None


def join(rec, t):
    """What the trace says about one request."""
    if t is None:
        rec["trace"] = None
        return rec
    procs = {k: v["serviceName"] for k, v in t["processes"].items()}
    spans = t["spans"]
    services = sorted({procs[s["processID"]] for s in spans})
    by_id = {s["spanID"]: s for s in spans}
    v = [s for s in spans if procs[s["processID"]] == "vllm"]
    envoy = [s for s in spans if procs[s["processID"]] == "envoy-proxy"]
    epp = [s for s in spans if procs[s["processID"]].startswith("llm-d-router")]
    out = {"services": services, "spans": len(spans)}
    if v:
        s = v[0]
        parents = [r["spanID"] for r in s.get("references", []) if r["refType"] == "CHILD_OF"]
        out["vllm_parent_service"] = procs[by_id[parents[0]]["processID"]] if parents and parents[0] in by_id else None
        for k in ("time_in_queue", "time_to_first_token", "time_in_model_prefill",
                  "time_in_model_decode", "e2e"):
            x = tag(s, f"gen_ai.latency.{k}")
            out[k] = float(x) if x is not None else None
        out["prompt_tokens"] = tag(s, "gen_ai.usage.prompt_tokens")
    if envoy:
        out["envoy_ms"] = max(s["duration"] for s in envoy) / 1000
    if epp:
        roots = [s for s in epp if not any(r["spanID"] in {e["spanID"] for e in epp}
                                           for r in s.get("references", []))]
        out["epp_ms"] = sum(s["duration"] for s in roots) / 1000
        out["epp_ops"] = sorted({s["operationName"] for s in epp})
        # Amendment 1: the root EPP span ("request") lasts as long as the
        # ext_proc stream, i.e. the whole request; the routing decision is
        # the time of each operation, kept by name (longest instance).
        ops = {}
        for s in epp:
            ops[s["operationName"]] = max(ops.get(s["operationName"], 0), s["duration"] / 1000)
        out["epp_op_ms"] = ops
    rec["trace"] = out
    return rec


def pct(xs, p):
    xs = sorted(x for x in xs if x is not None)
    return xs[min(len(xs) - 1, int(p * len(xs)))] if xs else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", required=True)
    ap.add_argument("--jaeger", required=True)
    ap.add_argument("--model", required=True)
    ap.add_argument("--words", type=int, default=200)
    ap.add_argument("--max-tokens", type=int, default=32)
    a = ap.parse_args()
    rng = random.Random(20261212)
    run(a.url, a.model, rng, 4, 2, False, a.words, a.max_tokens)  # warm, not measured
    phases = [("low", 30, 1, [True]), ("burst", 96, 16, [True]),
              ("ab-1", 24, 4, [True, False]), ("ab-2", 24, 4, [False, True]),
              ("ab-3", 24, 4, [True, False])]
    recs = []
    for name, n, conc, arms in phases:
        for sampled in arms:
            for r in run(a.url, a.model, rng, n, conc, sampled, a.words, a.max_tokens):
                r["phase"] = name.split("-")[0]
                r["block"] = name
                recs.append(r)
            print(json.dumps({"progress": name, "sampled": sampled, "done": len(recs)}), file=sys.stderr, flush=True)
    time.sleep(20)  # BatchSpanProcessor exports every 5 s; Envoy flushes every 5 s
    for r in recs:
        if r["sampled"]:
            t = None
            for _ in range(3):
                t = trace(a.jaeger, r["trace_id"])
                if t and any(s for s in t["spans"]) and len({p["serviceName"] for p in t["processes"].values()}) >= 3:
                    break
                time.sleep(10)
            join(r, t)
        else:
            t = trace(a.jaeger, r["trace_id"])
            r["trace_present"] = t is not None and bool(t.get("spans"))
        print(json.dumps({"req": r}))
    for ph in ("low", "burst", "ab"):
        for sampled in (True, False):
            rs = [r for r in recs if r["phase"] == ph and r["sampled"] == sampled]
            if not rs:
                continue
            ok = [r for r in rs if r["code"] == 200 and r["error"] is None]
            print(json.dumps({"summary": {"phase": ph, "sampled": sampled, "n": len(rs), "ok": len(ok),
                                          "ttft_p50": pct([r["ttft_s"] for r in ok], 0.5),
                                          "ttft_p90": pct([r["ttft_s"] for r in ok], 0.9),
                                          "e2e_p50": pct([r["e2e_s"] for r in ok], 0.5)}}))


if __name__ == "__main__":
    main()
