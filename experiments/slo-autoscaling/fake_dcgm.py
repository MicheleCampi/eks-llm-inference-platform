#!/usr/bin/env python3
"""A stand-in for dcgm-exporter on kind, where there is no GPU (README,
"DCGM on kind"). Standard library only; runs in a pod with a service account
that may list pods in the model namespace.

Every COLLECT_S seconds (1 s, the --collect-interval of the real exporter in
gke gpu-dra/stack/dcgm.yaml) it lists the Running model pods, gives each one
fake GPU (one per pod, as the platform allocates one per replica), reads the
pod's own vLLM gauges and publishes, with the label set dcgm-exporter 4.9.0
uses when it maps devices to pods (gpu, UUID, device, modelName, Hostname,
container, namespace, pod):

  DCGM_FI_DEV_GPU_UTIL   100 if the model server had a running request at the
                         collect, else 0: the field is the share of time a
                         kernel ran, sampled at the collect interval. A model,
                         not a measurement: the loop's numbers do not depend on
                         it (README).
  DCGM_FI_DEV_FB_USED    0.9 x 23034 MiB while the pod runs: vLLM reserves
                         --gpu-memory-utilization (0.9) of an L4 at start.
  DCGM_FI_DEV_FB_FREE    the rest.
  DCGM_FI_DEV_XID_ERROR  0.

/inject?pod=NAME&field=GPU_UTIL&value=95 pins one field of one pod's GPU
until /clear?pod=NAME (H7), by GET so that `kubectl get --raw` through the
API server's service proxy can drive it. /metrics serves the text format.
"""
import http.server
import json
import os
import re
import ssl
import threading
import time
import urllib.parse
import urllib.request

NS = os.environ.get("MODEL_NAMESPACE", "bench")
SELECTOR = os.environ.get("MODEL_SELECTOR", "app=model")
COLLECT_S = float(os.environ.get("COLLECT_S", "1"))
FB_TOTAL_MIB = 23034          # NVIDIA L4, as nvidia-smi reports it
FB_RESERVED = 0.9             # vLLM --gpu-memory-utilization default
SA = "/var/run/secrets/kubernetes.io/serviceaccount"

state = {"text": "", "pins": {}}
lock = threading.Lock()


def pods():
    host = os.environ["KUBERNETES_SERVICE_HOST"]
    port = os.environ["KUBERNETES_SERVICE_PORT"]
    url = (f"https://{host}:{port}/api/v1/namespaces/{NS}/pods?"
           + urllib.parse.urlencode({"labelSelector": SELECTOR}))
    ctx = ssl.create_default_context(cafile=f"{SA}/ca.crt")
    req = urllib.request.Request(url, headers={"Authorization": "Bearer " + open(f"{SA}/token").read().strip()})
    with urllib.request.urlopen(req, context=ctx, timeout=5) as r:
        items = json.load(r)["items"]
    return sorted((p for p in items if p["status"].get("phase") == "Running" and p["status"].get("podIP")
                   and not p["metadata"].get("deletionTimestamp")), key=lambda p: p["metadata"]["name"])


def running(ip):
    try:
        with urllib.request.urlopen(f"http://{ip}:8000/metrics", timeout=0.8) as r:
            text = r.read().decode()
    except Exception:
        return None
    n = 0.0
    for line in text.splitlines():
        m = re.match(r"^vllm:num_requests_running(\{[^}]*\})?\s+([0-9.eE+-]+)", line)
        if m:
            n += float(m.group(2))
    return n


def collect():
    while True:
        t0 = time.monotonic()
        try:
            lines = []
            for i, p in enumerate(pods()):
                name, uid = p["metadata"]["name"], p["metadata"]["uid"]
                labels = (f'gpu="0",UUID="GPU-fake-{uid}",device="nvidia0",modelName="NVIDIA L4",'
                          f'Hostname="{p["spec"].get("nodeName", "")}",container="sim",namespace="{NS}",pod="{name}"')
                busy = running(p["status"]["podIP"])
                fields = {
                    "GPU_UTIL": 100 if busy else 0,
                    "FB_USED": round(FB_TOTAL_MIB * FB_RESERVED),
                    "FB_FREE": FB_TOTAL_MIB - round(FB_TOTAL_MIB * FB_RESERVED),
                    "XID_ERROR": 0,
                }
                with lock:
                    fields.update(state["pins"].get(name, {}))
                for f, v in fields.items():
                    lines.append(f"DCGM_FI_DEV_{f}{{{labels}}} {v}")
            text = "".join(
                f"# TYPE DCGM_FI_DEV_{f} gauge\n" + "".join(l + "\n" for l in lines if l.startswith(f"DCGM_FI_DEV_{f}{{"))
                for f in ("GPU_UTIL", "FB_USED", "FB_FREE", "XID_ERROR"))
            with lock:
                state["text"] = text
        except Exception as exc:  # keep serving the last collect
            print(json.dumps({"collect_error": str(exc)[:200]}), flush=True)
        time.sleep(max(0.0, COLLECT_S - (time.monotonic() - t0)))


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        if self.path.startswith(("/inject", "/clear")):
            return self.control()
        if self.path.startswith("/health"):
            body = b"ok\n"
        else:
            with lock:
                body = state["text"].encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.end_headers()
        self.wfile.write(body)

    def control(self):
        u = urllib.parse.urlparse(self.path)
        q = urllib.parse.parse_qs(u.query)
        pod = q["pod"][0]
        with lock:
            if u.path == "/inject":
                state["pins"].setdefault(pod, {})[q["field"][0]] = float(q["value"][0])
            elif u.path == "/clear":
                state["pins"].pop(pod, None)
        print(json.dumps({"t": time.time(), "path": u.path, "query": q}), flush=True)
        body = b"ok\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.end_headers()
        self.wfile.write(body)


if __name__ == "__main__":
    threading.Thread(target=collect, daemon=True).start()
    http.server.ThreadingHTTPServer(("", 9400), H).serve_forever()
