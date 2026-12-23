#!/usr/bin/env python3
"""Copies out of Grafana Cloud the soak series that exist only there
(memory, restarts, alerts, burn rates), before retention deletes them.
Standard library only. Read-only: one query_range per series and day.

Why it exists: the free tier keeps 14 days, so the first day of the soak
(from 11 December 22:00 UTC) starts to disappear on 25 December 22:00 UTC,
the hour the soak ends. The SLIs do not depend on it (the driver's
per-request log on the host is the source of those), but H4's memory and
restarts, and the alert timeline, do. Run it twice: once during week 2 for
everything so far, once after the end for the rest; each run merges into
the files already in --out.

Environment (a read token, never the soak host's write token):
  GC_PROM_URL         https://prometheus-prod-56-prod-us-east-2.grafana.net/api/prom
  GC_PROM_USER        the stack's Prometheus user (instance) id
  GC_PROM_READ_TOKEN  token of an access policy with metrics:read only

  export_prom.py --from 2026-12-11T22:00:00Z --to 2026-12-25T22:00:00Z --out prom/
"""
import argparse
import base64
import datetime as dt
import json
import os
import sys
import time
import urllib.parse
import urllib.request

DAY = 86400
# name: (PromQL, step in seconds). Names are the files analyze.py reads.
QUERIES = {
    "vllm_working_set": ('container_memory_working_set_bytes{namespace="soak",pod=~"qwen-.*",container!="",container!="POD"}', 300),
    "vllm_memory_limit": ('kube_pod_container_resource_limits{namespace="soak",pod=~"qwen-.*",resource="memory"}', 3600),
    "vllm_cpu_cores": ('sum by (pod) (rate(container_cpu_usage_seconds_total{namespace="soak",pod=~"qwen-.*",container!="",container!="POD"}[5m]))', 300),
    "restarts_1h": ('sum by (namespace, pod, container) (increase(kube_pod_container_status_restarts_total{namespace=~"soak|vllm-operator-system|model-promotion-bridge-system|mlflow|monitoring|kube-system"}[1h]))', 3600),
    "ready_replicas": ('sum(kube_pod_status_ready{namespace="soak",pod=~"qwen-.*",condition="true"})', 60),
    "nodes_not_ready": ('sum(kube_node_status_condition{condition="Ready",status="true"} == bool 0)', 60),
    "promotion_ready": ('max by (name) (kube_customresource_condition{customresource_kind="ModelPromotion",type="Ready"})', 60),
    "alerts_firing": ('ALERTS{alertname=~"Soak.*",alertstate="firing"}', 60),
    "burn_availability_1h": ("soak:availability_error:ratio_rate1h / 0.005", 300),
    "burn_latency_1h": ("soak:latency_bad:ratio_rate1h / 0.05", 300),
    "vllm_waiting": ('sum by (pod) (vllm:num_requests_waiting)', 300),
    "vllm_preemptions_1h": ('sum(increase(vllm:num_preemptions_total[1h]))', 3600),
    "driver_inflight": ("soak_inflight_requests", 60),
    "probe_errors_1h": ('sum(increase(soak_probe_total{outcome="error"}[1h]))', 3600),
    # Added 23 December for INC-004: was the host's CPU saturated during C6?
    # Every container's cores, to be summed against the VM's 16 vCPU, and the
    # scrape targets' up, to see which ones went missing (INC-003).
    "cpu_by_container": ('sum by (namespace, container) (rate(container_cpu_usage_seconds_total{container!="",container!="POD"}[5m]))', 60),
    "scrape_up": ('up', 60),
}


def parse(s):
    return dt.datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc).timestamp()


def query_range(base, auth, expr, t0, t1, step, opener=urllib.request.urlopen):
    qs = urllib.parse.urlencode({"query": expr, "start": t0, "end": t1, "step": step})
    req = urllib.request.Request(f"{base.rstrip('/')}/api/v1/query_range?{qs}", headers={"Authorization": auth})
    for attempt in range(4):
        try:
            with opener(req, timeout=120) as r:
                body = json.load(r)
            if body.get("status") != "success":
                raise RuntimeError(body)
            return body["data"]["result"]
        except Exception as e:  # noqa: BLE001  retry with backoff, then stop loudly
            if attempt == 3:
                raise
            print(f"  retry {attempt + 1} after {e}", file=sys.stderr)
            time.sleep(2 ** attempt * 5)


def merge(old, new):
    key = lambda m: json.dumps(m, sort_keys=True)  # noqa: E731
    by = {key(s["metric"]): {float(t): v for t, v in s["values"]} for s in old}
    for s in new:
        by.setdefault(key(s["metric"]), {}).update({float(t): v for t, v in s["values"]})
    return [{"metric": json.loads(k), "values": [[t, v[t]] for t in sorted(v)]} for k, v in sorted(by.items())]


def main(argv=None, opener=urllib.request.urlopen):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--from", dest="t0", required=True)
    ap.add_argument("--to", dest="t1", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--only", help="comma-separated query names")
    a = ap.parse_args(argv)
    base, user, tok = (os.environ.get(k) for k in ("GC_PROM_URL", "GC_PROM_USER", "GC_PROM_READ_TOKEN"))
    if not (base and user and tok):
        sys.exit("set GC_PROM_URL, GC_PROM_USER and GC_PROM_READ_TOKEN (a metrics:read token)")
    auth = "Basic " + base64.b64encode(f"{user}:{tok}".encode()).decode()
    t0, t1 = parse(a.t0), min(parse(a.t1), time.time())
    os.makedirs(a.out, exist_ok=True)
    names = a.only.split(",") if a.only else list(QUERIES)
    for name in names:
        expr, step = QUERIES[name]
        got, d, n = [], t0, 0
        while d < t1:
            e = min(d + DAY, t1)
            got = merge(got, query_range(base, auth, expr, d, e, step, opener))
            d, n = e, n + 1
        path = os.path.join(a.out, f"{name}.json")
        old = []
        if os.path.exists(path):
            with open(path) as f:
                old = json.load(f)
        res = merge(old, got)
        with open(path, "w") as f:
            json.dump(res, f)
        pts = sum(len(s["values"]) for s in res)
        first = min((s["values"][0][0] for s in res if s["values"]), default=None)
        print(f"{name}: {len(res)} series, {pts} points, from "
              f"{dt.datetime.fromtimestamp(first, dt.timezone.utc):%Y-%m-%dT%H:%MZ}" if first else f"{name}: no data")


if __name__ == "__main__":
    main()
