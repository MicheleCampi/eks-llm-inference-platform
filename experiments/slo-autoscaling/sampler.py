#!/usr/bin/env python3
"""Every 5 s, one JSON line of what the loop is doing, from the API server
only (so it keeps working while Prometheus is down in the fallback drill):
model pods (name, phase, Ready, created), the HPA KEDA made (desired and
current replicas, each trigger's current value), the ScaledObject's
conditions (Ready, Active, Fallback) and Prometheus's ready replicas.
Runs on the runner until killed. Usage: sampler.py OUT.jsonl"""
import json
import subprocess
import sys
import time


def get(*args):
    r = subprocess.run(["kubectl", "--request-timeout=4s", *args, "-o", "json"], capture_output=True, text=True)
    return json.loads(r.stdout) if r.returncode == 0 and r.stdout else None


def ready(p):
    return any(c["type"] == "Ready" and c["status"] == "True" for c in p.get("status", {}).get("conditions", []))


def main():
    out = open(sys.argv[1], "a", buffering=1)
    while True:
        t = time.time()
        row = {"t": round(t, 2)}
        pods = get("-n", "bench", "get", "pods", "-l", "app=model")
        row["pods"] = [{"name": p["metadata"]["name"], "phase": p["status"].get("phase"), "ready": ready(p),
                        "terminating": bool(p["metadata"].get("deletionTimestamp")),
                        "created": p["metadata"]["creationTimestamp"]} for p in (pods or {}).get("items", [])]
        hpa = get("-n", "bench", "get", "hpa", "keda-hpa-model")
        if hpa:
            st = hpa.get("status", {})
            row["hpa"] = {"desired": st.get("desiredReplicas"), "current": st.get("currentReplicas"),
                          "metrics": [m.get("external", {}).get("current", {}).get("averageValue")
                                      for m in st.get("currentMetrics") or []]}
        so = get("-n", "bench", "get", "scaledobject", "model")
        if so:
            row["so"] = {c["type"]: c["status"] for c in so.get("status", {}).get("conditions", [])}
        prom = get("-n", "monitoring", "get", "deploy", "prometheus")
        row["prometheus_ready"] = (prom or {}).get("status", {}).get("readyReplicas", 0)
        out.write(json.dumps(row) + "\n")
        time.sleep(max(0.0, 5 - (time.time() - t)))


if __name__ == "__main__":
    main()
