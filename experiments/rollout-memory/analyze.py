"""Results of rollout-memory runs (README "Measurements" and "Hypotheses").
Usage: analyze.py OUT_DIR RUN_DIR [RUN_DIR ...]
Each RUN_DIR is one run (run.sh's $OUT). Writes OUT_DIR/results.json and
OUT_DIR/results.md; exits 0 whatever the verdicts (it measures, it does not
gate). Rules fixed in the README before the first run.
"""
import json
import os
import re
import statistics
import sys

FULL = 0.9  # a copy is full at 90 % of TWIN_MIB resident
OOM_LINE = re.compile(r"oom-kill:constraint=(\w+),.*?task_memcg=(\S*?),task=([^,]+),pid=(\d+)")
POD_UID = re.compile(r"pod([0-9a-f]{8}_[0-9a-f]{4}_[0-9a-f]{4}_[0-9a-f]{4}_[0-9a-f]{12})")


def load(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def jsonl(path):
    if not os.path.exists(path):
        return []
    with open(path) as f:
        return [json.loads(ln) for ln in f if ln.strip()]


def text(path, default=""):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return default


def params(run):
    p = {}
    for ln in text(os.path.join(run, "params.env")).splitlines():
        if "=" in ln and not ln.startswith("#"):
            k, v = ln.split("=", 1)
            p[k.strip()] = v.strip()
    return p


def victims(kernel, uid_names):
    out = []
    for ln in kernel.splitlines():
        m = OOM_LINE.search(ln)
        if not m:
            continue
        u = POD_UID.search(m.group(2))
        uid = u.group(1).replace("_", "-") if u else None
        out.append({"constraint": m.group(1), "task": m.group(3), "pod": uid_names.get(uid, uid),
                    "model": m.group(3) == "vllm"})
    return out


def run_metrics(run):
    p = params(run)
    full_bytes = FULL * int(p.get("TWIN_MIB", "2048")) * 2**20
    samples = jsonl(os.path.join(run, "samples.jsonl"))
    t0 = float(text(os.path.join(run, "rollout-start"), "0") or 0)
    end = text(os.path.join(run, "rollout-end"))
    t1 = float(end) if end else None
    post = float(p.get("POST_S", "60"))
    copies, full, ready_min, run4_s, peak_vm, last_t = 0, 0, None, 0.0, 0, None
    uid_names, restarts = {}, {}
    for s in samples:
        peak_vm = max(peak_vm, s.get("vm") or 0)
        pods = s.get("pods")
        if pods is None:
            last_t = s["t"]
            continue
        for q in pods:
            uid_names[q["uid"]] = q["name"]
            restarts[q["name"]] = max(restarts.get(q["name"], 0), q.get("restarts", 0))
        n_run = sum(1 for q in pods if q["running"])
        n_full = sum(1 for q in pods if q["running"] and (q.get("mem") or 0) >= full_bytes)
        copies, full = max(copies, n_run), max(full, n_full)
        if n_run >= 4 and last_t is not None:
            run4_s += s["t"] - last_t
        if s["t"] >= t0 and (t1 is None or s["t"] <= t1):
            r = sum(1 for q in pods if q["ready"] and not q["deleting"])
            ready_min = r if ready_min is None else min(ready_min, r)
        last_t = s["t"]
    pods_end = load(os.path.join(run, "pods.json"), {})
    for q in pods_end.get("items", []):
        uid_names.setdefault(q["metadata"]["uid"], q["metadata"]["namespace"] + "/" + q["metadata"]["name"])
    kernel = text(os.path.join(run, "kernel.txt")) or text(os.path.join(run, "dmesg.txt"))
    vic = victims(kernel, uid_names)
    ev = dict(ln.split() for ln in text(os.path.join(run, "vm-memory.events")).splitlines() if ln.strip())
    stop = (t1 or (samples[-1]["t"] if samples else t0)) + post
    reqs = [r for r in jsonl(os.path.join(run, "driver.jsonl")) if t0 <= r["t"] <= stop]
    errs = {}
    for r in reqs:
        if not r["ok"]:
            errs[r["err"]] = errs.get(r["err"], 0) + 1
    nodes_end = {q["spec"].get("nodeName") for q in pods_end.get("items", [])
                 if q["metadata"].get("labels", {}).get("app") == "qwen"}
    vs = load(os.path.join(run, "vllmservice.json"), {})
    return {
        "run": os.path.basename(os.path.normpath(run)), "arm": text(os.path.join(run, "arm"), "?"),
        "sizes": json.loads(text(os.path.join(run, "sizes.json"), "{}") or "{}"),
        "copies_max": copies, "full_max": full, "run4_s": round(run4_s, 1),
        "ready_min": ready_min, "rollout_s": round(t1 - t0, 1) if t1 else None,
        "oom_kills": int(ev.get("oom_kill", 0)), "victims": vic,
        "first_victim_model": vic[0]["model"] if vic else None,
        "requests": len(reqs), "errors": sum(errs.values()), "errors_by_kind": errs,
        "model_restarts": sum(restarts.values()),
        "nodes_end": sorted(n for n in nodes_end if n), "vm_peak": peak_vm,
        "service_phase": vs.get("status", {}).get("phase"),
        "quota_refusals": text(os.path.join(run, "events.txt")).count("exceeded quota"),
    }


def verdicts(runs):
    by = {}
    for r in runs:
        by.setdefault(r["arm"], []).append(r)
    a, p, q, rr = by.get("A", []), by.get("P", []), by.get("Q", []), by.get("R", [])
    h = {}
    h["H1"] = bool(a) and all(r["copies_max"] >= 4 and r["run4_s"] >= 30 for r in a)
    h["H2"] = bool(a) and all(r["oom_kills"] >= 1 and r["errors"] >= 1 and r["first_victim_model"] is False for r in a)
    h["H3"] = bool(p) and all(r["copies_max"] >= 4 for r in p) and \
        sum(1 for r in p if r["oom_kills"] >= 1 or r["errors"] >= 1) >= min(2, len(p))
    h["H4"] = bool(q) and bool(rr) and all(r["copies_max"] <= 3 and r["oom_kills"] == 0 and r["errors"] == 0
                                           and (r["ready_min"] or 0) >= 2 for r in q + rr)
    h["H5"] = bool(rr) and all(r["rollout_s"] is not None and r["rollout_s"] <= 600 and len(r["nodes_end"]) == 2
                               and r["service_phase"] == "Ready" for r in rr)
    h["Q runs ending on one node (reported, no rule)"] = sum(1 for r in q if len(r["nodes_end"]) == 1)
    med = {k: statistics.median([r["rollout_s"] for r in v if r["rollout_s"] is not None] or [0]) for k, v in by.items()}
    return h, med


def markdown(runs, h, med):
    rows = ["| Run | Arm | Copies running max (full) | s with 4 running | Ready min | OOM kills | Victims | Model restarts | Errors | Rollout s | Nodes at end | Service |",
            "|---|---|---|---|---|---|---|---|---|---|---|---|"]
    for r in sorted(runs, key=lambda r: (r["arm"], r["run"])):
        names = [v["task"] for v in r["victims"]]
        fv = ", ".join(dict.fromkeys(names)) if names else "none"
        rows.append(f"| {r['run']} | {r['arm']} | {r['copies_max']} ({r['full_max']}) | {r['run4_s']} | {r['ready_min']} | "
                    f"{r['oom_kills']} | {fv} | {r['model_restarts']} | {r['errors']} {r['errors_by_kind'] or ''} | {r['rollout_s']} | "
                    f"{len(r['nodes_end'])} | {r['service_phase']} |")
    rows.append("")
    rows += [f"- {k}: {v if not isinstance(v, bool) else ('holds' if v else 'refuted')}" for k, v in h.items()]
    rows.append(f"- Median rollout seconds by arm: {med}")
    return "\n".join(rows) + "\n"


if __name__ == "__main__":
    out, dirs = sys.argv[1], sys.argv[2:]
    runs = [run_metrics(d) for d in dirs]
    h, med = verdicts(runs)
    os.makedirs(out, exist_ok=True)
    with open(os.path.join(out, "results.json"), "w") as f:
        json.dump({"runs": runs, "hypotheses": h, "median_rollout_s": med}, f, indent=1)
    md = markdown(runs, h, med)
    with open(os.path.join(out, "results.md"), "w") as f:
        f.write(md)
    print(md)
