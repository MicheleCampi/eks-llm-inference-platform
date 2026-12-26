"""Print exported Prometheus series over a span, one line per step: the
burn rates, the driver's in-flight requests, total CPU of all containers
(cores, against the VM's 16) and which scrape targets were down. Read-only,
from the files export_prom.py wrote.
  python3 -I prom_window.py PROM_DIR FROM_UTC TO_UTC [STEP_S]"""
import collections, datetime as dt, json, os, sys

def parse(v):
    return dt.datetime.strptime(v, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc).timestamp()

d, t0, t1 = sys.argv[1], parse(sys.argv[2]), parse(sys.argv[3])
step = int(sys.argv[4]) if len(sys.argv) > 4 else 300

def load(name):
    p = os.path.join(d, name + ".json")
    return json.load(open(p)) if os.path.exists(p) else []

def at(series, t):
    """last value at or before t (within one step), per series"""
    out = []
    for s in series:
        best = None
        for ts, v in s["values"]:
            if t - step < ts <= t:
                best = float(v)
        out.append((s["metric"], best))
    return out

burn_a, burn_l, infl = load("burn_availability_1h"), load("burn_latency_1h"), load("driver_inflight")
cpu, up = load("cpu_by_container"), load("scrape_up")
print("time (UTC)        burn_avail burn_lat inflight cpu_total top_cpu                    targets_down")
t = t0
while t <= t1:
    a = [v for _, v in at(burn_a, t) if v is not None]
    l = [v for _, v in at(burn_l, t) if v is not None]
    i = [v for _, v in at(infl, t) if v is not None]
    c = [(m.get("namespace", "") + "/" + m.get("container", ""), v) for m, v in at(cpu, t) if v is not None]
    down = [m.get("job") or m.get("instance") for m, v in at(up, t) if v == 0]
    missing = [m.get("job") or m.get("instance") for m, v in at(up, t) if v is None]
    top = ",".join(f"{n.split('/')[-1]}={v:.1f}" for n, v in sorted(c, key=lambda x: -x[1])[:3])
    f = lambda v: f"{v[0]:.2f}" if v else "-"
    print(f"{dt.datetime.fromtimestamp(t, dt.timezone.utc):%Y-%m-%d %H:%M}  {f(a):>10} {f(l):>8} {f(i):>8} "
          f"{sum(v for _, v in c):9.1f} {top:26} down={len(down)} {down[:3]} nodata={len(missing)}")
    t += step
