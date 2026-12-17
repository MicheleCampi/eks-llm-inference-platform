#!/usr/bin/env python3
"""Tables and verdicts of the SLO loop (README.md) from run.sh's results/.
The thresholds are README.md's, written before any run; this script only
applies them.
Usage: report.py RESULTS_DIR [RESULTS_DIR ...]   (one directory per job)
       report.py --one RESULTS_DIR/NAME           (one block, after an arm or drill)"""
import datetime as dt
import glob
import json
import math
import os
import sys

WARMUP_S, WINDOW_S = 300, 2700       # README "Load"
BUDGET = 0.01
MAX_REPLICAS = 4
FLAP_S = 300                         # H4: a scale-down undone within 5 minutes
FOLLOW_S = 30                        # H5
FB_DESIRED_S, FB_CLEAR_S = 120, 120  # H6
DCGM_UP_S = 90                       # H7


def jl(path):
    return [json.loads(l) for l in open(path) if l.strip()] if os.path.exists(path) else []


def pct(xs, p):
    if not xs:
        return None
    xs = sorted(xs)
    return xs[min(len(xs) - 1, math.ceil(p / 100 * len(xs)) - 1)]


def f(x, nd=2):
    return "n/a" if x is None else (f"{x:.{nd}f}" if isinstance(x, float) else str(x))


def epoch(s):
    return dt.datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc).timestamp()


def live(s):
    return [p for p in s.get("pods", []) if not p["terminating"]]


def reqs(base):
    rows, summ = [], {}
    for l in open(base + ".jsonl"):
        if l.startswith('{"req"'):
            rows.append(json.loads(l)["req"])
        elif l.startswith('{"summary"'):
            summ = json.loads(l)["summary"]
    return rows, summ


def first_ready(samples):
    out = {}
    for s in samples:
        for p in s.get("pods", []):
            if p["ready"] and p["name"] not in out:
                out[p["name"]] = s["t"]
    return out


def arm(base):
    meta = json.load(open(base + ".meta.json"))
    rows, summ = reqs(base)
    t0 = epoch(meta["started"])
    a, b = t0 + WARMUP_S, t0 + WINDOW_S
    m = [r for r in rows if r.get("offset") is not None and r["offset"] >= WARMUP_S]
    bad = sum(not r["good"] for r in m)
    ok = [r for r in m if r.get("code") == 200 and r.get("ttft") is not None]
    samples = jl(base + ".samples.jsonl")
    win = [s for s in samples if a <= s["t"] <= b]
    rs = sum((y["t"] - x["t"]) * len(x.get("pods", [])) for x, y in zip(win, win[1:]))
    desired = [(s["t"], s["hpa"]["desired"]) for s in samples if s.get("hpa", {}).get("desired") is not None and t0 <= s["t"] <= b]
    ups, downs, flaps, last_down = 0, 0, 0, None
    for (t1, d1), (t2, d2) in zip(desired, desired[1:]):
        if d2 > d1:
            ups += 1
            if last_down is not None and t2 - last_down <= FLAP_S:
                flaps += 1
        elif d2 < d1:
            downs += 1
            last_down = t2
    max_live = max((len(live(s)) for s in samples if t0 <= s["t"] <= b), default=None)
    # H5: pods that became Ready after the replay started, against their own counter.
    served = {}
    if os.path.exists(base + ".served.json"):
        for r in json.load(open(base + ".served.json"))["data"]["result"]:
            served[r["metric"].get("pod")] = next((float(t) for t, v in r["values"] if float(v) > 0), None)
    follow = []
    for pod, r_t in sorted(first_ready(samples).items(), key=lambda kv: kv[1]):
        if r_t <= t0:
            continue
        ready_long = any(s["t"] - r_t >= 60 and any(p["name"] == pod and p["ready"] for p in s["pods"]) for s in samples)
        s_t = served.get(pod)
        follow.append({"pod": pod, "ready_s": round(r_t - t0), "first_served_after_ready_s":
                       None if s_t is None else round(s_t - r_t, 1), "ready_60s": ready_long})
    seg = []
    for k in range(WARMUP_S, WINDOW_S, 300):
        xs = [r for r in rows if r.get("offset") is not None and k <= r["offset"] < k + 300]
        ss = [s for s in samples if t0 + k <= s["t"] < t0 + k + 300]
        seg.append({"from_min": k // 60, "offered_rps": round(len(xs) / 300, 2),
                    "ready_mean": round(sum(sum(p["ready"] for p in live(s)) for s in ss) / len(ss), 2) if ss else None,
                    "bad_pct": round(100 * sum(not r["good"] for r in xs) / len(xs), 2) if xs else None})
    epp = {}
    if os.path.exists(base + ".epp.json"):
        try:
            for r in json.load(open(base + ".epp.json"))["data"]["result"]:
                vals = [float(v) for t, v in r["values"] if a <= float(t) <= b]
                if vals:
                    epp[r["metric"]["__name__"]] = round(sum(vals) / len(vals), 3)
        except (ValueError, KeyError):
            pass
    return {"name": meta["name"], "arm": meta["arm"], "c1": meta.get("c1"), "requests": len(m), "good": len(m) - bad,
            "budget": (bad / len(m)) / BUDGET if m else None,
            "ttft_p50": pct([r["ttft"] for r in ok], 50), "ttft_p99": pct([r["ttft"] for r in ok], 99),
            "replica_s": round(rs), "mean_pods": round(rs / (win[-1]["t"] - win[0]["t"]), 2) if len(win) > 1 else None,
            "max_live": max_live, "ups": ups, "downs": downs, "flaps": flaps, "follow": follow, "segments": seg,
            "epp": epp, "lag_p99": summ.get("dispatch_lag_p99"),
            "codes": {str(c): sum(1 for r in m if r.get("code") == c) for c in sorted({r.get("code") for r in m}, key=str)}}


def events(base):
    return {e["event"]: e["t"] for e in jl(base + ".events.jsonl")}


def fallback(base):
    ev, samples = events(base), jl(base + ".samples.jsonl")
    rows, _ = reqs(base)
    down, ready = ev.get("prom_down"), ev.get("prom_ready")
    to4 = next((s["t"] - down for s in samples if s["t"] >= down and s.get("hpa", {}).get("desired") == MAX_REPLICAS
                and s.get("so", {}).get("Fallback") == "True"), None)
    removed, prev = 0, None
    for s in samples:
        if down <= s["t"] <= ready:
            n = len(live(s))
            removed += sum(p["terminating"] for p in s["pods"])
            if prev is not None and n < prev:
                removed += prev - n
            prev = n
    clear = next((s["t"] - ready for s in samples if s["t"] >= ready and s.get("so", {}).get("Fallback") != "True"), None)
    r0 = ev.get("replay_start")
    xs = [r for r in rows if r.get("offset") is not None and down - r0 <= r["offset"] <= ready + 60 - r0]
    gf = sum(r["good"] for r in xs) / len(xs) if xs else None
    max_ready = max((sum(p["ready"] for p in live(s)) for s in samples if down <= s["t"] <= ready + 60), default=None)
    return {"name": os.path.basename(base), "desired_4_after_s": None if to4 is None else round(to4),
            "pods_removed_while_blind": removed, "fallback_cleared_after_s": None if clear is None else round(clear),
            "prometheus_down_s": round(ready - down) if down and ready else None,
            "window_requests": len(xs), "window_good_fraction": None if gf is None else round(gf, 4),
            "max_ready_in_window": max_ready}


def dcgm(base):
    ev, samples = events(base), jl(base + ".samples.jsonl")
    pod = json.load(open(base + ".pod.json"))["pod"]
    series = json.load(open(base + ".series.json"))["data"]["result"]
    labels = series[0]["metric"] if series else {}
    inj, clr = ev["inject"], ev["clear"]
    up = next((s["t"] - inj for s in samples if s["t"] >= inj and (s.get("hpa", {}).get("desired") or 0) >= 2), None)
    early = any(p["terminating"] for s in samples if clr <= s["t"] <= clr + 240 for p in s["pods"]) or \
        any(len(live(s)) < 2 for s in samples if clr + 30 <= s["t"] <= clr + 240)
    back = next((round(s["t"] - clr) for s in samples if s["t"] >= clr and len(live(s)) == 1), None)
    return {"name": os.path.basename(base), "pod": pod, "labels_ok": labels.get("pod") == pod and labels.get("namespace") == "bench",
            "labels": {k: labels.get(k) for k in ("pod", "namespace", "UUID", "modelName", "job")},
            "desired_2_after_s": None if up is None else round(up), "scale_down_before_300s": early,
            "back_to_1_after_clear_s": back}


def kind_of(base):
    m = json.load(open(base + ".meta.json"))
    return m.get("drill") or "arm"


def main():
    if sys.argv[1] == "--one":
        base = sys.argv[2]
        k = kind_of(base)
        r = arm(base) if k == "arm" else fallback(base) if k == "fallback" else dcgm(base)
        r.pop("segments", None)
        print(json.dumps(r))
        return
    jobs = {}
    for d in sys.argv[1:]:
        name = os.path.basename(os.path.normpath(d))
        jobs[name] = {"arms": [], "fallback": [], "dcgm": [], "c1": None}
        if os.path.exists(os.path.join(d, "c1.json")):
            jobs[name]["c1"] = json.load(open(os.path.join(d, "c1.json")))
        for m in sorted(glob.glob(os.path.join(d, "*.meta.json"))):
            base = m[:-len(".meta.json")]
            k = kind_of(base)
            try:
                jobs[name]["arms" if k == "arm" else k].append(arm(base) if k == "arm" else fallback(base) if k == "fallback" else dcgm(base))
            except Exception as exc:  # a broken result is reported, not hidden
                print(f"- {base}: not readable ({exc})")
    out2, best = [], None
    # Amendment 2: the frontier of fixed targets.
    targets = sorted({r["arm"] for J in jobs.values() for r in J["arms"] if r["arm"].startswith("slo-t")},
                     key=lambda a: float(a[5:]))
    if targets:
        out2.append("## Amendment 2: fixed targets\n")
        out2.append("| target | job | budget burned | replica-s vs fixed | flaps | max pods |")
        out2.append("|---|---|---|---|---|---|")
        for t in targets:
            ok_all = True
            for job, J in sorted(jobs.items()):
                by = {r["arm"]: r for r in J["arms"]}
                s, fx = by.get(t), by.get("fixed")
                if not s or not fx:
                    ok_all = False
                    continue
                ratio = s["replica_s"] / fx["replica_s"]
                ok_all &= s["budget"] is not None and s["budget"] <= 1.0
                out2.append(f"| {t[5:]} | {job} | {f(100 * s['budget'], 1)} % | {ratio:.2f}x | {s['flaps']} | {s['max_live']} |")
            if ok_all:
                best = t
        out2.append(f"\nOperating point (the largest target whose budget burned is <= 100 % in every job): "
              f"{best[5:] if best else 'none'}\n")
    print("# SLO autoscaling loop\n")
    print(f"SLO TTFT <= 1.0 s and TPOT <= 0.15 s; budget {BUDGET:.0%}; measured window {WARMUP_S}-{WINDOW_S} s of the replay.\n")
    h = {k: [] for k in ("H1", "H2", "H3", "H4", "H5", "H6", "H7")}
    for job, J in sorted(jobs.items()):
        print(f"## {job}\n")
        if J["c1"]:
            print(f"C1 = {J['c1']['c1']} req/s per replica (ladder {J['c1']['rates']}, {J['c1']['ladder_s']} s each); "
                  f"in-flight target {J['c1'].get('inflight_at_c1', '3 (0.75 x batch, before amendment 1)')}\n")
        if J["arms"]:
            print("| arm | requests | good | budget burned | TTFT p50 / p99 s | replica-s | mean pods | max pods | ups / downs / flaps | EPP avg queue / running / kv | dispatch lag p99 s | codes |")
            print("|---|---|---|---|---|---|---|---|---|---|---|---|")
            for r in J["arms"]:
                e = r["epp"]
                print(f"| {r['name']} | {r['requests']} | {r['good']} | {f(100 * r['budget'] if r['budget'] is not None else None, 1)} % | "
                      f"{f(r['ttft_p50'], 3)} / {f(r['ttft_p99'], 3)} | {r['replica_s']} | {f(r['mean_pods'])} | {r['max_live']} | "
                      f"{r['ups']} / {r['downs']} / {r['flaps']} | {f(e.get('llm_d_epp_average_queue_size'))} / "
                      f"{f(e.get('llm_d_epp_average_running_requests'))} / {f(e.get('llm_d_epp_average_kv_cache_utilization'))} | "
                      f"{f(r['lag_p99'], 3)} | {r['codes']} |")
            for r in J["arms"]:
                print(f"\n{r['name']}, per 5 minutes (offered req/s, mean Ready replicas, bad %): " +
                      "; ".join(f"{s['from_min']}' {s['offered_rps']} / {s['ready_mean']} / {s['bad_pct']}" for s in r["segments"]))
                if r["follow"]:
                    print(f"{r['name']}, replicas added: " + "; ".join(
                        f"{x['pod']} Ready at {x['ready_s']} s, first served {x['first_served_after_ready_s']} s later" for x in r["follow"]))
            print()
        by = {r["arm"]: r for r in J["arms"]}
        fx, sl = by.get("fixed"), by.get("slo") or (by.get(best) if best else None)
        if fx:
            h["H1"].append((fx["budget"] is not None and fx["budget"] <= 1.0, f"{job}: fixed burned {f(100 * fx['budget'], 1)} % (limit 100 %)"))
        if sl:
            h["H2"].append((sl["budget"] is not None and sl["budget"] <= 1.0, f"{job}: slo burned {f(100 * sl['budget'], 1)} % (limit 100 %)"))
            h["H4"].append((sl["flaps"] == 0 and (sl["max_live"] or 0) <= MAX_REPLICAS,
                            f"{job}: slo {sl['flaps']} flaps, at most {sl['max_live']} pods (limits 0, {MAX_REPLICAS})"))
            bad = [x for x in sl["follow"] if x["ready_60s"] and (x["first_served_after_ready_s"] is None or x["first_served_after_ready_s"] > FOLLOW_S)]
            h["H5"].append((bool(sl["follow"]) and not bad,
                            f"{job}: {len(sl['follow'])} replicas added, {len(bad)} not serving within {FOLLOW_S} s of Ready"))
        if fx and sl:
            h["H3"].append((sl["replica_s"] <= 0.85 * fx["replica_s"],
                            f"{job}: slo {sl['replica_s']} vs fixed {fx['replica_s']} replica-s = {sl['replica_s'] / fx['replica_s']:.2f}x (limit 0.85x)"))
        for d in J["fallback"]:
            print(f"Fallback drill {d['name']}: {json.dumps(d)}\n")
            ok = (d["desired_4_after_s"] is not None and d["desired_4_after_s"] <= FB_DESIRED_S and d["pods_removed_while_blind"] == 0
                  and d["fallback_cleared_after_s"] is not None and d["fallback_cleared_after_s"] <= FB_CLEAR_S
                  and d["window_good_fraction"] is not None and d["window_good_fraction"] >= 0.99)
            h["H6"].append((ok, f"{job}: desired 4 after {d['desired_4_after_s']} s (limit {FB_DESIRED_S}), {d['pods_removed_while_blind']} pods removed "
                                f"while blind (limit 0), Fallback cleared {d['fallback_cleared_after_s']} s after Prometheus Ready (limit {FB_CLEAR_S}), "
                                f"good {d['window_good_fraction']} (limit 0.99)"))
        for d in J["dcgm"]:
            print(f"DCGM drill {d['name']}: {json.dumps(d)}\n")
            ok = (d["labels_ok"] and d["desired_2_after_s"] is not None and d["desired_2_after_s"] <= DCGM_UP_S
                  and not d["scale_down_before_300s"] and d["back_to_1_after_clear_s"] is not None and d["back_to_1_after_clear_s"] <= 420)
            h["H7"].append((ok, f"{job}: series on pod {d['labels'].get('pod')} ns {d['labels'].get('namespace')}, desired 2 after "
                                f"{d['desired_2_after_s']} s (limit {DCGM_UP_S}), early scale-down {d['scale_down_before_300s']}, "
                                f"back to 1 after {d['back_to_1_after_clear_s']} s (limit 420)"))
    for line in out2:
        print(line)
    if best:
        print(f"H2-H5 below are read at the operating point, target {best[5:]}.\n")
    print("## Hypotheses (each must hold in every job)\n")
    for k, rs in h.items():
        v = "holds" if rs and all(ok for ok, _ in rs) else "refuted" if rs else "not evaluated"
        print(f"- {k} (**{v}**): " + "; ".join(t for _, t in rs))


if __name__ == "__main__":
    main()
