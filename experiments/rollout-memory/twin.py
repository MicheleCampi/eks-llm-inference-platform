#!/usr/local/bin/python3
"""Memory twin of one vLLM replica (README "The model copy"). Installed in
the image as /usr/local/bin/vllm, so the operator's own pod spec
(`vllm serve <model> --host 0.0.0.0 --port 8000 ...`) starts it unchanged;
every argument is ignored.

What it keeps of vLLM: the memory of a copy and when it is taken (TWIN_MIB
resident by TWIN_MEM_S seconds after start, written page by page so it is
anon memory, not a promise), the time to Ready (/health and the completions
API answer 200 only from TWIN_READY_S), the endpoints the operator's startup
probe calls (/v1/models, /v1/completions), and the exit on SIGTERM after the
pod's pre-stop sleep. What it does not keep: compute, tokens, streaming.
"""
import json
import os
import signal
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MIB = 1 << 20
CHUNK_MIB = 64
total_mib = int(os.environ.get("TWIN_MIB", "2048"))
mem_s = float(os.environ.get("TWIN_MEM_S", "60"))
ready_s = float(os.environ.get("TWIN_READY_S", "90"))
reply_s = float(os.environ.get("TWIN_REPLY_S", "0.2"))
start = time.monotonic()
blocks = []


def log(**kv):
    kv["t"] = round(time.time(), 3)
    print(json.dumps(kv), flush=True)


def load():
    # Evenly over mem_s, as a server loading its weights and KV cache.
    n = max(1, total_mib // CHUNK_MIB)
    for i in range(n):
        blocks.append(bytearray(b"\x01") * (CHUNK_MIB * MIB))
        time.sleep(max(0.0, start + mem_s * (i + 1) / n - time.monotonic()))
    log(ev="full", mib=n * CHUNK_MIB)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def send(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def ready(self):
        return time.monotonic() - start >= ready_s

    def do_GET(self):
        if not self.ready():
            return self.send(503, {"error": "loading"})
        if self.path.startswith("/v1/models"):
            return self.send(200, {"data": [{"id": "twin"}]})
        return self.send(200, {})

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n:
            self.rfile.read(n)
        if not self.ready():
            return self.send(503, {"error": "loading"})
        time.sleep(reply_s)
        return self.send(200, {"choices": [{"text": " twin"}], "usage": {"completion_tokens": 1}})


def on_term(*_):
    log(ev="sigterm")
    # vLLM ends its in-flight requests within --shutdown-timeout; the twin's
    # requests last reply_s, so one second is enough.
    threading.Timer(1.0, lambda: os._exit(0)).start()


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, on_term)
    log(ev="start", mib=total_mib, mem_s=mem_s, ready_s=ready_s, argv=sys.argv[1:3])
    threading.Thread(target=load, daemon=True).start()
    ThreadingHTTPServer(("0.0.0.0", 8000), Handler).serve_forever()
