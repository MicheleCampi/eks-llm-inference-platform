#!/usr/bin/env python3
"""Week schedule of the soak (README "Traffic"), from the Azure LLM inference
trace 2024. Standard library only.

  trace_week.py download DIR
      downloads both one-week CSVs into DIR and checks their SHA-256.
  trace_week.py lengths DIR OUT.json [--n 400]
      a seeded sample of scaled [context, generated] pairs from both traces
      (the --lengths format of experiments/trace-replay/replay.py), for the
      calibration runs of phase 0 (closed loop for T and P, ladder for C).
  trace_week.py build DIR C OUT.csv.gz [--seed 20261210]
      thins both traces together, uniformly and seeded, to a mean offered
      rate of 0.6 x C req/s over the week; maps each arrival to its weekday
      and UTC time of day (offset in seconds from Monday 00:00 UTC); scales
      lengths by 1/8 (minimum 1) and clips the context so that context +
      generated <= 2000; writes offset,workload,ctx,gen sorted by offset, and
      OUT.stats.json (rows, clipped, mean rate, busiest and quietest minute
      against C).
"""
import argparse
import collections
import datetime
import gzip
import hashlib
import json
import os
import random
import sys
import urllib.request

URL = "https://github.com/Azure/AzurePublicDataset/releases/download/dataset-llm-2024/AzureLLMInferenceTrace_{}_1week.csv"
SHA256 = {
    "conv": "a0cc9b969a9bbf0fd811802cbf4323edd3a209ace791e3799ad4f9207f213941",
    "code": "71de5c55cbc35f8f1ed0b6b7806b4cd1e9764b0058469725a6aac98023a1448f",
}
WORKLOAD = {"conv": "chat", "code": "code"}
ROWS = {"conv": 27303999, "code": 16803695}
SCALE = 8
MAX_TOKENS = 2048 - 48
WEEK = 7 * 86400


def path(d, name):
    return os.path.join(d, f"{name}.csv")


def sha256(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def download(d):
    os.makedirs(d, exist_ok=True)
    for name, digest in SHA256.items():
        p = path(d, name)
        if not os.path.exists(p) or sha256(p) != digest:
            print(f"downloading {name}", flush=True)
            urllib.request.urlretrieve(URL.format(name), p)
        got = sha256(p)
        if got != digest:
            sys.exit(f"{name}: SHA-256 {got}, expected {digest}: stop")
        print(f"{name}: SHA-256 ok ({digest})")


def scaled(ctx, gen):
    c, g = max(1, int(ctx) // SCALE), max(1, int(gen) // SCALE)
    clipped = c + g > MAX_TOKENS
    return (MAX_TOKENS - g if clipped else c), g, clipped


def rows(d, name):
    with open(path(d, name)) as f:
        assert f.readline().strip() == "TIMESTAMP,ContextTokens,GeneratedTokens"
        for line in f:
            ts, c, g = line.rstrip().split(",")
            yield ts, c, g


def offset(ts):
    # "2024-05-12 00:00:00.001163+00:00": weekday and UTC time of day.
    t = datetime.datetime.fromisoformat(ts)
    return t.weekday() * 86400 + t.hour * 3600 + t.minute * 60 + t.second + t.microsecond / 1e6


def lengths(d, out, n):
    rnd = random.Random(1)
    p = n / sum(ROWS.values())
    pairs = []
    for name in SHA256:
        for _, c, g in rows(d, name):
            if rnd.random() < p:
                c2, g2, _ = scaled(c, g)
                pairs.append([c2, g2])
    rnd.shuffle(pairs)
    json.dump(pairs, open(out, "w"))
    print(f"{len(pairs)} length pairs -> {out}")


def build(d, c, out, seed):
    target = 0.6 * c * WEEK
    p = target / sum(ROWS.values())
    if p >= 1:
        sys.exit(f"0.6 x C = {0.6 * c} req/s is above the traces' mean rate: nothing to thin")
    rnd = random.Random(seed)
    kept, clipped = [], 0
    for name in SHA256:
        for ts, ctx, gen in rows(d, name):
            if rnd.random() < p:
                c2, g2, cl = scaled(ctx, gen)
                clipped += cl
                kept.append((offset(ts), WORKLOAD[name], c2, g2))
    kept.sort()
    with gzip.open(out, "wt") as f:
        f.write("offset,workload,ctx,gen\n")
        for o, w, c2, g2 in kept:
            f.write(f"{o:.3f},{w},{c2},{g2}\n")
    per_min = collections.Counter(int(o // 60) for o, *_ in kept)
    rates = [per_min.get(m, 0) / 60 for m in range(WEEK // 60)]
    stats = {
        "C": c, "thinning_p": p, "seed": seed, "rows": len(kept), "clipped": clipped,
        "mean_rate": len(kept) / WEEK, "busiest_minute_rate": max(rates), "quietest_minute_rate": min(rates),
        "busiest_minute_vs_C": max(rates) / c,
        "minutes_above_C": sum(r > c for r in rates),
        "by_workload": dict(collections.Counter(w for _, w, *_ in kept)),
        "sha256": sha256(out),
    }
    json.dump(stats, open(out.replace(".csv.gz", "") + ".stats.json", "w"), indent=1)
    print(json.dumps(stats))


def main():
    a = argparse.ArgumentParser()
    s = a.add_subparsers(dest="cmd", required=True)
    s.add_parser("download").add_argument("dir")
    l = s.add_parser("lengths")
    l.add_argument("dir"); l.add_argument("out"); l.add_argument("--n", type=int, default=400)
    b = s.add_parser("build")
    b.add_argument("dir"); b.add_argument("c", type=float); b.add_argument("out")
    b.add_argument("--seed", type=int, default=20261210)
    x = a.parse_args()
    if x.cmd == "download":
        download(x.dir)
    elif x.cmd == "lengths":
        lengths(x.dir, x.out, x.n)
    else:
        build(x.dir, x.c, x.out, x.seed)


if __name__ == "__main__":
    main()
