# The six failure scenarios on kind with OTel: runs 1 and 2 (2026-12-17/18)

Protocol and hypotheses: [experiments/failure-scenarios/README.md](../../experiments/failure-scenarios/README.md),
written before any run (ROADMAP R3, platform-notes D-0220). Decision it informs:
[ADR 0007](../adr/0007-declared-failure-behaviour.md) (proposed). Zero cloud cost:
GitHub-hosted runners. A hypothesis holds if it holds in every job where it ran;
for S2 the run of record is run 2 (amendment 1).

## Runs

| Run | Head | What |
|---|---|---|
| [50144587893](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/50144587893), [50155108154](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/50155108154) | ce5a88e, 534ffd3 | smoke (mechanics): the whole chain ran first time; smoke 1 had no H1b window (burst too short for the 240 s skip) and no bodies for the 500s, both fixed before the measurement |
| [50165724622](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/50165724622) | 24995de | **run 1**: jobs 1 and 2 on AMD EPYC 9V74 (4 CPUs), S5 bridge job |
| [50182888892](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/50182888892) | a514f1b | **run 2**, amendment 1 (S2 at 12 x C1; H4c and S2 diagnostics): job 1 Intel Xeon 6975P-C, job 2 Intel Xeon Platinum 8573C, S5 bridge job |

C1 = 0.75 req/s per replica in all four jobs (R2's rule; 1.0 req/s fails 99 %).
Requests in flight at C1: 0.75 to 1.12.

## Verdicts

| # | Hypothesis | Run 1 job 1 / job 2 | Run 2 job 1 / job 2 | Verdict |
|---|---|---|---|---|
| H0a | traces carry the gateway's and the EPP's spans (>= 95 % of sampled 200s) | 20/20, 20/20 | 20/20, 20/20 | **holds** |
| H0b | unsampled requests leave no trace | 0/26, 0/26 | 0/26, 0/26 | **holds** |
| H1a | >= 3 Ready within 180 s of a 3 x C1 step | 119 s, 119 s | 119 s, 119 s | **holds** |
| H1b | >= 95 % good from step + 240 s | 1.000, 0.989 | 1.000, 0.991 | **holds** |
| H1c | overload is latency, not errors (0 non-200) | 0, 0 | 0, 0 | **holds** |
| H2a | every non-200 a batch 429; guardrail sheds >= 10 % of batch | refuted (6 x C1) | **refuted**: default arm 768 / 774 batch 429, nothing else; guardrail arm 1336 / 1336 answered **500 "external processing failed"**, 0 429 | **refuted** |
| H2b | guardrail: interactive >= 90 % good | 1.000, 0.998 (pool not exhausted) | **0.441, 0.430** | **refuted** (run of record) |
| H2c | guardrail - default >= 0.10 (interactive good) | 0.011, 0.009 (pool not exhausted) | **0.396, 0.390** | **holds** (run of record) |
| H3a | Xid alert firing <= 30 s | 4-6 s | 5-7 s | **holds** |
| H3b | N+1: 0 failures from fault + 5 s, >= 95 % good to + 60 s | 0 failed, 24/24 | 0 failed, 24/24 | **holds** |
| H3c | no spare: first good answer <= 180 s | 94 s, 93 s | 94 s, 93 s | **holds** |
| H3d | no spare: >= 95 % of failures within 5 s | 35/35, 34/34 | 35/35, 34/34 | **holds** |
| H4a | telemetry down: 0 non-200, good not lower | 0, 1.000 vs 1.000 | 0, 1.000 vs 1.000 | **holds** |
| H4b | telemetry down: TTFT p50 within 10 % / 20 ms | 49 vs 48 ms, 50 vs 49 | 49 vs 47, 50 vs 49 | **holds** |
| H4c | >= 95 % traced from backend Ready + 60 s | **240/275, 251/283** | 284/284, 275/276 | **refuted** (2 of 4 jobs) |
| H5a | tampered revision never serves (bridge H3) | holds, 0/77 failed | holds, 0/60 failed | **holds** |
| H5b | rollback under traffic <= 600 s (bridge H4) | 218 s, 0/118 failed | 493 s, 0/156 failed | **holds** |
| H6a | teardown starts <= 10 s after the deadline | 0.4 s, 0.3 s | 0.4 s, 0.2 s | **holds** |
| H6b | inventory empty <= 180 s after the deadline | 3.0 s, 2.2 s | 1.0 s, 3.3 s | **holds** |
| H6c | a second watchdog is a clean no-op <= 60 s | 0.1 s, 0.1 s | 0.1 s, 0.1 s | **holds** |

17 of 20 hold, 3 refuted (H2a, H2b, H4c).

## What the numbers say

**S1 burst.** The loop at ADR 0006's target reached 3 Ready replicas 119 s
after the step (90 s of that is the cold start) and 4 at the top; from
step + 240 s 98.9-100 % of 800 requests were good, and no request got anything
but a 200. The price, reported and not judged: in the first 240 s of the step
51-52 % of 547 requests were good. That is the cold start R2 measured, now
through a step instead of a trace.

**S2 capacity exhausted.** Run 1 at 6 x C1 did not exhaust the pool: the
`default` arm was 99 % good. C1 (one replica alone, 99 % good) understates
what four replicas behind the EPP serve together. Amendment 1 doubled the
offer to 12 x C1 (9 req/s on 4 replicas). Then:

- `default` (the chart at v1.1.0, legacy admission): **768 and 774 batch
  requests refused with 429 within milliseconds**, header
  `x-llm-d-request-dropped-reason`, EPP log "ResourceExhausted - system
  saturated", every other answer a 200; but what was admitted queued in the
  model servers: interactive 4.0-4.5 % good, batch 3.3-3.7 %.
- `guardrail` (flow control, 2 in flight per replica, batch held at 0.5,
  10 s batch TTL): interactive **43-44 % good, ten times the default arm**
  (H2c holds), but far from 90 % (H2b refuted); batch 0.2 % good, and **every
  refused batch request (1336 in each job) reached the client as HTTP 500
  "external processing failed" after 10.00 s**, never as 429 (H2a refuted).
  The EPP logged its own refusal for 0-1 of them ("request timed out in
  queue", ResourceExhausted). The same EPP's immediate 429 (default arm) and
  immediate 503 (S3, no endpoints) pass through agentgateway unchanged.
  **Finding F1, cause not isolated:** a request held in the EPP's flow-control
  queue and then refused is answered by agentgateway v1.8.1 as an ext_proc
  failure (500), not with the EPP's 429. The TTL (10 s) and the time to the
  500 coincide; a run with another TTL separates "the EPP's TTL path" from a
  10 s limit on the gateway's side. Until then the declared backpressure
  through this Gateway is the immediate 429 of the default admission, not the
  flow-control queue.

**S3 GPU lost.** The Xid alert fired 4-7 s after the injection in all eight
arms. With a spare replica nothing failed after the eviction and every
request in the next minute was good; without one the pool had no endpoint
for 92-93 s (the cold start), and the 34-35 requests in that gap were refused
at once (HTTP 503, `rejected-no-endpoints`, in about 3 ms) rather than left
hanging; the first good answer came 93-94 s after the fault. Not exercised:
the requests in flight on the victim (0-2 at the fault in every arm, none
failed): with the simulator's short requests the eviction never caught a
long one; on a GPU an Xid also fails what is in flight (README, limits).

**S4 observability down.** Prometheus and the trace backend gone for 180 s:
693 of 693 requests good in every job, TTFT p50 49-50 ms during against 47-49
before. Telemetry is not on the request path. Traces: 0-3 of the 122-124
requests sent during the outage have one afterwards (the exporters drop, they
do not buffer for 3 minutes). After the backend came back, run 2's
diagnostics show where H4c failed: every request without a full trace had
the gateway's spans and lacked the EPP's, and they were spread over the first
60 s after the backend was Ready (43 of 318 in one job, 2 of 330 in the
other); in run 1 the gap lasted past 60 s in both jobs (35 and 32 requests).
**The EPP's exporter reconnects late** (seconds to over a minute; gRPC
reconnect backoff is the likely mechanism, not proven here); the gateway's
reconnects at once.

**S5 rollback.** The bridge's own e2e at v0.4.0, in this workflow: a tampered
revision never served (init container refused the signature, the previous
revision kept serving, 0 failed of 77 and 60), and the rollback ended with 0
failed of 118 and 156 requests in 218 s and 493 s (bridge runs before: 212-488 s).

**S6 deadline.** The watchdog, detached from the job's step that started
it, began the teardown 0.2-0.4 s after the deadline; nothing was left 1.0-3.3 s
after it; a second watchdog for the same deadline ended clean in 0.1 s.

## Not shown, said

- Simulated model servers on CPU: the numbers are about the platform's
  behaviour, not GPU serving (README, limits). R4 re-runs S1, S3, S4, S6 on
  one L4 with these thresholds.
- S2's admitted interactive traffic is still mostly out of SLO in both arms
  at 12 x C1: neither configuration keeps interactive inside the SLO at 2.25
  requests per second per replica. Guardrail parameters (2 in flight, batch at
  0.5) were not tuned; tuning is not this step.
- The S2 `default` arm's 429s and the guardrail's 500s are judged by the
  client's codes; the EPP's error lines are from its log (first lines and a
  count), the artifacts were not readable from the analysis sandbox.
