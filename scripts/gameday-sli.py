#!/usr/bin/env python3
"""SLIs of a game day scenario from the probe log (tests/gameday/probe.yaml).

Usage: gameday-sli.py LOG [--from UTC] [--to UTC] [--interval 2]
Reads one JSON object per line ({"t","code","s"}, and since the retry of
the probe "tries" and "first", the code of the first try); other lines are
skipped and counted. The SLIs are the user's: a request that succeeded on
its retry counts as answered. The first-try availability (what the servers
did without the client's retry) is printed next to it when the log has it. Prints the availability SLI (HTTP 200), the latency SLI
(200 within 8 s) and the share of the 30-day error budget each consumed,
against the SLO of docs/gameday/README.md section 1: availability 99.5 %,
latency 95 %. The month's request count is taken as one probe every
--interval seconds for 30 days, so the budget share does not depend on the
length of the window. Also prints p50 and p95 of the latency of the answered
requests, the comparison of a change window with the steady state before it
(live A-028, hypotheses 2 and 4).

Since live A-030 (finding F3) the probe runs two pods and each line carries
its pod ("p"): the script prints the requests per pod and the measurement
gaps, the times when no probe line at all was written for more than --gap
seconds (default 15, twice the combined spacing of about 7.5 s). A gap is
time nobody measured; it is reported, never counted as answered. A warm-up
line ({"warmup": s, "tries": n}, written once by each new probe pod before
its first request) is reported apart and is not a request.
"""
import argparse, datetime, json, math, sys

AVAIL_OBJ, LAT_OBJ, LAT_S = 0.995, 0.95, 8.0
MONTH_S = 30 * 86400


def sli(lines, start=None, end=None, interval=2.0, gap=15.0):
    total = ok = fast = skipped = retried = first_ok = with_first = 0
    first = last = None
    lat, times, warmups, per_pod = [], [], [], {}
    for line in lines:
        try:
            r = json.loads(line)
            if "warmup" in r:
                if not ((start and r["t"] < start) or (end and r["t"] > end)):
                    warmups.append((r["t"], r.get("p"), float(r["warmup"]), int(r.get("tries", 1))))
                continue
            t, code, s = r["t"], int(r["code"]), float(r["s"])
        except (ValueError, KeyError, TypeError):
            skipped += 1
            continue
        if (start and t < start) or (end and t > end):
            continue
        total += 1
        times.append(t)
        if "p" in r:
            per_pod[r["p"]] = per_pod.get(r["p"], 0) + 1
        if "first" in r:
            with_first += 1
            first_ok += int(r["first"]) == 200
            retried += int(r.get("tries", 1)) > 1
        first = first or t
        last = t
        if code == 200:
            ok += 1
            lat.append(s)
            if s <= LAT_S:
                fast += 1
    if total == 0:
        raise SystemExit("no probe lines in the window")
    month = MONTH_S / interval
    lat.sort()
    # Nearest rank: the smallest value with at least q of the answers at or below it.
    pct = lambda q: lat[max(0, math.ceil(q * len(lat)) - 1)] if lat else None
    # A gap is measured on the request start times of all pods together.
    ts = [datetime.datetime.strptime(x, "%Y-%m-%dT%H:%M:%SZ") for x in sorted(times)]
    gaps = [(a.strftime("%H:%M:%S"), (b - a).total_seconds()) for a, b in zip(ts, ts[1:]) if (b - a).total_seconds() > gap]
    return {
        "gaps": gaps,
        "gap_threshold_s": gap,
        "warmups": warmups,
        "per_pod": per_pod,
        "p50_s": pct(0.50),
        "p95_s": pct(0.95),
        "window": f"{first} .. {last}",
        "requests": total,
        "failed": total - ok,
        "slow_or_failed": total - fast,
        "availability": ok / total,
        "latency": fast / total,
        "avail_budget_used_pct": 100 * (total - ok) / ((1 - AVAIL_OBJ) * month),
        "latency_budget_used_pct": 100 * (total - fast) / ((1 - LAT_OBJ) * month),
        "skipped_lines": skipped,
        "retried": retried,
        "first_try_availability": first_ok / with_first if with_first else None,
    }


def main():
    p = argparse.ArgumentParser()
    p.add_argument("log")
    p.add_argument("--from", dest="start")
    p.add_argument("--to", dest="end")
    p.add_argument("--interval", type=float, default=2.0)
    p.add_argument("--gap", type=float, default=15.0)
    a = p.parse_args()
    with open(a.log) as f:
        r = sli(f, a.start, a.end, a.interval, a.gap)
    print(f"window             {r['window']}")
    print(f"requests           {r['requests']} (failed {r['failed']}, slow or failed {r['slow_or_failed']}, skipped lines {r['skipped_lines']})")
    print(f"availability SLI   {100 * r['availability']:.3f} % (objective {100 * AVAIL_OBJ} %) {'MET' if r['availability'] >= AVAIL_OBJ else 'MISSED'}")
    print(f"latency SLI        {100 * r['latency']:.3f} % within {LAT_S:g} s (objective {100 * LAT_OBJ:g} %) {'MET' if r['latency'] >= LAT_OBJ else 'MISSED'}")
    if r["first_try_availability"] is not None:
        print(f"first try          {100 * r['first_try_availability']:.3f} % answered without the retry ({r['retried']} retried)")
    if r["p95_s"] is not None:
        print(f"latency of 200     p50 {r['p50_s']:.3f} s, p95 {r['p95_s']:.3f} s")
    print(f"30-day budget used availability {r['avail_budget_used_pct']:.3f} %, latency {r['latency_budget_used_pct']:.3f} %")
    if r["per_pod"]:
        print("requests per pod   " + ", ".join(f"{k} {v}" for k, v in sorted(r["per_pod"].items())))
    print(f"measurement gaps   {len(r['gaps'])} over {r['gap_threshold_s']:g} s" + "".join(f", {t} {s:g} s" for t, s in r["gaps"]))
    for t, pod, w, n in r["warmups"]:
        print(f"probe warm-up      {pod or '?'} ready at {t} after {w:g} s ({n} tries)")


if __name__ == "__main__":
    sys.exit(main())
