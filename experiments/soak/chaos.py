#!/usr/bin/env python3
"""Sealed chaos calendar of the soak (README "Chaos calendar"). Standard library only.

  chaos.py plan START_EPOCH OUT.json
      draws the calendar with a secret seed read from /dev/urandom (never
      printed, never stored): each injection C1-C11 once, at a minute between
      08:00 and 21:00 CET (07:00-20:00 UTC in December), none in the first 24 h,
      at least 18 h apart, in random order, all before START + 14 days - 12 h
      (so that each has time to end). Writes OUT.json read-only and prints only
      its SHA-256: that hash goes in a README amendment before the start.
  chaos.py run CALENDAR.json STATE_DIR
      what the systemd timer runs every minute: starts every injection whose
      time has come and that has not started, and ends every one whose
      duration is over, through chaos.sh; appends each action with its UTC
      start and end and exit code to STATE_DIR/chaos-log.jsonl. Idempotent:
      the log is the state.
  chaos.py reveal CALENDAR.json
      prints the calendar (at the end of the soak) and its SHA-256.
"""
import hashlib
import json
import os
import random
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
# (name, duration in minutes before the automatic end; None = no end step)
INJECTIONS = [
    ("C1", None),   # delete one vLLM pod, grace 0
    ("C2", 30),     # drain the worker of one replica, uncordon after 30 min
    ("C3", None),   # operator upgrade or rolling restart
    ("C4", None),   # promotion A -> B
    ("C5", 240),    # tampered promotion; automatic rollback after 4 h if nobody acted
    ("C6", 360),    # slow version; automatic rollback after 6 h if nobody mitigated
    ("C7", 30),     # traffic surge 2x
    ("C8", 20),     # Alloy scaled to 0
    ("C9", 10),     # CoreDNS scaled to 0
    ("C10", None),  # restart of the control-plane container
    ("C11", 30),    # noisy neighbour on model-a's shared cores
]
DAY = 86400
GAP = 18 * 3600


def sha(path):
    return hashlib.sha256(open(path, "rb").read()).hexdigest()


def plan(start, out):
    rnd = random.Random(int.from_bytes(os.urandom(16), "big"))
    end = start + 14 * DAY - 12 * 3600
    first_day = (start + DAY) // DAY * DAY
    slots = [d + h * 3600 + m * 60 for d in range(first_day, end, DAY) for h in range(7, 20) for m in range(60)]
    slots = [s for s in slots if start + DAY <= s <= end]
    for _ in range(100000):
        times = sorted(rnd.sample(slots, len(INJECTIONS)))
        if all(b - a >= GAP for a, b in zip(times, times[1:])):
            break
    else:
        sys.exit("no calendar with 18 h gaps found")
    names = [n for n, _ in INJECTIONS]
    rnd.shuffle(names)
    dur = dict(INJECTIONS)
    cal = [{"id": n, "at": t, "at_utc": time.strftime("%Y-%m-%dT%H:%MZ", time.gmtime(t)), "end_after_min": dur[n]}
           for n, t in zip(names, times)]
    with open(out, "w") as f:
        json.dump({"start": start, "injections": cal}, f, indent=1)
    os.chmod(out, 0o400)
    print(sha(out))


def log(state, row):
    with open(os.path.join(state, "chaos-log.jsonl"), "a") as f:
        f.write(json.dumps(row) + "\n")


def done(state):
    seen = set()
    p = os.path.join(state, "chaos-log.jsonl")
    if os.path.exists(p):
        for line in open(p):
            r = json.loads(line)
            seen.add((r["id"], r["step"]))
    return seen


def act(state, inj, step):
    t0 = time.time()
    r = subprocess.run(["bash", os.path.join(HERE, "chaos.sh"), inj["id"], step],
                       capture_output=True, text=True, timeout=1800)
    log(state, {"id": inj["id"], "step": step, "start": t0, "end": time.time(),
                "start_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t0)), "rc": r.returncode,
                "out": (r.stdout + r.stderr)[-2000:]})


def run(calendar, state):
    os.makedirs(state, exist_ok=True)
    cal = json.load(open(calendar))
    seen = done(state)
    now = time.time()
    for inj in cal["injections"]:
        if now >= inj["at"] and (inj["id"], "start") not in seen:
            act(state, inj, "start")
        mins = inj["end_after_min"]
        if mins and now >= inj["at"] + mins * 60 and (inj["id"], "start") in seen | done(state) \
                and (inj["id"], "end") not in seen:
            act(state, inj, "end")


def main():
    cmd = sys.argv[1]
    if cmd == "plan":
        plan(int(sys.argv[2]), sys.argv[3])
    elif cmd == "run":
        run(sys.argv[2], sys.argv[3])
    elif cmd == "reveal":
        print(open(sys.argv[2]).read())
        print(sha(sys.argv[2]))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
