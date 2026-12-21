#!/usr/bin/env python3
"""Numbers of the soak report (experiments/soak/README.md), from the files
the soak leaves on its host. Standard library only; writes no file outside
--out; reads nothing from the network.

Written 2026-12-19, while the soak runs and before any of its data was read:
the rules below are the README's, turned into code, so that the report of
25-27 December is a run of this script and not a choice made after seeing
the numbers. Where the README leaves a detail open, the docstring of the
function says what was chosen, here, before the data.

Inputs (copies, read on any machine, never on the running host):
  --data DIR         the driver's requests-YYYY-MM-DD.jsonl (SOAK_DIR/data)
  --chaos-log FILE   SOAK_DIR/state/chaos-log.jsonl
  --calendar FILE    SOAK_DIR/state/calendar.json, once revealed at the end
                     (its SHA-256 is checked against README amendment 3)
  --schedule FILE    SOAK_DIR/schedule.csv.gz: requests due but never sent
                     (driver or host down) count against availability, as
                     the README's stop rules say
  --incidents FILE   CSV, one row per page (template in report/README.md)
  --prom DIR         output of export_prom.py (memory, restarts, alerts)
  --reports LIST     weekly reports merged, "1=2026-12-22T09:00Z,2=..."

Outputs in --out: results.json (every number), tables.md (the tables of the
evidence file, ready to paste) and the SVG charts.

  analyze.py --data d/ --chaos-log chaos-log.jsonl --schedule schedule.csv.gz --out out/
"""
import argparse
import bisect
import csv
import datetime as dt
import glob
import gzip
import hashlib
import json
import math
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import svg  # noqa: E402  (report/svg.py, standard library only)

START = 1797026400                  # README amendment 2: 2026-12-11T22:00:00Z
DAYS = 14
HOUR, DAY, WEEK = 3600, 86400, 7 * 86400
SEAL = "58a6fa0961b439d045ec4a22b66fc8903bcedff9fa562f5f2444e464f036edfe"  # amendment 3
AVAIL_OBJ, LAT_OBJ = 0.995, 0.95
AVAIL_BUDGET, LAT_BUDGET = 1 - AVAIL_OBJ, 1 - LAT_OBJ
T_S, P_S = 13.0, 46.11              # amendment 2: SLO thresholds (the driver applies them)
PRICE_EUR_H = 0.0473                # CX53 net list price, Hetzner API 2026-12-09 (README "Host")
LATE_S, LATE_MAX = 1.0, 0.01        # README "Open loop": > 1 % sent over 1 s late = invalid hour
PLANNED = ("C2", "C3", "C4", "C5", "C10")   # H3
QUIET_S = 2 * HOUR                  # H4: no injection within 2 h
ONCALL_UTC = (7, 22)                # 08:00-23:00 CET = 07:00-22:00 UTC in December
PAGE_ALERTS = {"SoakSLOFastBurn": HOUR, "SoakSLOSlowBurn": 6 * HOUR}  # long window, H2's 2 % rule


def utc(t):
    return dt.datetime.fromtimestamp(t, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_utc(s):
    s = s.strip()
    if not s:
        return None
    for f in ("%Y-%m-%dT%H:%M:%SZ", "%Y-%m-%dT%H:%MZ", "%Y-%m-%d %H:%M:%S", "%Y-%m-%d %H:%M"):
        try:
            return dt.datetime.strptime(s, f).replace(tzinfo=dt.timezone.utc).timestamp()
        except ValueError:
            pass
    sys.exit(f"bad UTC time {s!r}: use 2026-12-14T09:31:00Z")


def week_start(epoch):
    # Monday 00:00 UTC of the week that contains epoch, as driver.py.
    days = int(epoch // DAY)
    return (days - (days + 3) % 7) * DAY


def pct(values, q):
    """Nearest-rank percentile; None for no values."""
    if not values:
        return None
    v = sorted(values)
    return v[max(0, math.ceil(q * len(v)) - 1)]


def ratio(a, b):
    return a / b if b else None


# ---------------------------------------------------------------- inputs

def load_requests(data_dir, start, end):
    rows = []
    for p in sorted(glob.glob(os.path.join(data_dir, "requests-*.jsonl"))):
        with open(p) as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    r = json.loads(line)
                except ValueError:
                    continue  # a line cut by a crash; counted below as not sent if --schedule
                if start <= r["sent"] < end:
                    rows.append(r)
    rows.sort(key=lambda r: r["sent"])
    return rows


def load_schedule(path):
    offs = []
    with gzip.open(path, "rt") as f:
        header = f.readline().strip().split(",")
        assert header[:1] == ["offset"], header
        for line in f:
            offs.append(float(line.split(",", 1)[0]))
    return offs


def not_sent(rows, offs, start, end):
    """Due times of scheduled requests (copy 0) with no row: the driver or the
    host was down. Matched by (trace week, index), as the driver numbers them."""
    seen = set()
    for r in rows:
        if r.get("c", 0) == 0:
            due = r["sent"] - r.get("late", 0)
            seen.add((week_start(due + 1e-3), r["i"]))
    missing = []
    base = week_start(start)
    while base < end:
        lo = bisect.bisect_left(offs, start - base)
        hi = bisect.bisect_left(offs, end - base)
        for i in range(lo, hi):
            if (base, i) not in seen:
                missing.append(base + offs[i])
        base += WEEK
    return missing


def load_chaos(path):
    """Injection windows from the chaos log: from the start step's start to the
    end step's end (or the start step's end if the injection has none), plus
    10 minutes, as H3 says. C5 and C6 end at the automatic rollback if nobody
    mitigated earlier; a manual mitigation is in the incident, not here."""
    steps = {}
    if path and os.path.exists(path):
        with open(path) as f:
            lines = f.read().splitlines()
        for line in lines:
            if line.strip():
                r = json.loads(line)
                steps.setdefault(r["id"], {})[r["step"]] = r
    out = {}
    for cid, s in steps.items():
        if "start" not in s:
            continue
        t0 = s["start"]["start"]
        t1 = s["end"]["end"] if "end" in s else s["start"]["end"]
        out[cid] = {"start": t0, "end": t1, "window_end": t1 + 600,
                    "rc": [s[k]["rc"] for k in ("start", "end") if k in s]}
    return out


def load_incidents(path):
    if not path:
        return []
    out = []
    with open(path, newline="") as f:
        for r in csv.DictReader(f):
            r = {k: (v or "").strip() for k, v in r.items()}
            for k in ("paged_utc", "acked_utc", "mitigated_utc", "resolved_utc", "postmortem_merged_utc"):
                r[k] = parse_utc(r.get(k, ""))
            out.append(r)
    return out


def load_prom(prom_dir, name):
    p = os.path.join(prom_dir or "", f"{name}.json")
    if not prom_dir or not os.path.exists(p):
        return None
    with open(p) as f:
        return json.load(f)  # [{"metric": {...}, "values": [[t, v], ...]}, ...]


# ---------------------------------------------------------------- numbers

def classify(rows, missing):
    n = len(rows) + len(missing)
    err = sum(r["o"] == "error" for r in rows) + len(missing)
    good = sum(r["o"] == "good" for r in rows)
    return {"requests": n, "sent": len(rows), "not_sent": len(missing), "errors": err,
            "slow": sum(r["o"] == "slow" for r in rows), "good": good,
            "availability": ratio(n - err, n), "latency_good": ratio(good, n),
            "good_tokens": sum(r["n"] for r in rows if r["o"] == "good")}


def hourly(rows, missing, start, hours):
    h = [{"rows": [], "missing": 0} for _ in range(hours)]
    for r in rows:
        k = int((r["sent"] - start) // HOUR)
        if 0 <= k < hours:
            h[k]["rows"].append(r)
    for t in missing:
        k = int((t - start) // HOUR)
        if 0 <= k < hours:
            h[k]["missing"] += 1
    out = []
    for k, b in enumerate(h):
        rs = b["rows"]
        c = classify(rs, [0] * b["missing"])
        late = sum(r.get("late", 0) > LATE_S for r in rs)
        c.update({"hour": k, "t": start + k * HOUR, "rows": rs,
                  "late_ratio": ratio(late, len(rs)),
                  "ttft_p95": pct([r["ttft"] for r in rs if r["o"] != "error" and r.get("c", 0) == 0], 0.95)})
        c["driver_bound"] = c["late_ratio"] is not None and c["late_ratio"] > LATE_MAX
        c["down"] = c["sent"] == 0 and c["not_sent"] > 0
        c["invalid"] = c["driver_bound"] or c["down"]
        out.append(c)
    return out


def window_counts(rows, missing, t0, t1):
    rs = [r for r in rows if t0 <= r["sent"] < t1]
    ms = [t for t in missing if t0 <= t < t1]
    return classify(rs, ms)


def near_injection(t0, t1, inj):
    return any(w["start"] - QUIET_S < t1 and t0 < w["window_end"] + QUIET_S for w in inj.values())


def in_oncall(t):
    return ONCALL_UTC[0] <= dt.datetime.fromtimestamp(t, dt.timezone.utc).hour < ONCALL_UTC[1]


def memory_growth(series, start, end):
    """Per vLLM pod with >= 24 h of samples inside the soak: least-squares slope
    of the working set, as % of its mean per week. Pods come and go with the
    injections (C1, C4-C6), so each pod is judged on its own life."""
    out = []
    for s in series or []:
        pts = [(float(t), float(v)) for t, v in s["values"] if start <= float(t) < end]
        if len(pts) < 3 or pts[-1][0] - pts[0][0] < DAY:
            continue
        mx = sum(t for t, _ in pts) / len(pts)
        my = sum(v for _, v in pts) / len(pts)
        sxx = sum((t - mx) ** 2 for t, _ in pts)
        slope = sum((t - mx) * (v - my) for t, v in pts) / sxx if sxx else 0
        out.append({"pod": s["metric"].get("pod", "?"), "hours": round((pts[-1][0] - pts[0][0]) / HOUR, 1),
                    "mean_gib": round(my / 2**30, 3), "growth_pct_per_week": round(100 * slope * WEEK / my, 2) if my else None})
    return out


def restarts(series, inj, start, end):
    """Hours with a container restart (export_prom.py: increase over 1 h) and
    whether an injection was running within 2 h."""
    out = []
    for s in series or []:
        for t, v in s["values"]:
            t, v = float(t), float(v)
            if start <= t < end and v >= 0.5:
                m = s["metric"]
                out.append({"t": utc(t), "namespace": m.get("namespace"), "pod": m.get("pod"),
                            "container": m.get("container"), "restarts": round(v),
                            "injection_near": near_injection(t - HOUR, t, inj)})
    return out


def verdict(ok):
    return "holds" if ok is True else "refuted" if ok is False else "not judged"


def analyze(a):
    start = a.start
    end = min(start + DAYS * DAY, a.until or start + DAYS * DAY)
    hours = int(math.ceil((end - start) / HOUR))
    rows = load_requests(a.data, start, end)
    offs = load_schedule(a.schedule) if a.schedule else None
    missing = not_sent(rows, offs, start, end) if offs else []
    inj = {k: v for k, v in load_chaos(a.chaos_log).items() if start <= v["start"] < end}  # --until cuts these too
    incidents = load_incidents(a.incidents)
    R = {"generated_utc": utc(dt.datetime.now(dt.timezone.utc).timestamp()), "start_utc": utc(start),
         "end_utc": utc(end), "complete": end >= start + DAYS * DAY, "schedule_used": bool(a.schedule)}

    total = classify(rows, missing)
    R["total"] = total
    # Budgets are of the 14 days. A complete run counts what was due (surge
    # copies included); a partial run (weekly report) takes the 14 days' total
    # from the schedule, or extrapolates by time without it, and says which.
    N = total["requests"]
    if not R["complete"]:
        if offs:
            full, base = 0, week_start(start)
            while base < start + DAYS * DAY:
                full += bisect.bisect_left(offs, start + DAYS * DAY - base) - bisect.bisect_left(offs, start - base)
                base += WEEK
            N, R["budget_base"] = full, "14 days' requests from the schedule"
        else:
            N, R["budget_base"] = round(N * DAYS * DAY / (end - start)), "14 days' requests extrapolated by time"
    else:
        R["budget_base"] = "requests due in the 14 days"
    R["budget_requests"] = {"availability": N * AVAIL_BUDGET, "latency": N * LAT_BUDGET, "requests_14d": N}

    def spent(c, which):
        if which == "availability":
            return ratio(c["errors"], N * AVAIL_BUDGET)
        return ratio(c["requests"] - c["good"], N * LAT_BUDGET)

    R["budget_spent"] = {k: spent(total, k) for k in ("availability", "latency")}

    H = hourly(rows, missing, start, hours)
    R["invalid_hours"] = sum(h["invalid"] for h in H)
    R["driver_bound_hours"] = sum(h["driver_bound"] for h in H)
    R["down_hours"] = sum(h["down"] for h in H)
    weeks_judged = R["invalid_hours"] <= 24

    # Weeks and days
    R["weeks"] = []
    for w in range(2):
        t0, t1 = start + w * WEEK, min(start + (w + 1) * WEEK, end)
        if t0 >= end:
            break
        c = window_counts(rows, missing, t0, t1)
        c["week"] = w + 1
        c["hours"] = (t1 - t0) / HOUR
        c["budget_spent"] = {k: spent(c, k) for k in ("availability", "latency")}
        c["eur_per_m_good_tokens"] = ratio(PRICE_EUR_H * c["hours"], c["good_tokens"] / 1e6)
        R["weeks"].append(c)
    R["days"] = []
    for d in range(int(math.ceil((end - start) / DAY))):
        t0, t1 = start + d * DAY, min(start + (d + 1) * DAY, end)
        c = window_counts(rows, missing, t0, t1)
        R["days"].append({"day": d + 1, "from_utc": utc(t0), "requests": c["requests"], "good_tokens": c["good_tokens"],
                          "availability": c["availability"], "latency_good": c["latency_good"],
                          "eur_per_m_good_tokens": ratio(PRICE_EUR_H * (t1 - t0) / HOUR, c["good_tokens"] / 1e6)})

    # Injections (H3, H7) and the calendar
    R["injections"] = []
    for cid in sorted(inj, key=lambda k: inj[k]["start"]):
        w = inj[cid]
        c = window_counts(rows, missing, w["start"], w["window_end"])
        R["injections"].append({"id": cid, "start_utc": utc(w["start"]), "end_utc": utc(w["end"]),
                                "window_min": round((w["window_end"] - w["start"]) / 60, 1), "rc": w["rc"],
                                "requests": c["requests"], "failed": c["errors"], "not_good": c["requests"] - c["good"],
                                "latency_budget_spent": spent(c, "latency"),
                                "availability_budget_spent": spent(c, "availability")})
    by_id = {x["id"]: x for x in R["injections"]}
    if a.calendar:
        with open(a.calendar, "rb") as f:
            raw = f.read()
        cal = json.loads(raw)
        R["calendar"] = {"sha256": hashlib.sha256(raw).hexdigest(), "matches_seal": hashlib.sha256(raw).hexdigest() == SEAL,
                         "injections": [{"id": i["id"], "at_utc": i["at_utc"],
                                         "started_utc": by_id[i["id"]]["start_utc"] if i["id"] in by_id else None,
                                         "delay_s": round(inj[i["id"]]["start"] - i["at"], 1) if i["id"] in inj else None}
                                        for i in cal["injections"]]}

    hyp = {}
    # H1
    hyp["H1"] = {"availability": total["availability"], "latency_good": total["latency_good"],
                 "verdict": verdict(R["complete"] and total["availability"] >= AVAIL_OBJ and total["latency_good"] >= LAT_OBJ)
                 if R["complete"] else "not judged (soak not over)"}
    # H3
    h3 = []
    for cid in PLANNED:
        x = by_id.get(cid)
        ok = None if x is None else (x["failed"] == 0 and (x["latency_budget_spent"] or 0) <= 0.005)
        h3.append({"id": cid, "ran": x is not None, "ok": ok})
    hyp["H3"] = {"rows": h3, "verdict": verdict(all(r["ok"] for r in h3) if all(r["ran"] for r in h3) else
                                                (False if any(r["ok"] is False for r in h3) else None))}
    # H7: C11's window against the same minutes of the other week
    if "C11" in inj:
        w = inj["C11"]
        shift = WEEK if w["start"] + WEEK < end else -WEEK
        this = window_counts(rows, missing, w["start"], w["window_end"])
        other = window_counts(rows, missing, w["start"] + shift, w["window_end"] + shift)
        b_this, b_other = this["requests"] - this["good"], other["requests"] - other["good"]
        r_ = ratio(b_this, b_other) if b_other else (0.0 if b_this == 0 else math.inf)
        hyp["H7"] = {"not_good_window": b_this, "not_good_other_week": b_other, "ratio": r_,
                     "other_week_from_utc": utc(w["start"] + shift),
                     "verdict": verdict(r_ <= 1.5)}
    else:
        hyp["H7"] = {"verdict": "not judged (C11 not in the chaos log)"}
    # H4: matched hours, TTFT p95, memory, restarts
    matched = []
    for k in range(min(168, hours - 168) if hours > 168 else 0):
        h1, h2 = H[k], H[k + 168]
        if h1["invalid"] or h2["invalid"] or not h1["sent"] or not h2["sent"]:
            continue
        if near_injection(h1["t"], h1["t"] + HOUR, inj) or near_injection(h2["t"], h2["t"] + HOUR, inj):
            continue
        matched.append(k)
    t1 = [r["ttft"] for k in matched for r in H[k]["rows"] if r["o"] != "error" and r.get("c", 0) == 0]
    t2 = [r["ttft"] for k in matched for r in H[k + 168]["rows"] if r["o"] != "error" and r.get("c", 0) == 0]
    p1, p2 = pct(t1, 0.95), pct(t2, 0.95)
    drift = ratio(p2, p1) - 1 if p1 and p2 else None
    mem = memory_growth(load_prom(a.prom, "vllm_working_set"), start, end)
    rst = restarts(load_prom(a.prom, "restarts_1h"), inj, start, end)
    unexplained = [r for r in rst if not r["injection_near"]]
    ttft_ok = drift is not None and abs(drift) <= 0.10
    mem_ok = (all(m["growth_pct_per_week"] is not None and m["growth_pct_per_week"] < 5 for m in mem) if mem else None)
    rst_ok = (not unexplained) if a.prom else None
    h4 = None if not weeks_judged or drift is None or mem_ok is None or rst_ok is None else (ttft_ok and mem_ok and rst_ok)
    hyp["H4"] = {"matched_hours": len(matched), "ttft_p95_week1": p1, "ttft_p95_week2": p2, "ttft_drift": drift,
                 "memory": mem, "restarts": rst, "restarts_without_injection": len(unexplained),
                 "verdict": verdict(h4) if weeks_judged else "not judged (more than 24 invalid hours)"}
    # H5
    ws = R["weeks"]
    if len(ws) == 2 and ws[0]["eur_per_m_good_tokens"] and ws[1]["eur_per_m_good_tokens"] and weeks_judged:
        d5 = ws[1]["eur_per_m_good_tokens"] / ws[0]["eur_per_m_good_tokens"] - 1
        hyp["H5"] = {"week1": ws[0]["eur_per_m_good_tokens"], "week2": ws[1]["eur_per_m_good_tokens"],
                     "change": d5, "verdict": verdict(abs(d5) <= 0.10)}
    else:
        hyp["H5"] = {"verdict": "not judged" + ("" if weeks_judged else " (more than 24 invalid hours)")}

    # Incidents: H2, H6, MTTA, MTTR
    inc_rows = []
    for x in incidents:
        p = x["paged_utc"]
        row = {"id": x.get("id"), "alert": x.get("alert"), "slo": x.get("slo"), "cause": x.get("cause"),
               "paged_utc": utc(p) if p else None, "in_oncall": in_oncall(p) if p else None,
               "ack_min": round((x["acked_utc"] - p) / 60, 1) if p and x["acked_utc"] else None,
               "mitigate_min": round((x["mitigated_utc"] - p) / 60, 1) if p and x["mitigated_utc"] else None,
               "postmortem_h": round((x["postmortem_merged_utc"] - p) / HOUR, 1) if p and x["postmortem_merged_utc"] else None}
        L = PAGE_ALERTS.get(x.get("alert", ""))
        if p and L:
            c = window_counts(rows, missing, p - L, p)
            # The slo label of the alert, when known; without it (IRM's list does not
            # show it), the larger of the two: either rule may have fired.
            slos = [x["slo"]] if x.get("slo") in ("latency", "availability") else ["availability", "latency"]
            row["budget_spent_long_window"] = max(spent(c, k) or 0 for k in slos)
        inc_rows.append(row)
    R["incidents"] = inc_rows

    def first_page(cid, alerts):
        if cid not in inj or not a.incidents:
            return None
        ts = [x["paged_utc"] for x in incidents if x.get("cause") == cid and x["paged_utc"]
              and (not alerts or x.get("alert") in alerts)]
        return round((min(ts) - inj[cid]["start"]) / 60, 1) if ts else math.inf

    c6 = first_page("C6", ("SoakSLOFastBurn", "SoakSLOSlowBurn"))
    c8 = first_page("C8", ("SoakTelemetryAbsent",))
    no_cause = [r["id"] for r in inc_rows if not r["cause"]]
    small = [r["id"] for r in inc_rows if r.get("budget_spent_long_window") is not None and r["budget_spent_long_window"] < 0.02]
    h2 = None
    if a.incidents and c6 is not None and c8 is not None:
        h2 = c6 <= 15 and c8 <= 15 and not no_cause and not small
    hyp["H2"] = {"c6_page_after_min": c6, "c8_page_after_min": c8, "pages_without_cause": no_cause,
                 "slo_pages_under_2pct_budget": small, "verdict": verdict(h2)}

    def mean(v):
        v = [x for x in v if x is not None]
        return round(sum(v) / len(v), 1) if v else None

    R["oncall"] = {}
    for label, sel in (("in_hours", True), ("out_of_hours", False)):
        rs = [r for r in inc_rows if r["in_oncall"] is sel]
        R["oncall"][label] = {"pages": len(rs), "mtta_min": mean(r["ack_min"] for r in rs),
                              "mttr_min": mean(r["mitigate_min"] for r in rs),
                              "mtta_max_min": max((r["ack_min"] for r in rs if r["ack_min"] is not None), default=None)}
    reports = dict(kv.split("=", 1) for kv in a.reports.split(",")) if a.reports else {}
    rep = []
    for w in (1, 2):
        wk_end = start + w * WEEK
        d = dt.datetime.fromtimestamp(wk_end, dt.timezone.utc).date()
        tue = d + dt.timedelta(days=(1 - d.weekday()) % 7 or 7)
        due = dt.datetime.combine(tue, dt.time(23, 59, 59), dt.timezone.utc).timestamp()
        m = parse_utc(reports[str(w)]) if str(w) in reports else None
        rep.append({"week": w, "due_utc": utc(due), "merged_utc": utc(m) if m else None, "ok": (m <= due) if m else False})
    in_h = [r for r in inc_rows if r["in_oncall"]]
    h6 = None
    if a.incidents and R["complete"]:
        h6 = (all(r["ack_min"] is not None and r["ack_min"] <= 30 for r in in_h)
              and all(r["postmortem_h"] is not None and r["postmortem_h"] <= 72 for r in inc_rows)
              and all(x["ok"] for x in rep))
    hyp["H6"] = {"weekly_reports": rep, "verdict": verdict(h6)}
    R["hypotheses"] = hyp
    R["hours"] = [{k: h[k] for k in ("hour", "t", "requests", "errors", "good", "availability", "latency_good",
                                     "ttft_p95", "late_ratio", "invalid")} for h in H]
    return R, H, inj


# ---------------------------------------------------------------- outputs

def f_pct(x, d=2):
    return "—" if x is None else f"{100 * x:.{d}f} %"


def f_num(x, d=2):
    return "—" if x is None else ("∞" if x == math.inf else f"{x:.{d}f}")


def tables(R):
    t, out = R["total"], []
    out.append(f"<!-- generated by experiments/soak/report/analyze.py at {R['generated_utc']}; "
               f"window {R['start_utc']} to {R['end_utc']}; complete: {R['complete']} -->\n")
    out.append("### SLOs\n")
    span = "14 days" if R["complete"] else "Since the start"
    out.append(f"| SLO | Objective | Week 1 | Week 2 | {span} | Budget of 14 days spent |")
    out.append("|---|---|---|---|---|---|")
    w = R["weeks"] + [None] * (2 - len(R["weeks"]))
    g = lambda x, k: f_pct(x[k], 3) if x else "—"  # noqa: E731
    out.append(f"| Availability | 99.5 % | {g(w[0], 'availability')} | {g(w[1], 'availability')} | "
               f"{f_pct(t['availability'], 3)} | {f_pct(R['budget_spent']['availability'], 1)} |")
    out.append(f"| Latency (TTFT and TPOT within T, P) | 95 % | {g(w[0], 'latency_good')} | {g(w[1], 'latency_good')} | "
               f"{f_pct(t['latency_good'], 3)} | {f_pct(R['budget_spent']['latency'], 1)} |")
    out.append("")
    out.append(f"Requests due {t['requests']:,}: sent {t['sent']:,}, never sent (driver or host down) {t['not_sent']:,}; "
               f"errors {t['errors']:,}, slow {t['slow']:,}, good {t['good']:,}. Invalid hours {R['invalid_hours']} "
               f"(driver-bound {R['driver_bound_hours']}, down {R['down_hours']}); over 24 means H4 and H5 are not judged. "
               f"Budget base: {R['budget_requests']['requests_14d']:,} requests ({R['budget_base']}).\n")
    out.append("### Injections\n")
    out.append("| # | Started (UTC) | Ended (UTC) | Window (min) | Requests | Failed | Not good | Latency budget spent | Availability budget spent |")
    out.append("|---|---|---|---|---|---|---|---|---|")
    for x in R["injections"]:
        out.append(f"| {x['id']} | {x['start_utc']} | {x['end_utc']} | {x['window_min']} | {x['requests']} | {x['failed']} | "
                   f"{x['not_good']} | {f_pct(x['latency_budget_spent'], 2)} | {f_pct(x['availability_budget_spent'], 2)} |")
    if "calendar" in R:
        c = R["calendar"]
        out.append(f"\nCalendar sha256 `{c['sha256']}`: {'matches' if c['matches_seal'] else '**does NOT match**'} the seal of amendment 3.")
        late = [i for i in c["injections"] if i["delay_s"] is None or abs(i["delay_s"]) > 120]
        out.append(f"Injections not started within 2 min of their time: {', '.join(i['id'] for i in late) or 'none'}.\n")
    out.append("\n### Incidents\n")
    out.append("| ID | Alert | Cause | Paged (UTC) | On-call hours | Ack (min) | Mitigated (min) | Postmortem (h) | Budget in long window |")
    out.append("|---|---|---|---|---|---|---|---|---|")
    for x in R["incidents"]:
        out.append(f"| {x['id']} | {x['alert']} {x['slo'] or ''} | {x['cause'] or '**unknown**'} | {x['paged_utc']} | "
                   f"{'yes' if x['in_oncall'] else 'no'} | {f_num(x['ack_min'], 1)} | {f_num(x['mitigate_min'], 1)} | "
                   f"{f_num(x['postmortem_h'], 1)} | {f_pct(x.get('budget_spent_long_window'), 1)} |")
    o = R["oncall"]
    out.append(f"\nMTTA in on-call hours {f_num(o['in_hours']['mtta_min'], 1)} min (max {f_num(o['in_hours']['mtta_max_min'], 1)}), "
               f"outside {f_num(o['out_of_hours']['mtta_min'], 1)} min; MTTR in hours {f_num(o['in_hours']['mttr_min'], 1)} min, "
               f"outside {f_num(o['out_of_hours']['mttr_min'], 1)} min ({o['in_hours']['pages']} and {o['out_of_hours']['pages']} pages).\n")
    out.append("### Cost\n")
    out.append("| Week | Hours | Good generated tokens | EUR (0.0473/h) | EUR per million good tokens |")
    out.append("|---|---|---|---|---|")
    for x in R["weeks"]:
        out.append(f"| {x['week']} | {x['hours']:.0f} | {x['good_tokens']:,} | {PRICE_EUR_H * x['hours']:.2f} | {f_num(x['eur_per_m_good_tokens'], 2)} |")
    h = R["hypotheses"]
    out.append("\n### Hypotheses\n")
    out.append("| # | Measured | Verdict |")
    out.append("|---|---|---|")
    out.append(f"| H1 | availability {f_pct(h['H1']['availability'], 3)}, latency good {f_pct(h['H1']['latency_good'], 3)} | **{h['H1']['verdict']}** |")
    out.append(f"| H2 | C6 paged after {f_num(h['H2']['c6_page_after_min'], 1)} min, C8 after {f_num(h['H2']['c8_page_after_min'], 1)} min; "
               f"pages without a cause: {', '.join(h['H2']['pages_without_cause']) or 'none'}; SLO pages under 2 % of budget: "
               f"{', '.join(h['H2']['slo_pages_under_2pct_budget']) or 'none'} | **{h['H2']['verdict']}** |")
    out.append("| H3 | " + "; ".join(f"{r['id']} {'—' if not r['ran'] else 'ok' if r['ok'] else 'FAIL'}" for r in h["H3"]["rows"])
               + f" | **{h['H3']['verdict']}** |")
    m = h["H4"]
    growth = max((x["growth_pct_per_week"] for x in m["memory"] if x["growth_pct_per_week"] is not None), default=None)
    out.append(f"| H4 | {m['matched_hours']} matched hours; TTFT p95 {f_num(m['ttft_p95_week1'], 2)} s -> {f_num(m['ttft_p95_week2'], 2)} s "
               f"({f_pct(m['ttft_drift'], 1)}); max working-set growth {f_num(growth, 2)} %/week; restarts without injection "
               f"{m['restarts_without_injection']} | **{m['verdict']}** |")
    h5 = h["H5"]
    out.append(f"| H5 | {f_num(h5.get('week1'), 2)} -> {f_num(h5.get('week2'), 2)} EUR per million good tokens ({f_pct(h5.get('change'), 1)}) | **{h5['verdict']}** |")
    rep = "; ".join(f"week {r['week']} due {r['due_utc'][:10]}, merged {r['merged_utc'] or 'no'}" for r in h["H6"]["weekly_reports"])
    out.append(f"| H6 | max ack in on-call hours {f_num(o['in_hours']['mtta_max_min'], 1)} min; {rep} | **{h['H6']['verdict']}** |")
    h7 = h["H7"]
    out.append(f"| H7 | not good in C11's window {h7.get('not_good_window', '—')} vs {h7.get('not_good_other_week', '—')} "
               f"the other week (x{f_num(h7.get('ratio'), 2)}) | **{h7['verdict']}** |")
    return "\n".join(out) + "\n"


def charts(R, H, inj, prom, out):
    start, end = R["start_utc"], R["end_utc"]
    t0 = H[0]["t"] if H else 0
    x_end = t0 + len(H) * HOUR
    bands = [(w["start"], w["window_end"], cid) for cid, w in sorted(inj.items(), key=lambda kv: kv[1]["start"])]
    days = [(t0 + d * DAY, f"{dt.datetime.fromtimestamp(t0 + d * DAY, dt.timezone.utc):%d/%m}") for d in range(0, DAYS + 1, 2)]
    pts = lambda key, scale=100: [(h["t"] + HOUR / 2, None if h[key] is None or h["invalid"] else scale * h[key]) for h in H]  # noqa: E731
    lo = min([v for _, v in pts("latency_good") + pts("availability") if v is not None] + [100])
    floor = 80  # fixed, so that one bad hour does not flatten the other 335; lower hours sit on the bottom edge
    clip = f"; hours below {floor} % drawn at {floor} %" if lo < floor else ""
    svg.line_chart(os.path.join(out, "soak-hourly-sli.svg"),
                   title=f"Requests good and available per hour, {start[:10]} to {end[:10]} UTC{clip}",
                   series=[("available", svg.BLUE, pts("availability")), ("good (latency SLI)", svg.ORANGE, pts("latency_good"))],
                   x=(t0, x_end), y=(floor, 100), y_unit=" %", x_ticks=days, bands=bands,
                   hlines=[(99.5, "availability objective 99.5 %"), (95, "latency objective 95 %")])
    # Cumulative budget spent, % of the 14 days' budget
    N = R["budget_requests"]["requests_14d"]
    ca, cl, acc_a, acc_l = [], [], 0, 0
    for h in H:
        acc_a += h["errors"]
        acc_l += h["requests"] - h["good"]
        ca.append((h["t"] + HOUR, 100 * acc_a / (N * AVAIL_BUDGET) if N else None))
        cl.append((h["t"] + HOUR, 100 * acc_l / (N * LAT_BUDGET) if N else None))
    top = max([v for _, v in ca + cl if v is not None] + [100])
    svg.line_chart(os.path.join(out, "soak-budget.svg"), title="Error budget spent, % of the 14 days' budget",
                   series=[("availability", svg.BLUE, ca), ("latency", svg.ORANGE, cl),
                           ("even spend", svg.GRAY, [(t0, 0), (t0 + DAYS * DAY, 100)])],
                   x=(t0, x_end), y=(0, math.ceil(top / 10) * 10), y_unit=" %", x_ticks=days, bands=bands,
                   hlines=[(100, "budget")])
    # Week 1 vs week 2, TTFT p95 per hour of the week
    if len(H) > 168:
        w1 = [(k, H[k]["ttft_p95"] if not H[k]["invalid"] else None) for k in range(168)]
        w2 = [(k, H[k + 168]["ttft_p95"] if not H[k + 168]["invalid"] else None) for k in range(min(168, len(H) - 168))]
        vals = [v for _, v in w1 + w2 if v is not None] or [1]
        svg.line_chart(os.path.join(out, "soak-ttft-weeks.svg"), title="TTFT p95 per hour, week 1 and week 2 (same traffic)",
                       series=[("week 1", svg.BLUE, w1), ("week 2", svg.ORANGE, w2)],
                       x=(0, 168), y=(0, max(vals) * 1.1), y_unit=" s",
                       x_ticks=[(d * 24, f"day {d + 1}") for d in range(8)], bands=[],
                       hlines=[(T_S, f"T = {T_S} s")])
    # Cost per day
    d = [x for x in R["days"] if x["eur_per_m_good_tokens"] is not None]
    if d:
        svg.bar_chart(os.path.join(out, "soak-cost-per-day.svg"), title="EUR per million good generated tokens, per day",
                      bars=[(f"{x['from_utc'][8:10]}/{x['from_utc'][5:7]}", x["eur_per_m_good_tokens"]) for x in d],
                      color=svg.BLUE, y_unit="")
    mem = load_prom(prom, "vllm_working_set")
    if mem:
        by_t = {}
        for s in mem:
            for t, v in s["values"]:
                t = float(t)
                if H and H[0]["t"] <= t < x_end:
                    by_t[t] = max(by_t.get(t, 0), float(v) / 2**30)
        p = sorted(by_t.items())
        lim = load_prom(prom, "vllm_memory_limit")
        lim_v = max((float(v) for s in lim or [] for _, v in s["values"]), default=8 * 2**30) / 2**30
        svg.line_chart(os.path.join(out, "soak-vllm-memory.svg"), title="Largest vLLM working set (GiB) across the replicas",
                       series=[("working set, max of the pods", svg.BLUE, p)], x=(t0, x_end), y=(0, math.ceil(lim_v + 1)),
                       y_unit=" GiB", x_ticks=days, bands=bands, hlines=[(lim_v, f"limit {lim_v:.0f} GiB")])


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--data", required=True)
    ap.add_argument("--chaos-log")
    ap.add_argument("--calendar")
    ap.add_argument("--schedule")
    ap.add_argument("--incidents")
    ap.add_argument("--prom")
    ap.add_argument("--reports", default="")
    ap.add_argument("--start", type=float, default=START)
    ap.add_argument("--until", type=float, help="cut the window here (weekly report, or a run before the end)")
    ap.add_argument("--out", required=True)
    a = ap.parse_args(argv)
    os.makedirs(a.out, exist_ok=True)
    R, H, inj = analyze(a)
    with open(os.path.join(a.out, "results.json"), "w") as f:
        json.dump(R, f, indent=1, default=lambda x: None if x == math.inf else x)
    with open(os.path.join(a.out, "tables.md"), "w") as f:
        f.write(tables(R))
    charts(R, H, inj, a.prom, a.out)
    print(f"{R['total']['requests']} requests, availability {f_pct(R['total']['availability'], 3)}, "
          f"latency good {f_pct(R['total']['latency_good'], 3)}; wrote {a.out}/results.json, tables.md, *.svg")
    return R


if __name__ == "__main__":
    main()
