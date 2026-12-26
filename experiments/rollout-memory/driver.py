"""Constant-rate client of the twin (README "Traffic"). Like the soak's
driver it resolves the Service's name for every request and opens a new
connection each time, so a DNS or router failure is a client error as it
was on 16 and 24 December. One JSON line per request in OUT:
{"t": send time, "ok": bool, "err": kind or null, "s": duration}.
"""
import http.client
import json
import os
import socket
import threading
import time

HOST = os.environ.get("TARGET_HOST", "qwen.soak.svc.cluster.local")
PORT = int(os.environ.get("TARGET_PORT", "8000"))
RATE = float(os.environ.get("RATE", "4"))
TIMEOUT = float(os.environ.get("TIMEOUT_S", "10"))
OUT = os.environ.get("OUT", "/data/driver.jsonl")
lock = threading.Lock()
out = open(OUT, "a", buffering=1)
BODY = json.dumps({"model": "twin", "prompt": "Write one sentence about the sea.", "max_tokens": 16})


def one(t):
    err = None
    try:
        ip = socket.getaddrinfo(HOST, PORT, socket.AF_INET, socket.SOCK_STREAM)[0][4][0]
    except OSError:
        err = "dns"
    if err is None:
        try:
            c = http.client.HTTPConnection(ip, PORT, timeout=TIMEOUT)
            c.request("POST", "/v1/completions", BODY, {"Content-Type": "application/json"})
            r = c.getresponse()
            r.read()
            c.close()
            if r.status != 200:
                err = f"http_{r.status}"
        except ConnectionRefusedError:
            err = "refused"
        except (TimeoutError, socket.timeout):
            err = "timeout"
        except OSError as e:
            err = type(e).__name__
    line = json.dumps({"t": round(t, 3), "ok": err is None, "err": err, "s": round(time.time() - t, 3)})
    with lock:
        out.write(line + "\n")


if __name__ == "__main__":
    nxt = time.time()
    while True:
        threading.Thread(target=one, args=(nxt,), daemon=True).start()
        nxt += 1.0 / RATE
        time.sleep(max(0.0, nxt - time.time()))
