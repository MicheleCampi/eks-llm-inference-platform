"""Where the failed requests fall: 10-minute buckets with errors, and the
injection window each one is in (start to end + 10 min), from the driver's
per-request log and the chaos log. Read-only.
  python3 -I errors_by_time.py DATA_DIR CHAOS_LOG [FROM_UTC TO_UTC]
With FROM/TO (e.g. 2026-12-24T07:15:00Z 2026-12-24T08:00:00Z) it prints that
span minute by minute instead: good, slow, errors and the error kinds."""
import collections, datetime as dt, glob, json, os, sys

def utc(t):
    return dt.datetime.fromtimestamp(t, dt.timezone.utc).strftime("%Y-%m-%d %H:%M")

def parse(v):
    return dt.datetime.strptime(v, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc).timestamp()

data, chaos = sys.argv[1], sys.argv[2]
span = {}
with open(chaos) as f:
    for line in f:
        e = json.loads(line)
        s0, e0 = e.get("start"), e.get("end") or e.get("start")
        if not s0:
            continue
        a, z = span.get(e["id"], (s0, e0))
        span[e["id"]] = (min(a, s0), max(z, e0))
win = [(c, s0, e0 + 600) for c, (s0, e0) in span.items()]

def which(t):
    return ",".join(c for c, s, e in win if s <= t < e) or "-"

rows = []
for p in sorted(glob.glob(os.path.join(data, "requests-*.jsonl"))):
    with open(p) as f:
        for line in f:
            try:
                r = json.loads(line)
            except ValueError:
                continue
            rows.append((r["sent"], r.get("o"), str(r.get("err") or r.get("status") or "")[:40]))

if len(sys.argv) == 5:
    t0, t1 = parse(sys.argv[3]), parse(sys.argv[4])
    m = collections.defaultdict(lambda: [0, 0, 0, collections.Counter()])
    for t, o, err in rows:
        if t0 <= t < t1:
            b = m[int(t // 60) * 60]
            b[{"good": 0, "slow": 1}.get(o, 2)] += 1
            if o == "error": b[3][err] += 1
    print("minute (UTC)      good slow err  in window   error kinds")
    for k in sorted(m):
        g, s, e, c = m[k]
        print(f"{utc(k)}  {g:4} {s:4} {e:4}  {which(k):10}  {dict(c.most_common(3))}")
    sys.exit()

b = collections.defaultdict(lambda: [0, collections.Counter()])
for t, o, err in rows:
    if o == "error":
        x = b[int(t // 600) * 600]; x[0] += 1; x[1][err] += 1
inside = sum(v[0] for k, v in b.items() if which(k) != "-")
print(f"errors {sum(v[0] for v in b.values())}, in an injection window {inside}")
print("10 min from (UTC)  errors  in window   error kinds")
for k in sorted(b):
    print(f"{utc(k)}  {b[k][0]:6}  {which(k):10}  {dict(b[k][1].most_common(3))}")
