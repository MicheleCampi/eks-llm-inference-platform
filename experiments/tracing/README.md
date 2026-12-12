# Tracing across the inference path (kind, CPU, zero cloud cost)

ROADMAP T, D-0215 (platform-notes). Written before the first run; results
go to `docs/evidence/tracing-<date>.md`, changes to this protocol as dated
amendments at the end.

## Question

When one request is slow, can the platform say where its time went, across
every hop, without reading four logs? The metrics we have (SLO dashboards,
burn-rate alerts, the soak) say *that* TTFT is high; a trace says *why* for
one request.

## Set-up

The prefix-routing set-up (`../prefix-routing`, same pins): kind 1.36.4, one
node, llm-d-router v1.1.0 (Envoy distroless-v1.40.2 in front of the EPP,
standalone chart), 2 replicas of vLLM CPU v0.34.0 serving
Qwen2.5-0.5B-Instruct on 2 cores each. Added:

- **Jaeger v2.23.0** (`manifests/jaeger.yaml`), OTLP gRPC in, query API out,
  in memory.
- **Envoy and EPP tracing** from the chart's own values (`values/tracing.yaml`):
  Envoy's OpenTelemetry tracer, which also passes the context to the EPP on
  the ext_proc stream and to vLLM in the request (`traceparent`).
- **vLLM tracing**: `--otlp-traces-endpoint jaeger:4317`; vLLM writes one span
  per request with its own breakdown (`gen_ai.latency.time_in_queue`,
  `time_in_model_prefill`, `time_in_model_decode`, `time_to_first_token`).
- **The client** (`client.py`, a pod) chooses each request's trace id and
  sampling flag (W3C `traceparent`), measures TTFT on the stream, then reads
  each trace back from Jaeger by id: client numbers and trace join exactly.

Load: prompts of 200 random words (unique, no shared prefix), 32 output
tokens, `ignore_eos`. Phases: **low** 30 requests one at a time; **burst** 96
requests 16 at a time (above the capacity of 2 CPU replicas, D-0185);
**ab** 3 blocks of 24 sampled and 24 unsampled requests 4 at a time, order
alternated per block. 4 unmeasured warm-up requests first.

## Hypotheses

- **H1 propagation.** At least 95 % of the sampled requests answered 200 have
  one trace with spans from `envoy-proxy`, `llm-d-router/epp` and `vllm`, the
  vLLM span a child of Envoy's.
- **H2 the breakdown is consistent.** For at least 95 % of those, queue +
  prefill <= vLLM's TTFT (+10 ms) and vLLM's TTFT <= the client's TTFT
  (+5 ms): the engine's numbers sit inside what the client measured, so the
  rest (client TTFT minus vLLM TTFT) is the path outside the engine.
- **H3 diagnosis.** In the burst, for at least 80 % of the slowest 10 % by
  client TTFT, the largest part is time in vLLM's queue; at low load the
  queue is under 10 % of TTFT (median). The report also prints the largest
  part however H3 ends, and the breakdown of the three slowest requests.
- **H4 cost.** Tracing every request changes TTFT p50 by at most 10 %
  (sampled / unsampled, in each of the 3 blocks).
- **H5 sampling holds.** No unsampled request leaves a trace: the client's
  (the edge's) decision is followed by Envoy, the EPP and vLLM.

## Limits, said before

CPU and a 0.5B model: the numbers are about the method, not GPU serving.
One node, one run per workflow dispatch; H4 on CPU runners is noisy (D-0181:
calibration noise 0.375-1.0 on the same CPU), so a refuted H4 at this
threshold says "not shown", not "costly". Jaeger in memory stands in for a
collector and a durable store. vLLM runs on runners with AVX-512 only (see
the workflow's runner check).

## Run

`.github/workflows/tracing.yml` (pull requests on this directory and on
demand), or locally: `bash run.sh up && bash run.sh backend && bash run.sh
router && bash run.sh measure && bash run.sh report`.

## Amendments

**1 (2026-12-12, after run 1, job 150695752585; report only, no hypothesis
changed).** The EPP's root span (`request`) lasts as long as Envoy's ext_proc
stream, that is the whole request (run 1: 1.87 s at low load, the same as
Envoy's span), so "EPP p50" in run 1's table was the request's duration, not
the router's cost. The table now shows the EPP's routing decision
(`request_orchestration`) and its tokenization (`tokenize`); the client keeps
every EPP operation's duration. Run 2 repeats the protocol unchanged
otherwise.
