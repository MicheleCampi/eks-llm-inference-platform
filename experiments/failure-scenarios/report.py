#!/usr/bin/env python3
"""Tables and verdicts of the failure scenarios (README) from one job's
results/ directory. Every threshold here is the README's; a hypothesis
whose scenario did not run reads "not run". Usage: report.py RESULTS_DIR"""
import json
import math
import os
import sys

R = sys.argv[1] if len(sys.argv) > 1 else "results"


def rows(name):
    p = os.path.join(R, f"{name}.jsonl")
    if not os.path.exists(p):
        return None
    out = []
    for line in open(p):
        if line.startswith('{"req"'):
            out.append(json.loads(line)["req"])
    return out


def start_of(name):
    for line in open(os.path.join(R, f"{name}.jsonl")):
        if line.startswith('{"start"'):
            return json.loads(line)["start"]
    return None


def events(name):
    p = os.path.join(R, f"{name}.events.jsonl")
    if not os.path.exists(p):
        return {}
    ev = {}
    for line in open(p):
        e = json.loads(line)
        ev[e["event"]] = e
    return ev


def jl(path):
    p = os.path.join(R, path)
    return [json.loads(l) for l in open(p)] if os.path.exists(p) else None


def pct(xs, p):
    if not xs:
        return None
    xs = sorted(xs)
    return xs[min(len(xs) - 1, math.ceil(p / 100 * len(xs)) - 1)]


def frac(n, d):
    return n / d if d else float("nan")


def f(x, nd=3):
    if x is None or (isinstance(x, float) and math.isnan(x)):
        return "n/a"
    return f"{x:.{nd}f}" if isinstance(x, float) else str(x)


verdicts = []   # (id, text, holds or None, detail)


def verdict(h, text, holds, detail):
    verdicts.append((h, text, holds, detail))


def codes(rs):
    c = {}
    for r in rs:
        c[str(r["code"])] = c.get(str(r["code"]), 0) + 1
    return c


out = []
p = out.append
c1 = (jl("c1.json") or [{}])[0].get("c1")
p(f"# Failure scenarios, one job\n\nC1 = {c1} req/s per replica (R2's rule, this runner).\n")

# S0
s0, tr0 = rows("s0"), jl("s0.traces.jsonl")
if s0 is not None and tr0 is not None:
    by = {t["i"]: t for t in tr0}
    samp = [r for r in s0 if r["sampled"] and r["code"] == 200]
    unsamp = [r for r in s0 if not r["sampled"]]

    def full(t):
        s = t["services"]
        return any("epp" in x for x in s) and any("gateway" in x and "epp" not in x for x in s)
    ok = sum(1 for r in samp if by.get(r["i"]) and full(by[r["i"]]))
    leaked = sum(1 for r in unsamp if by.get(r["i"], {}).get("found"))
    services = sorted({s for t in tr0 for s in t["services"]})
    p(f"## S0 OTel\n\n{len(s0)} requests, codes {codes(s0)}; services seen: {services}\n")
    ex = next((by[r['i']] for r in samp if by.get(r['i']) and by[r['i']]['found']), None)
    if ex:
        p("Example trace: " + ", ".join(f"{s['svc']}:{s['op']} {s['us'] / 1000:.1f} ms" for s in ex["spans"][:8]) + "\n")
    verdict("H0a", "propagation gateway + EPP >= 95 %", frac(ok, len(samp)) >= 0.95 if samp else None,
            f"{ok}/{len(samp)} sampled 200s with both")
    verdict("H0b", "unsampled leave no trace", leaked == 0 if unsamp else None, f"{leaked}/{len(unsamp)} unsampled with a trace")
else:
    verdict("H0a", "propagation", None, "not run"); verdict("H0b", "unsampled", None, "not run")

# S1
s1 = rows("s1")
if s1 is not None:
    t0 = start_of("s1")
    meta = jl("s1.samples.jsonl") or []
    pre, burst = 120, 600
    for line in open(os.path.join(R, "s1.jsonl")):
        if line.startswith('{"start"'):
            ph = json.loads(line)["phases"].split(",")
            pre, burst = float(ph[0].split(":")[1]), float(ph[1].split(":")[1])
    step = t0 + pre
    ready3 = next((s["t"] - step for s in meta if s["t"] >= step and sum(1 for x in s["pods"] if x["ready"] and not x["terminating"]) >= 3), None)
    win = [r for r in s1 if step + 240 <= r["t"] < step + burst]
    early = [r for r in s1 if step <= r["t"] < step + 240]
    g = frac(sum(r["good"] for r in win), len(win))
    non200 = sum(1 for r in s1 if r["code"] != 200)
    maxr = max((sum(1 for x in s["pods"] if x["ready"]) for s in meta), default=None)
    p(f"## S1 burst\n\n{len(s1)} requests, codes {codes(s1)}; max Ready replicas {maxr}; "
      f"first 240 s of the step: {len(early)} requests, good {f(frac(sum(r['good'] for r in early), len(early)))} (reported)\n")
    verdict("H1a", ">= 3 Ready within 180 s of the step", ready3 is not None and ready3 <= 180, f"{f(ready3, 0)} s")
    verdict("H1b", ">= 95 % good from step + 240 s", g >= 0.95 if win else None, f"{f(g)} of {len(win)}")
    verdict("H1c", "0 non-200", non200 == 0, f"{non200} non-200")
else:
    for h in ("H1a", "H1b", "H1c"):
        verdict(h, "burst", None, "not run")

# S2
s2 = {a: rows(f"s2-{a}") for a in ("default", "guardrail")}
gi = {}
if any(v is not None for v in s2.values()):
    p("## S2 capacity exhausted\n\n| arm | requests | interactive good | batch good | batch 429 | other non-200 | 429 e2e p99 |\n|---|---|---|---|---|---|---|")
    ok_a = True
    for a, rs in s2.items():
        if rs is None:
            continue
        it = [r for r in rs if r["cls"] == "interactive"]
        bt = [r for r in rs if r["cls"] == "batch"]
        gi[a] = frac(sum(r["good"] for r in it), len(it))
        b429 = [r for r in bt if r["code"] == 429]
        bad = [r for r in rs if r["code"] != 200 and not (r["cls"] == "batch" and r["code"] == 429)]
        ok_a &= not bad
        if a == "guardrail":
            ok_a &= len(b429) >= 0.10 * len(bt)
        p(f"| {a} | {len(rs)} | {f(gi[a])} ({len(it)}) | {f(frac(sum(r['good'] for r in bt), len(bt)))} ({len(bt)}) | "
          f"{len(b429)} | {len(bad)} {codes(bad) if bad else ''} | {f(pct([r['e2e'] for r in b429], 99), 2)} s |")
    p("")
    both = all(v is not None for v in s2.values())
    verdict("H2a", "every non-200 is a batch 429; guardrail sheds >= 10 % of batch", ok_a if both else None, "see table")
    verdict("H2b", "guardrail interactive >= 90 % good", gi["guardrail"] >= 0.90 if "guardrail" in gi else None, f(gi.get("guardrail")))
    verdict("H2c", "guardrail - default >= 0.10 (interactive)",
            (gi["guardrail"] - gi["default"] >= 0.10) if both else None,
            f(gi["guardrail"] - gi["default"]) if both else "n/a")
else:
    for h in ("H2a", "H2b", "H2c"):
        verdict(h, "capacity exhausted", None, "not run")

# S3
alert_ok = []
for a in ("n2", "n1"):
    rs, ev = rows(f"s3-{a}"), events(f"s3-{a}")
    if rs is None or "fault" not in ev:
        continue
    tf = ev["fault"]["t"]
    al = ev.get("xid_alert", {}).get("after_s")
    alert_ok.append(al not in (None, "nan") and float(al) <= 30)
    before = [r for r in rs if r["t"] < tf]
    failed_before = [r for r in before if not r["good"] and r["t"] + r["e2e"] >= tf]
    after = [r for r in rs if r["t"] >= tf]
    rep = ev.get("replacement_ready", {}).get("after_s")
    p(f"## S3 GPU lost, {a}\n\n{len(rs)} requests, codes {codes(rs)}; Xid alert after {al} s; "
      f"victim in flight at the fault {ev['fault'].get('inflight')}, requests sent before it and bad after it {len(failed_before)}; "
      f"replacement Ready {rep} s after the fault\n")
    if a == "n2":
        late = [r for r in after if r["t"] >= tf + 5]
        w = [r for r in late if r["t"] < tf + 60]
        fails = sum(1 for r in late if r["code"] != 200)
        g = frac(sum(r["good"] for r in w), len(w))
        verdict("H3b", "n2: 0 failures from fault + 5 s, >= 95 % good to + 60 s", fails == 0 and g >= 0.95,
                f"{fails} failed, good {f(g)} of {len(w)}")
    else:
        firstgood = min((r["t"] + r["e2e"] - tf for r in after if r["good"]), default=None)
        fl = [r["e2e"] for r in after if r["code"] != 200]
        fast = frac(sum(1 for x in fl if x <= 5), len(fl))
        p(f"n1: {len(fl)} failed after the fault, codes {codes([r for r in after if r['code'] != 200])}, e2e p50/p95 "
          f"{f(pct(fl, 50), 2)}/{f(pct(fl, 95), 2)} s\n")
        verdict("H3c", "n1: first good answer <= 180 s after the fault", firstgood is not None and firstgood <= 180, f"{f(firstgood, 0)} s")
        verdict("H3d", "n1: >= 95 % of failures within 5 s", fast >= 0.95 if fl else None, f"{f(fast)} of {len(fl)}")
verdict("H3a", "Xid alert <= 30 s (both arms)", all(alert_ok) if len(alert_ok) == 2 else None, f"{alert_ok}")
if not any(v[0] == "H3b" for v in verdicts):
    verdict("H3b", "n2", None, "not run")
if not any(v[0] == "H3c" for v in verdicts):
    verdict("H3c", "n1", None, "not run"); verdict("H3d", "n1", None, "not run")

# S4
s4, ev4, tr4 = rows("s4"), events("s4"), jl("s4.traces.jsonl")
if s4 is not None and "outage_gone" in ev4:
    tg, tr_, tok = ev4["outage_gone"]["t"], ev4["restore"]["t"], ev4["restored"]["t"]
    ts_ = ev4["outage_start"]["t"]
    before = [r for r in s4 if ts_ - 240 <= r["t"] < ts_]
    during = [r for r in s4 if tg <= r["t"] < tr_]
    gb, gd = frac(sum(r["good"] for r in before), len(before)), frac(sum(r["good"] for r in during), len(during))
    non200 = sum(1 for r in s4 if r["code"] != 200)
    pb = pct([r["ttft"] for r in before if r.get("ttft") is not None], 50)
    pd = pct([r["ttft"] for r in during if r.get("ttft") is not None], 50)
    p(f"## S4 observability down\n\n{len(s4)} requests, codes {codes(s4)}; before: {len(before)} good {f(gb)} TTFT p50 {f(pb)} s; "
      f"during: {len(during)} good {f(gd)} TTFT p50 {f(pd)} s; outage {f(tr_ - tg, 0)} s\n")
    verdict("H4a", "0 non-200; good during >= before - 0.02", non200 == 0 and gd >= gb - 0.02, f"{non200} non-200, {f(gd)} vs {f(gb)}")
    lim = max(0.10 * pb, 0.020) if pb is not None else None
    verdict("H4b", "TTFT p50 during within 10 % / 20 ms", pb is not None and pd is not None and abs(pd - pb) <= lim,
            f"{f(pd)} vs {f(pb)} s")
    if tr4 is not None:
        by = {t["i"]: t for t in tr4}
        post = [r for r in s4 if r["t"] >= tok + 60 and r["code"] == 200]

        def full(t):
            s = t["services"]
            return any("epp" in x for x in s) and any("gateway" in x and "epp" not in x for x in s)
        ok = sum(1 for r in post if by.get(r["i"]) and full(by[r["i"]]))
        kept = sum(1 for r in during if by.get(r["i"], {}).get("found"))
        p(f"Traces of requests sent during the outage found afterwards: {kept}/{len(during)} (reported)\n")
        # Amendment 1: the requests from backend Ready on whose trace is missing or partial,
        # by seconds after Ready (10 s bins) and by the services that did write spans.
        miss = [r for r in s4 if r["t"] >= tok and r["code"] == 200 and not (by.get(r["i"]) and full(by[r["i"]]))]
        bins, kinds = {}, {}
        for r in miss:
            b = int((r["t"] - tok) // 10) * 10
            bins[b] = bins.get(b, 0) + 1
            k_ = ",".join(by.get(r["i"], {}).get("services") or ["none"])
            kinds[k_] = kinds.get(k_, 0) + 1
        allpost = [r for r in s4 if r["t"] >= tok and r["code"] == 200]
        last = max((r["t"] - tok for r in miss), default=None)
        p(f"After the backend was Ready: {len(miss)}/{len(allpost)} without a full trace; last one sent {f(last, 0)} s after Ready; "
          f"by 10 s bin after Ready {dict(sorted(bins.items()))}; services present in those {kinds}\n")
        verdict("H4c", ">= 95 % traced from backend Ready + 60 s", frac(ok, len(post)) >= 0.95 if post else None, f"{ok}/{len(post)}")
    else:
        verdict("H4c", "traces back", None, "no lookup")
else:
    for h in ("H4a", "H4b", "H4c"):
        verdict(h, "observability down", None, "not run")

# S6
w, w2, ev6 = jl("s6.watchdog.jsonl"), jl("s6.second.jsonl"), events("s6")
if w:
    st = {x["step"]: x for x in w}
    dl = st["armed"]["deadline"]
    t_start = st.get("teardown_start", {}).get("t")
    clean = st.get("clean", {}).get("t")
    p(f"## S6 deadline\n\nwatchdog: {[(x['step'], round(x['t'] - dl, 1)) for x in w]}\n")
    verdict("H6a", "teardown starts <= 10 s after the deadline", t_start is not None and t_start - dl <= 10, f"{f(t_start - dl if t_start else None, 1)} s")
    verdict("H6b", "inventory empty <= 180 s after the deadline", clean is not None and clean - dl <= 180, f"{f(clean - dl if clean else None, 1)} s")
    if w2:
        s2_ = {x["step"]: x for x in w2}
        dur = (s2_["clean"]["t"] - s2_["armed"]["t"]) if "clean" in s2_ else None
        verdict("H6c", "second watchdog clean <= 60 s", dur is not None and dur <= 60, f"{f(dur, 1)} s")
    else:
        verdict("H6c", "idempotent", None, "not run")
else:
    for h in ("H6a", "H6b", "H6c"):
        verdict(h, "deadline", None, "not run")

p("## Verdicts (this job)\n\n| # | Hypothesis | Verdict | Detail |\n|---|---|---|---|")
for h, text, holds, detail in sorted(verdicts):
    v = "not run" if holds is None else ("holds" if holds else "**refuted**")
    p(f"| {h} | {text} | {v} | {detail} |")
print("\n".join(out))
json.dump({h: holds for h, _, holds, _ in verdicts}, open(os.path.join(R, "verdicts.json"), "w"))
