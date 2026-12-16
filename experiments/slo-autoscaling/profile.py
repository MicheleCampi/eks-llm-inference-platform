#!/usr/bin/env python3
"""Load of the loop (README "Load"), from the Azure LLM inference trace of
../trace-replay (AzureLLMInferenceTrace_conv.csv, pinned there by SHA-256).

  profile.py lengths CSV N SEED OUT      N (context, generated) pairs from the window, for C1
  profile.py schedule CSV C1 SEED OUT    the window in real time, thinned so that its busiest
                                         minute after the warm-up offers PEAK_X x C1 req/s

The window is 18:25:00-19:10:00 of 2023-11-16 (UTC, the trace's own clock):
45 minutes in real time, the first WARMUP_S of them a warm-up that the
report does not count. Lengths follow ../trace-replay's rules (divided by 8,
clipped to the context window). Arrivals are kept with one probability p for
the whole window (seeded), so the shape of the hour is the trace's. If p
would exceed 1 every arrival is kept and the peak stays below PEAK_X x C1
(written in the meta).
"""
import collections
import datetime as dt
import json
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "trace-replay"))
import trace  # noqa: E402  (../trace-replay/trace.py: load, scale)

START = dt.datetime(2023, 11, 16, 18, 25, 0)   # fixed in README.md
WINDOW_S = 2700
WARMUP_S = 300
PEAK_X = 3.0


def window(csv_path):
    end = START + dt.timedelta(seconds=WINDOW_S)
    out = []
    for t, c, g in trace.load(csv_path):
        if START <= t < end:
            sc, sg, _ = trace.scale(c, g)
            out.append([round((t - START).total_seconds(), 4), sc, sg])
    return out


def main():
    cmd, csv_path = sys.argv[1], sys.argv[2]
    reqs = window(csv_path)
    if cmd == "lengths":
        n, seed, out = int(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
        pairs = [[r[1], r[2]] for r in random.Random(seed).sample(reqs, n)]
        json.dump(pairs, open(out, "w"))
        print(json.dumps({"pairs": len(pairs)}))
        return
    c1, seed, out = float(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
    per_min = collections.Counter(int(r[0] // 60) for r in reqs if r[0] >= WARMUP_S)
    busiest_min, busiest_n = max(per_min.items(), key=lambda kv: (kv[1], -kv[0]))
    p = PEAK_X * c1 / (busiest_n / 60)
    rnd = random.Random(seed)
    kept = reqs if p >= 1 else [r for r in reqs if rnd.random() < p]
    kept_min = collections.Counter(int(r[0] // 60) for r in kept)
    meta = {
        "source": "AzureLLMInferenceTrace_conv.csv", "window_start": START.isoformat(), "window_s": WINDOW_S,
        "warmup_s": WARMUP_S, "replay_s": WINDOW_S, "c1": c1, "peak_x": PEAK_X,
        "trace_busiest_minute": busiest_min, "trace_busiest_minute_requests": busiest_n,
        "keep_probability": round(min(p, 1.0), 6), "capped": p >= 1, "seed": seed,
        "requests": len(kept), "measured_requests": sum(1 for r in kept if r[0] >= WARMUP_S),
        "mean_rps": round(len(kept) / WINDOW_S, 4),
        "per_minute": [kept_min.get(i, 0) for i in range(WINDOW_S // 60)],
        "length_divisor": trace.LENGTH_DIVISOR,
    }
    json.dump({"meta": meta, "requests": kept}, open(out, "w"))
    print(json.dumps({k: v for k, v in meta.items() if k != "per_minute"}))
    print(json.dumps({"per_minute": meta["per_minute"]}))


if __name__ == "__main__":
    main()
