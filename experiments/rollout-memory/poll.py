"""Sampler on the runner, outside the "VM" cgroup (README "Measurements").
Usage: poll.py VM_CGROUP_DIR NAMESPACE OUT.jsonl
Once a second: the VM cgroup's memory.current and oom_kill counter, and for
every pod of the model (label app=qwen) its phase, deletion, readiness, the
state of its container and the memory.current of its own cgroup. Stops on
SIGTERM. A kubectl call that times out writes pods: null for that second.
"""
import json
import os
import signal
import subprocess
import sys
import time

vm, ns, path = sys.argv[1:4]
stop = False
cg = {}


def on_term(*_):
    global stop
    stop = True


def read(p):
    try:
        with open(p) as f:
            return f.read()
    except OSError:
        return None


def events():
    s = read(os.path.join(vm, "memory.events")) or ""
    return {k: int(v) for k, v in (ln.split() for ln in s.splitlines() if ln.strip())}


def pod_cgroup(uid):
    if uid in cg:
        return cg[uid]
    key = "pod" + uid.replace("-", "_")
    for root, dirs, _ in os.walk(vm):
        for d in dirs:
            if key in d and d.endswith(".slice"):
                cg[uid] = os.path.join(root, d)
                return cg[uid]
        if root.count(os.sep) - vm.count(os.sep) > 6:
            dirs[:] = []
    return None


def pods():
    try:
        r = subprocess.run(["kubectl", "--request-timeout=4s", "-n", ns, "get", "pods", "-l", "app=qwen", "-o", "json"],
                           capture_output=True, text=True, timeout=6)
        items = json.loads(r.stdout)["items"]
    except (subprocess.TimeoutExpired, ValueError, KeyError):
        return None
    res = []
    for p in items:
        st = p.get("status", {})
        cs = {c["name"]: c for c in st.get("containerStatuses", []) or []}
        inf = cs.get("inference", {})
        cond = {c["type"]: c["status"] for c in st.get("conditions", []) or []}
        uid = p["metadata"]["uid"]
        d = pod_cgroup(uid)
        mem = read(os.path.join(d, "memory.current")) if d else None
        res.append({
            "name": p["metadata"]["name"], "uid": uid, "node": p["spec"].get("nodeName"),
            "rs": p["metadata"].get("labels", {}).get("pod-template-hash"),
            "phase": st.get("phase"), "deleting": "deletionTimestamp" in p["metadata"],
            "ready": cond.get("Ready") == "True",
            "running": "running" in (inf.get("state") or {}),
            "restarts": inf.get("restartCount", 0),
            "mem": int(mem) if mem else None,
        })
    return res


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, on_term)
    with open(path, "a", buffering=1) as out:
        while not stop:
            t = time.time()
            cur = read(os.path.join(vm, "memory.current"))
            out.write(json.dumps({"t": round(t, 3), "vm": int(cur) if cur else None,
                                  "events": events(), "pods": pods()}) + "\n")
            time.sleep(max(0.0, t + 1.0 - time.time()))
