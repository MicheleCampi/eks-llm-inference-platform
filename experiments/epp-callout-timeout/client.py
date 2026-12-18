"""N concurrent requests through the Gateway, all at once; one JSON line each.

Every request asks for exactly MAX_TOKENS tokens (ignore_eos), so with one
replica and an in-flight limit of 1 the EPP's flow-control queue holds the
k-th request for about (k - 1) x the service time. Prints the status, the
time to the answer and the first bytes of the body.
"""
import argparse, http.client, json, threading, time, urllib.parse

ap = argparse.ArgumentParser()
ap.add_argument("--url", required=True)
ap.add_argument("--model", required=True)
ap.add_argument("--n", type=int, default=8)
ap.add_argument("--max-tokens", type=int, default=1000)
ap.add_argument("--arm", required=True)
a = ap.parse_args()
u = urllib.parse.urlparse(a.url)
out, lock = [], threading.Lock()
t0 = time.monotonic()


def one(i):
    body = json.dumps({"model": a.model, "max_tokens": a.max_tokens, "ignore_eos": True,
                       "messages": [{"role": "user", "content": f"request {i}"}]})
    s = time.monotonic()
    rec = {"arm": a.arm, "i": i}
    try:
        c = http.client.HTTPConnection(u.hostname, u.port or 80, timeout=180)
        c.request("POST", "/v1/chat/completions", body, {"content-type": "application/json"})
        r = c.getresponse()
        data = r.read()
        rec.update(code=r.status, body=data[:160].decode(errors="replace"))
    except Exception as e:  # noqa: BLE001 - recorded, not raised
        rec.update(code=0, body=repr(e)[:160])
    rec["seconds"] = round(time.monotonic() - s, 3)
    rec["start"] = round(s - t0, 3)
    with lock:
        out.append(rec)


ts = [threading.Thread(target=one, args=(i,)) for i in range(a.n)]
for t in ts:
    t.start()
    time.sleep(0.05)  # keeps arrival order, so queue position = i
for t in ts:
    t.join()
for r in sorted(out, key=lambda r: r["i"]):
    print(json.dumps(r))
codes = {}
for r in out:
    codes[str(r["code"])] = codes.get(str(r["code"]), 0) + 1
print(json.dumps({"summary": {"arm": a.arm, "n": a.n, "codes": codes}}))
