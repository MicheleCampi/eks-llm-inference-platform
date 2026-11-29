#!/usr/bin/env python3
"""Report of the FinOps guardrail experiment (README.md): per job and rep,
per tenant, responses by class, error budget burned against the tenant's own
SLO, good tokens; EUR per million good tokens of the window; then H1-H3
against their written thresholds, each comparison inside one job.
Usage: report.py RESULTS_DIR [RESULTS_DIR ...]   (one directory per job)
       report.py --one REP.jsonl REP.meta.json   (one line, after a rep)
       report.py --knee | --contention | --ladder | --gate RESULTS_DIR ...   (capacity-knee, amendments 1-4)"""
import glob
import json
import os
import statistics as st
import sys

# Step 7 reference price (README "Cost"): 2 vCPU per replica, on demand,
# eu-west-1, read 17/11; not a price paid. Two replicas unless the rep's
# meta says otherwise (capacity-knee amendment 2).
USD_PER_REPLICA_H = 0.1067
USD_PER_H = 2 * USD_PER_REPLICA_H
EUR_PER_USD = float(os.environ.get("EUR_PER_USD", "0.86"))
BUDGET = {"premium": 0.01, "batch": 0.05}
KNEE = False
CONTENTION = False
LADDER = False
GATE = False


def load(path):
    reqs, summary = [], None
    for line in open(path):
        if line.startswith('{"req"'):
            reqs.append(json.loads(line)["req"])
        elif line.startswith('{"summary"'):
            summary = json.loads(line)["summary"]
    return reqs, summary


def klass(r):
    c = r.get("code")
    if c == 200 and r.get("ttft") is not None:
        return "200"
    if c == 200:
        return "200 no first chunk"
    if c == 429:
        return "429"
    if c == 0:
        return "timeout" if "timed out" in (r.get("error") or "") else "connection error"
    return f"{c}"


def good(r, tenant, T, P, x):
    if klass(r) != "200":
        return False
    t, p = (T, P) if tenant == "premium" else (x * T, 2 * P)
    return r["ttft"] <= t and (r.get("tpot") is None or r["tpot"] <= p)


def rep_row(jsonl, meta):
    reqs, summary = load(jsonl)
    T, P, x = meta["T"], meta["P"], meta["batch_ttft_x"]
    row = {"name": meta["name"], "arm": meta["arm"], "wall_s": (summary or {}).get("wall_s"), "tenants": {},
           "max_conc": meta.get("max_conc"), "replicas": meta.get("replicas", 2), "rate": meta.get("rate"), "restarts": meta.get("restarts")}
    for tenant in ("premium", "batch"):
        rs = [r for r in reqs if r.get("tenant") == tenant]
        g = [r for r in rs if good(r, tenant, T, P, x)]
        classes = {}
        for r in rs:
            classes[klass(r)] = classes.get(klass(r), 0) + 1
        q = [float(r["queue_ms"]) for r in rs if r.get("queue_ms") not in (None, "")]
        ttft = sorted(r["ttft"] for r in rs if klass(r) == "200")
        row["tenants"][tenant] = {
            "requests": len(rs), "good": len(g), "classes": classes,
            "budget": ((len(rs) - len(g)) / len(rs)) / BUDGET[tenant] if rs else None,
            "good_tokens": sum(r.get("completion_tokens") or 0 for r in g),
            "ttft_p95": ttft[min(len(ttft) - 1, int(0.95 * len(ttft)))] if ttft else None,
            "queue_ms_p95": sorted(q)[min(len(q) - 1, int(0.95 * len(q)))] if q else None,
        }
    window_h = (row["wall_s"] or 1200) / 3600
    eur = row["replicas"] * USD_PER_REPLICA_H * EUR_PER_USD * window_h
    gt = sum(t["good_tokens"] for t in row["tenants"].values())
    row["eur_window"] = eur
    row["eur_per_mgood"] = eur / gt * 1e6 if gt else None
    return row


def fmt(x, pct=False):
    if x is None:
        return "n/a"
    return f"{x * 100:.0f} %" if pct else (f"{x:.2f}" if isinstance(x, float) else str(x))


def knee(jobs):
    """experiments/capacity-knee: m*, then H1-H4 against the written rule."""
    print("## Capacity knee (experiments/capacity-knee)\n")
    h = {k: [] for k in ("H1", "H2", "H3")}
    restarts = 0
    for job, rows in sorted(jobs.items()):
        gt = lambda r: sum(t["good_tokens"] for t in r["tenants"].values())
        by_m = {r["max_conc"]: r for r in rows if r.get("max_conc")}
        nop = [r for r in rows if r["arm"] == "nopolicy"]
        print(f"### {job}\n")
        print("| arm | good tokens | EUR per M good tokens | premium budget | batch 429 | restarts |")
        print("|---|---|---|---|---|---|")
        for r in nop + [by_m[m] for m in sorted(by_m)]:
            print(f"| {r['name']} | {gt(r)} | {fmt(r['eur_per_mgood'])} | {fmt(r['tenants']['premium']['budget'], True)} | "
                  f"{r['tenants']['batch']['classes'].get('429', 0)} | {r.get('restarts', 0)} |")
        for r in rows:
            restarts += r.get("restarts") or 0
        ms = sorted(by_m)
        if not ms or not nop:
            continue
        # capacity-knee amendment 1: "m + 1" is the next value in the sweep
        nxt = dict(zip(ms, ms[1:]))
        star = next((m for m in ms if m == ms[-1] or gt(by_m[nxt[m]]) < 1.05 * gt(by_m[m])), ms[-1])
        s, en = by_m[star], st.median(r["eur_per_mgood"] for r in nop)
        pn = st.median(r["tenants"]["premium"]["budget"] for r in nop)
        print(f"\nm* = {star}\n")
        h["H1"].append((gt(s) >= 1.2 * gt(by_m[ms[0]]) and star < ms[-1], f"{job}: m* = {star}, good tokens {gt(s)} vs {gt(by_m[ms[0]])} at m{ms[0]} (limit 1.2 x, and m* < {ms[-1]})"))
        h["H2"].append((s["eur_per_mgood"] <= 1.1 * en, f"{job}: {s['eur_per_mgood']:.2f} EUR per M good tokens at m* vs {en:.2f} nopolicy (limit 1.1 x)"))
        h["H3"].append((s["tenants"]["premium"]["budget"] <= 0.5 * pn, f"{job}: premium budget {fmt(s['tenants']['premium']['budget'], True)} at m* vs {fmt(pn, True)} nopolicy (limit half)"))
    for k, rs in h.items():
        print(f"- {k} ({'holds' if rs and all(ok for ok, _ in rs) else 'refuted' if rs else 'not evaluated'}): " + "; ".join(t for _, t in rs))
    print(f"- H4: {restarts} model container restarts; {'not observed' if restarts == 0 else 'see *.last-state.json and *.prev.log per rep'}")


def contention(jobs):
    """capacity-knee amendment 2: one replica against two, same load and SLO."""
    print("## One replica against two (capacity-knee amendment 2)\n")
    gt = lambda r: sum(t["good_tokens"] for t in r["tenants"].values())
    h = {"H5": [], "H6": []}
    restarts = 0
    for job, rows in sorted(jobs.items()):
        print(f"### {job}\n")
        print("| rep | replicas | arm | good tokens | good tokens per replica | EUR per M good tokens | premium budget | batch 429 | restarts |")
        print("|---|---|---|---|---|---|---|---|---|")
        for r in rows:
            print(f"| {r['name']} | {r['replicas']} | {r['arm']}{'' if r['max_conc'] is None else ' m' + str(r['max_conc'])} | {gt(r)} | "
                  f"{gt(r) / r['replicas']:.0f} | {fmt(r['eur_per_mgood'])} | {fmt(r['tenants']['premium']['budget'], True)} | "
                  f"{r['tenants']['batch']['classes'].get('429', 0)} | {r.get('restarts', 0)} |")
            restarts += r.get("restarts") or 0
        print()
        med = lambda xs: st.median(xs) if xs else None
        g1 = med([gt(r) for r in rows if r["arm"] == "nopolicy" and r["replicas"] == 1])
        g2 = med([gt(r) for r in rows if r["arm"] == "nopolicy" and r["replicas"] == 2])
        if g1 is not None and g2:
            h["H5"].append((g1 >= 0.6 * g2, f"{job}: nopolicy good tokens {g1:.0f} on 1 replica vs {g2:.0f} on 2 ({g1 / g2:.2f} x, limit >= 0.6 x)"))
        m = {r["max_conc"]: gt(r) for r in rows if r["replicas"] == 1 and r["max_conc"]}
        if g1 and 4 in m and 8 in m:
            h["H6"].append((m[4] >= 0.9 * g1 and m[8] < 1.05 * m[4],
                            f"{job}: on 1 replica m4 {m[4]} vs nopolicy {g1:.0f} (limit >= 0.9 x), m8 {m[8]} vs m4 (limit < 1.05 x)"))
    for k, rs in h.items():
        print(f"- {k} ({'holds' if rs and all(ok for ok, _ in rs) else 'refuted' if rs else 'not evaluated'}): " + "; ".join(t for _, t in rs))
    print(f"- H4: {restarts} model container restarts; {'not observed' if restarts == 0 else 'see *.last-state.json and *.prev.log per rep'}")


def ladder(jobs):
    """capacity-knee amendment 3: a load ladder on one replica, then the knee at the top rate."""
    print("## Load ladder on one replica (capacity-knee amendment 3)\n")
    gt = lambda r: sum(t["good_tokens"] for t in r["tenants"].values())
    ok = lambda r: all((v["budget"] or 0) <= 1.0 for v in r["tenants"].values())
    h = {"H7": [], "H8": [], "H9": []}
    restarts = 0
    for job, rows in sorted(jobs.items()):
        rows = [r for r in rows if r["replicas"] == 1 and r["rate"] is not None]
        rows.sort(key=lambda r: (float(r["rate"]), r["max_conc"] or 0))
        print(f"### {job}\n")
        print("| rep | rate (req/s) | arm | requests | good | good tokens | EUR per M good tokens | premium budget | batch budget | premium TTFT p95 | batch 429 | restarts |")
        print("|---|---|---|---|---|---|---|---|---|---|---|---|")
        for r in rows:
            t = r["tenants"]
            print(f"| {r['name']} | {r['rate']} | {r['arm']}{'' if r['max_conc'] is None else ' m' + str(r['max_conc'])} | "
                  f"{sum(v['requests'] for v in t.values())} | {sum(v['good'] for v in t.values())} | {gt(r)} | {fmt(r['eur_per_mgood'])} | "
                  f"{fmt(t['premium']['budget'], True)} | {fmt(t['batch']['budget'], True)} | {fmt(t['premium']['ttft_p95'])} | "
                  f"{t['batch']['classes'].get('429', 0)} | {r.get('restarts', 0)} |")
            restarts += r.get("restarts") or 0
        print()
        nop = sorted((r for r in rows if r["arm"] == "nopolicy"), key=lambda r: float(r["rate"]))
        if not nop:
            continue
        # C1: the highest rate of the ladder below the first rate that misses either tenant's budget
        c1, failed = None, None
        for r in nop:
            if ok(r):
                c1 = float(r["rate"])
            else:
                failed = float(r["rate"])
                break
        top = max(float(r["rate"]) for r in rows)
        by_m = {r["max_conc"]: r for r in rows if r["max_conc"] and float(r["rate"]) == top}
        ms = sorted(by_m)
        nxt = dict(zip(ms, ms[1:]))
        star = next((m for m in ms if m == ms[-1] or gt(by_m[nxt[m]]) < 1.05 * gt(by_m[m])), None) if ms else None
        print(f"C1 = {c1} req/s (first rate missing a budget: {failed}); m* at {top} req/s = {star}\n")
        h["H7"].append((c1 is not None and c1 >= 2.0, f"{job}: C1 = {c1} req/s (limit >= 2.0)"))
        h["H8"].append((failed is not None, f"{job}: first rate missing a budget = {failed}"))
        if star is not None:
            h["H9"].append((star <= 8, f"{job}: m* = {star} at {top} req/s, good tokens {gt(by_m[star])} vs {gt(by_m[ms[0]])} at m{ms[0]} (limit m* <= 8)"))
    for k, rs in h.items():
        print(f"- {k} ({'holds' if rs and all(o for o, _ in rs) else 'refuted' if rs else 'not evaluated'}): " + "; ".join(t for _, t in rs))
    print(f"- H4: {restarts} model container restarts; {'not observed' if restarts == 0 else 'see *.last-state.json and *.prev.log per rep'}")


def gate(jobs):
    """capacity-knee amendment 4: the guardrail at m12 (and m16 at the top rate) against no policy, on one replica."""
    print("## The guardrail at m12 on one replica (capacity-knee amendment 4)\n")
    gt = lambda r: sum(t["good_tokens"] for t in r["tenants"].values())
    ok = lambda r: all((v["budget"] or 0) <= 1.0 for v in r["tenants"].values())
    h = {"H10": [], "H11": [], "H12": []}
    restarts = 0
    for job, rows in sorted(jobs.items()):
        rows = [r for r in rows if r["replicas"] == 1 and r["rate"] is not None]
        rows.sort(key=lambda r: (float(r["rate"]), r["max_conc"] or 0))
        print(f"### {job}\n")
        print("| rep | rate (req/s) | arm | requests | good | good tokens | EUR per M good tokens | premium budget | batch budget | premium TTFT p95 | batch 429 | restarts |")
        print("|---|---|---|---|---|---|---|---|---|---|---|---|")
        for r in rows:
            t = r["tenants"]
            print(f"| {r['name']} | {r['rate']} | {r['arm']}{'' if r['max_conc'] is None else ' m' + str(r['max_conc'])} | "
                  f"{sum(v['requests'] for v in t.values())} | {sum(v['good'] for v in t.values())} | {gt(r)} | {fmt(r['eur_per_mgood'])} | "
                  f"{fmt(t['premium']['budget'], True)} | {fmt(t['batch']['budget'], True)} | {fmt(t['premium']['ttft_p95'])} | "
                  f"{t['batch']['classes'].get('429', 0)} | {r.get('restarts', 0)} |")
            restarts += r.get("restarts") or 0
        print()
        key = lambda r: ("nopolicy" if r["arm"] == "nopolicy" else f"m{r['max_conc']}", float(r["rate"]))
        by = {key(r): r for r in rows}
        def c1(arm):
            c = None
            for rate in sorted(x for a, x in by if a == arm):
                if not ok(by[(arm, rate)]):
                    return c, rate
                c = rate
            return c, None
        cn, fn = c1("nopolicy")
        cg, fg = c1("m12")
        print(f"C1 nopolicy = {cn} req/s (first miss {fn}); C1 m12 = {cg} req/s (first miss {fg})\n")
        h["H10"].append((cg is not None and cg >= 2.5, f"{job}: C1 with m12 = {cg} req/s (limit >= 2.5; nopolicy {cn})"))
        for (a, rate), r in sorted(by.items()):
            if a != "m12" or ("nopolicy", rate) not in by:
                continue
            n = by[("nopolicy", rate)]
            pb, pn = r["tenants"]["premium"]["budget"], n["tenants"]["premium"]["budget"]
            h["H11"].append((pb <= 0.5 * pn and gt(r) >= 0.98 * gt(n),
                             f"{job} at {rate}: premium budget {fmt(pb, True)} vs {fmt(pn, True)} (limit half), good tokens {gt(r)} vs {gt(n)} (limit >= 0.98 x)"))
        top = max((x for a, x in by if a == "m16"), default=None)
        if top is not None and ("m12", top) in by:
            g16, g12 = gt(by[("m16", top)]), gt(by[("m12", top)])
            h["H12"].append((g16 < 1.05 * g12, f"{job} at {top}: m16 {g16} vs m12 {g12} good tokens (limit < 1.05 x)"))
    for k, rs in h.items():
        print(f"- {k} ({'holds' if rs and all(o for o, _ in rs) else 'refuted' if rs else 'not evaluated'}): " + "; ".join(t for _, t in rs))
    print(f"- H4: {restarts} model container restarts; {'not observed' if restarts == 0 else 'see *.last-state.json and *.prev.log per rep'}")


def main():
    global CONTENTION, LADDER, GATE
    if sys.argv[1] == "--gate":
        del sys.argv[1]
        GATE = True
    if sys.argv[1] == "--ladder":
        del sys.argv[1]
        LADDER = True
    if sys.argv[1] == "--contention":
        del sys.argv[1]
        CONTENTION = True
    if sys.argv[1] == "--knee":
        del sys.argv[1]
        global KNEE
        KNEE = True
    if sys.argv[1] == "--one":
        r = rep_row(sys.argv[2], json.load(open(sys.argv[3])))
        print(json.dumps({"rep": r["name"], "arm": r["arm"], "eur_per_mgood": r["eur_per_mgood"],
                          **{t: {"budget": v["budget"], "classes": v["classes"]} for t, v in r["tenants"].items()}}))
        return
    jobs = {}
    for d in sys.argv[1:]:
        rows = [rep_row(f[:-len(".meta.json")] + ".jsonl", json.load(open(f)))
                for f in sorted(glob.glob(f"{d}/*.meta.json"))]
        if rows:
            jobs[os.path.basename(os.path.normpath(d))] = rows
    print("# FinOps guardrail report\n")
    print(f"Reference price {USD_PER_REPLICA_H:.4f} USD per replica-hour x {EUR_PER_USD} EUR/USD; budgets: premium 1 %, batch 5 %.\n")
    for job, rows in sorted(jobs.items()):
        print(f"## {job}\n")
        print("| rep | arm | tenant | requests | good | responses | budget burned | TTFT p95 (200s) | queue p95 ms | EUR per M good tokens (window) |")
        print("|---|---|---|---|---|---|---|---|---|---|")
        for r in rows:
            for t, v in r["tenants"].items():
                cl = ", ".join(f"{k} {n}" for k, n in sorted(v["classes"].items()))
                print(f"| {r['name']} | {r['arm']} | {t} | {v['requests']} | {v['good']} | {cl} | {fmt(v['budget'], True)} | "
                      f"{fmt(v['ttft_p95'])} | {fmt(v['queue_ms_p95'])} | {fmt(r['eur_per_mgood'])} |")
        print()
    if GATE:
        gate(jobs)
        return
    if LADDER:
        ladder(jobs)
        return
    if CONTENTION:
        contention(jobs)
        return
    if KNEE:
        knee(jobs)
        return
    print("## Hypotheses\n")
    h1, h2, h3 = [], [], []
    for job, rows in sorted(jobs.items()):
        def med(arm, f):
            xs = [f(r) for r in rows if r["arm"] == arm and f(r) is not None]
            return st.median(xs) if xs else None
        pn = med("nopolicy", lambda r: r["tenants"]["premium"]["budget"])
        pg = med("guardrail", lambda r: r["tenants"]["premium"]["budget"])
        worst = max((r["tenants"]["premium"]["budget"] or 0 for r in rows if r["arm"] == "guardrail"), default=None)
        if pn is not None and pg is not None:
            ok = pg <= 0.5 * pn and worst <= 1.0
            h1.append((ok, f"{job}: premium budget {fmt(pg, True)} with guardrail vs {fmt(pn, True)} without (limit half, and "
                           f"<= 100 % in every rep: worst {fmt(worst, True)})"))
        en = med("nopolicy", lambda r: r["eur_per_mgood"])
        eg = med("guardrail", lambda r: r["eur_per_mgood"])
        if en is not None and eg is not None:
            h2.append((eg <= 1.1 * en, f"{job}: {eg:.2f} EUR per M good tokens with guardrail vs {en:.2f} without (limit 1.1 x)"))
        for r in rows:
            if r["arm"] != "guardrail":
                continue
            prem_bad = sum(n for k, n in r["tenants"]["premium"]["classes"].items() if k != "200")
            batch_other = sum(n for k, n in r["tenants"]["batch"]["classes"].items() if k not in ("200", "429"))
            h3.append((prem_bad == 0 and batch_other == 0,
                       f"{job} {r['name']}: premium non-200 {prem_bad}, batch non-200 other than 429 {batch_other}"))
    for name, rs in (("H1", h1), ("H2", h2), ("H3", h3)):
        if rs:
            print(f"- {name} ({'holds' if all(ok for ok, _ in rs) else 'refuted'}): " + "; ".join(t for _, t in rs))
        else:
            print(f"- {name} (not evaluated): no data")


if __name__ == "__main__":
    main()
