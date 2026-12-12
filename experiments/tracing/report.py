#!/usr/bin/env python3
"""Hypotheses H1-H5 of README.md from the client's JSON lines."""
import json
import sys


def med(xs):
    xs = sorted(x for x in xs if x is not None)
    return xs[len(xs) // 2] if xs else None


def p50(rs):
    return med([r["ttft_s"] for r in rs])


def fmt(x, unit="s", k=1):
    return "n/a" if x is None else f"{x * k:.3f} {unit}"


def main(path):
    reqs = [json.loads(l)["req"] for l in open(path) if l.startswith('{"req"')]
    ok = [r for r in reqs if r["code"] == 200 and r["error"] is None and r["ttft_s"] is not None]
    samp = [r for r in ok if r["sampled"]]
    out, verdict = [], {}
    out.append(f"requests {len(reqs)}, ok {len(ok)}, sampled ok {len(samp)}\n")

    need = {"envoy-proxy", "llm-d-router/epp", "vllm"}
    full = [r for r in samp if r.get("trace") and need <= set(r["trace"]["services"])
            and r["trace"].get("vllm_parent_service") == "envoy-proxy"]
    verdict["H1"] = len(full) >= 0.95 * len(samp) and samp
    out.append(f"H1 one trace per request across Envoy, EPP and vLLM, vLLM child of Envoy: "
               f"{len(full)}/{len(samp)} -> {'holds' if verdict['H1'] else 'refuted'}")
    if samp and samp[0].get("trace"):
        out.append(f"   services seen: {sorted({s for r in samp if r.get('trace') for s in r['trace']['services']})}; "
                   f"EPP operations: {sorted({o for r in samp if r.get('trace') for o in r['trace'].get('epp_ops', [])})}")

    def consistent(r):
        t = r["trace"]
        if t.get("time_to_first_token") is None:
            return False
        inside = t["time_to_first_token"]
        return inside <= r["ttft_s"] + 0.005 and t["time_in_queue"] + t["time_in_model_prefill"] <= inside + 0.010
    cons = [r for r in full if consistent(r)]
    verdict["H2"] = len(cons) >= 0.95 * len(full) and full
    out.append(f"H2 the engine's breakdown sits inside the client's TTFT (queue + prefill <= vLLM TTFT <= client TTFT): "
               f"{len(cons)}/{len(full)} -> {'holds' if verdict['H2'] else 'refuted'}")

    def parts(r):
        t = r["trace"]
        return {"queue": t["time_in_queue"], "prefill": t["time_in_model_prefill"],
                "outside vLLM engine": r["ttft_s"] - t["time_to_first_token"],
                "vLLM before queue": t["time_to_first_token"] - t["time_in_queue"] - t["time_in_model_prefill"]}
    out.append("\n| phase | n | client TTFT p50 | queue p50 | prefill p50 | outside engine p50 | EPP routing decision p50 | EPP tokenize p50 |")
    out.append("|---|---|---|---|---|---|---|---|")
    for ph in ("low", "burst"):
        rs = [r for r in cons if r["phase"] == ph]
        if not rs:
            continue
        ps = [parts(r) for r in rs]
        out.append(f"| {ph} | {len(rs)} | {fmt(p50(rs))} | {fmt(med([p['queue'] for p in ps]))} | "
                   f"{fmt(med([p['prefill'] for p in ps]))} | {fmt(med([p['outside vLLM engine'] for p in ps]), 'ms', 1000)} | "
                   f"{fmt(med([r['trace'].get('epp_op_ms', {}).get('request_orchestration') for r in rs]), 'ms', 1)} | "
                   f"{fmt(med([r['trace'].get('epp_op_ms', {}).get('tokenize') for r in rs]), 'ms', 1)} |")
    burst = sorted([r for r in cons if r["phase"] == "burst"], key=lambda r: -r["ttft_s"])
    top = burst[: max(1, len(burst) // 10)]
    qdom = [r for r in top if max(parts(r), key=parts(r).get) == "queue"]
    low = [r for r in cons if r["phase"] == "low"]
    lowq = med([parts(r)["queue"] / r["ttft_s"] for r in low]) if low else None
    verdict["H3"] = bool(top) and len(qdom) >= 0.8 * len(top) and lowq is not None and lowq < 0.10
    out.append(f"\nH3 the slowest 10 % in the burst are explained by queueing ({len(qdom)}/{len(top)} with queue the largest part), "
               f"and there is no queue at low load (queue / TTFT p50 {fmt(lowq, '', 1)}) -> {'holds' if verdict['H3'] else 'refuted'}")
    from collections import Counter
    out.append("   largest part among the slowest 10 %: " + ", ".join(f"{k} {v}" for k, v in Counter(max(parts(r), key=parts(r).get) for r in top).most_common()))
    for r in top[:3]:
        p = parts(r)
        out.append(f"   slow request {r['trace_id']}: client TTFT {r['ttft_s']:.2f} s = " +
                   ", ".join(f"{k} {v:.2f} s" for k, v in p.items()))

    ratios = []
    for b in ("ab-1", "ab-2", "ab-3"):
        s = [r for r in ok if r["block"] == b and r["sampled"]]
        u = [r for r in ok if r["block"] == b and not r["sampled"]]
        if s and u:
            ratios.append((b, p50(s) / p50(u), p50(s), p50(u)))
    verdict["H4"] = len(ratios) == 3 and all(0.9 <= x[1] <= 1.1 for x in ratios)
    out.append("\nH4 tracing every request costs at most 10 % of TTFT p50 (sampled / unsampled, per block): " +
               "; ".join(f"{b} {x:.3f} ({s:.3f} / {u:.3f} s)" for b, x, s, u in ratios) +
               f" -> {'holds' if verdict['H4'] else 'refuted'}")

    uns = [r for r in ok if not r["sampled"]]
    leaked = [r for r in uns if r.get("trace_present")]
    verdict["H5"] = bool(uns) and not leaked
    out.append(f"H5 an unsampled request leaves no trace (the edge's decision holds downstream): "
               f"{len(leaked)}/{len(uns)} traced -> {'holds' if verdict['H5'] else 'refuted'}")
    print("\n".join(out))


if __name__ == "__main__":
    main(sys.argv[1])
