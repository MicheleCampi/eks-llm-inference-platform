"""Table and verdicts for H1-H4 (README.md) from results/*.jsonl and logs."""
import json, pathlib, re, sys

d = pathlib.Path(sys.argv[1])


def rows(arm):
    f = d / f"{arm}.jsonl"
    if not f.exists():
        return None
    return [json.loads(l) for l in f.read_text().splitlines() if l.startswith("{") and '"summary"' not in l]


def count(arm, kind, pat):
    f = d / f"{arm}.{kind}.log"
    return len(re.findall(pat, f.read_text())) if f.exists() else None


def table(arm, rs):
    print(f"\n### {arm}\n\n| i | code | seconds | body |\n|---|---|---|---|")
    for r in rs:
        print(f"| {r['i']} | {r['code']} | {r['seconds']:.2f} | {r['body'][:70].replace('|', '/')} |")
    print(f"\nEPP 'Failed to process request': {count(arm, 'epp', 'Failed to process request')}; "
          f"gateway 'upstream call timeout': {count(arm, 'gateway', 'upstream call timeout')}")


verdicts = []
A = rows("ttl30")
if A:
    table("ttl30", A)
    late = [r for r in A if r["code"] != 200]
    ok = (len(late) >= 3 and all(r["code"] == 500 and "external processing failed" in r["body"]
                                 and abs(r["seconds"] - 10.0) <= 0.5 for r in late)
          and not any(r["code"] == 429 for r in A) and count("ttl30", "epp", "Failed to process request") == 0)
    verdicts.append(("H1", "TTL 30 s, no policy: every queued-past-10 s request is 500 'external processing failed' "
                     "at 10.0 +- 0.5 s, 0 x 429, EPP logs 0 refusals", ok))
B = rows("ttl30-policy")
if B:
    table("ttl30-policy", B)
    ok = (not any(r["code"] == 500 for r in B) and sum(r["code"] == 200 for r in B) >= 4
          and all(r["code"] == 200 or (r["code"] == 429 and abs(r["seconds"] - 30.0) <= 1.0) for r in B))
    verdicts.append(("H2", "TTL 30 s + policy: 0 x 500, >= 4 x 200, the rest 429 at 30 +- 1 s", ok))
C = rows("ttl5")
if C:
    table("ttl5", C)
    late = [r for r in C if r["code"] != 200]
    ok = (len(late) >= 3 and not any(r["code"] == 500 for r in C)
          and all(r["code"] == 429 and abs(r["seconds"] - 5.0) <= 0.5 for r in late))
    verdicts.append(("H3", "TTL 5 s, no policy: queued-past-5 s requests are 429 at 5 +- 0.5 s, 0 x 500", ok))
D = rows("failopen-policy")
if D:
    table("failopen-policy", D)
    verdicts.append(("H4", "policy on, EPP at 0 replicas: 4/4 x 200 (FailOpen kept)",
                     len(D) == 4 and all(r["code"] == 200 for r in D)))
print("\n| H | hypothesis | verdict |\n|---|---|---|")
for h, txt, ok in verdicts:
    print(f"| {h} | {txt} | {'**holds**' if ok else '**refuted**'} |")
