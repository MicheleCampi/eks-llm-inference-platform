#!/usr/bin/env python3
"""Tables and verdicts for README.md's hypotheses from run.sh's results/.
Thresholds are README.md's, written before any run; this script only applies
them. Usage: report.py RESULTS_DIR"""
import glob
import json
import os
import statistics as st
import sys

d = sys.argv[1]
med = lambda xs: st.median(xs) if xs else float("nan")
verdict = lambda ok: "**holds**" if ok else "**refuted**"


def summaries(pattern):
    out = []
    for f in sorted(glob.glob(os.path.join(d, pattern))):
        for line in open(f):
            if '"summary"' in line:
                out.append((f, json.loads(line)["summary"]))
    return out


def reqs(f):
    return [json.loads(line)["req"] for line in open(f) if line.startswith('{"req"')]


lines = []
p = lines.append

# H1: wiring
w = [json.loads(line)["wiring"] for line in open(os.path.join(d, "wiring.jsonl"))] if os.path.exists(os.path.join(d, "wiring.jsonl")) else []
if w:
    worst = max(x["seconds"] for x in w)
    p(f"H1 wiring: {len(w)} installs, Gateway Programmed + HTTPRoute and InferencePool Accepted/ResolvedRefs "
      f"after {min(x['seconds'] for x in w)}-{worst} s (threshold 60 s): {verdict(worst <= 60)}")

# H2, H3: loadgen arms
arms = {}
for f, s in summaries("arm-*.jsonl"):
    arms.setdefault(s["arm"], []).append(s)
if arms:
    p("\n| arm | runs | requests ok/total | prefix hit rate per run | TTFT p50 s (median) | requests per replica (each run) |")
    p("|---|---|---|---|---|---|")
    for arm in ("service", "standalone", "gateway", "gateway-failclose"):
        ss = arms.get(arm, [])
        if not ss:
            continue
        ok = sum(s["ok"] for s in ss); tot = sum(s["requests"] for s in ss)
        spread = " / ".join(",".join(str(int(v["success"])) for v in s["per_pod"].values()) for s in ss)
        hrs = ", ".join("%.3f" % s["hit_rate"] for s in ss)
        p(f'| {arm} | {len(ss)} | {ok}/{tot} | {hrs} | '
          f'{med([s["ttft_p50"] for s in ss]):.3f} | {spread} |')
    if all(a in arms for a in ("service", "standalone", "gateway")):
        hs = med([s["hit_rate"] for s in arms["service"]])
        ha = med([s["hit_rate"] for s in arms["standalone"]])
        hg = med([s["hit_rate"] for s in arms["gateway"]])
        p(f"\nH2 parity: gateway {hg:.3f} vs standalone {ha:.3f} (|diff| {abs(hg - ha):.3f}, threshold 0.08); "
          f"gateway / service {hg / hs:.2f}x (threshold 2x): {verdict(abs(hg - ha) <= 0.08 and hg >= 2 * hs)}")
        g = arms["gateway"]
        failed = sum(s["failed"] for s in g)
        ratios = [max(v["success"] for v in s["per_pod"].values()) / max(1, min(v["success"] for v in s["per_pod"].values())) for s in g]
        p(f"H3 gateway: {failed} failed of {sum(s['requests'] for s in g)}; max/min requests per replica "
          f"{max(ratios):.2f} (threshold 2): {verdict(failed == 0 and max(ratios) <= 2)}")

    if "gateway-failclose" in arms and "service" in arms:
        fc = arms["gateway-failclose"]
        hfc = med([s["hit_rate"] for s in fc])
        p(f"D1 (amendment 1): gateway with FailClose: {sum(s['failed'] for s in fc)} failed of {sum(s['requests'] for s in fc)} "
          f"(a failure = a request the EPP did not schedule, which FailOpen would have routed blind); hit rate {hfc:.3f}, "
          f"{hfc / med([s['hit_rate'] for s in arms['service']]):.2f}x service (descriptive)")

# H4: latency of one request at a time
lat = {s["arm"]: s for _, s in summaries("latency-*.jsonl")}
if lat:
    p("\n| arm | ok/total | ms p50 | ms p90 | ms p99 |")
    p("|---|---|---|---|---|")
    for arm in ("service", "standalone", "gateway"):
        if arm in lat:
            s = lat[arm]
            p(f'| {arm} | {s["ok"]}/{s["requests"]} | {s["ms_p50"]} | {s["ms_p90"]} | {s["ms_p99"]} |')
    if "service" in lat and "gateway" in lat:
        d50 = lat["gateway"]["ms_p50"] - lat["service"]["ms_p50"]
        d99 = lat["gateway"]["ms_p99"] - lat["service"]["ms_p99"]
        extra = ""
        if "standalone" in lat:
            extra = f"; standalone adds {lat['standalone']['ms_p50'] - lat['service']['ms_p50']:.1f} ms p50 (descriptive)"
        p(f"\nH4 hop: gateway adds {d50:.1f} ms p50 (threshold 5), {d99:.1f} ms p99 (threshold 20) over the Service{extra}: "
          f"{verdict(d50 <= 5 and d99 <= 20)}")

# H5, H6: EPP outage drills
drills = {}
for f in sorted(glob.glob(os.path.join(d, "drill-*.jsonl"))):
    ev = dict(l.split() for l in open(f.replace(".jsonl", ".events")) if l.strip())
    ev = {k: float(v) for k, v in ev.items()}
    rs = reqs(f)
    down = [r for r in rs if ev["scale_down"] <= r["t"] < ev["epp_ready"]]
    after = sorted((r for r in rs if r["t"] >= ev["epp_ready"]), key=lambda r: r["t"])
    first_ok = next((r["t"] - ev["epp_ready"] for r in after if r["code"] == 200), None)
    late = [r for r in after if r["t"] >= ev["epp_ready"] + 30]
    name = os.path.basename(f)[len("drill-"):-len(".jsonl")]
    arm_mode = name.rsplit("-", 1)[0]
    drills.setdefault(arm_mode, []).append({
        "outage_s": ev["epp_ready"] - ev["scale_down"], "gone_s": ev["epp_gone"] - ev["scale_down"],
        "down_n": len(down), "down_ok": sum(r["code"] == 200 for r in down),
        "first_ok_s": first_ok, "late_n": len(late), "late_ok": sum(r["code"] == 200 for r in late),
        "codes": sorted({r["code"] for r in down if r["code"] != 200}),
    })
if drills:
    p("\n| drill | rep | outage s (scale 0 -> EPP Ready) | requests in outage, 200 | first 200 after EPP Ready, s | requests from Ready+30 s, 200 | non-200 codes in outage |")
    p("|---|---|---|---|---|---|---|")
    for am, rr in sorted(drills.items()):
        for i, r in enumerate(rr, 1):
            fo = "none" if r["first_ok_s"] is None else "%.1f" % r["first_ok_s"]
            p(f'| {am} | {i} | {r["outage_s"]:.1f} | {r["down_ok"]}/{r["down_n"]} | '
              f'{fo} | {r["late_ok"]}/{r["late_n"]} | {r["codes"]} |')
    if "gateway-failopen" in drills:
        rr = drills["gateway-failopen"]
        ok = all(r["down_ok"] >= 0.99 * r["down_n"] for r in rr)
        p(f"\nH5 FailOpen: gateway served >= 99 % of the requests sent while the EPP was down, in every rep: {verdict(ok)}")
    if "standalone-failopen" in drills:
        rr = drills["standalone-failopen"]
        p(f"H5 contrast, standalone (Envoy in the EPP pod): {sum(r['down_ok'] for r in rr)}/{sum(r['down_n'] for r in rr)} "
          f"requests served during the outage (expected near 0 by construction; descriptive)")
    if "gateway-failclose" in drills:
        rr = drills["gateway-failclose"]
        ok = all((r["down_n"] - r["down_ok"]) >= 0.99 * r["down_n"] and r["first_ok_s"] is not None
                 and r["first_ok_s"] <= 30 and r["late_ok"] >= 0.99 * r["late_n"] for r in rr)
        p(f"H6 FailClose: >= 99 % refused during the outage, first 200 within 30 s of EPP Ready, >= 99 % served from Ready+30 s, "
          f"in every rep: {verdict(ok)}")

# H7: two pools
ps = summaries("pools.jsonl")
if ps:
    s = ps[0][1]
    ok = s["failed"] == 0 and s["served"]["a"] == s["sent"]["a"] and s["served"]["b"] == s["sent"]["b"]
    p(f"\nH7 two pools: sent A {s['sent']['a']}, B {s['sent']['b']}; served by pool A pods {s['served']['a']:.0f}, "
      f"pool B pods {s['served']['b']:.0f}; failed {s['failed']} {s['failures'] or ''}: {verdict(ok)}")

print("\n".join(lines))
