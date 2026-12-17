# The six failure scenarios, dry run on kind, with OTel (ROADMAP R3)

Reference architecture 2027, step R3 (platform-notes
`obiettivo/2026-12-13-reference-architecture-2027.md`, D-0220, order D-0222).
Written before the first run; results go to
`docs/evidence/failure-scenarios-<date>.md`, changes to this protocol as dated
amendments at the end. Zero cloud cost: GitHub-hosted runners.

## Question

The platform says what it does when something breaks: a burst, more load
than the pool can ever serve, a GPU lost, its own monitoring gone, a bad
model promoted, a session left running. Each of those is a claim. Before a
paid live on one or two L4s (R4, R5) runs them on real GPUs, do they hold
on the stack that R4 will run (Gateway API + InferencePool + EPP, the SLO
loop of ADR 0006, traces from the gateway and the EPP), with the thresholds
written now, so that R4 and R5 have a runbook and not a hope?

## Set-up

R2's bench, unchanged (`../slo-autoscaling`, ADR 0005 and 0006): kind with
Kubernetes 1.37, agentgateway v1.8.1 implementing the Gateway, llm-d-router
v1.1.0 gateway chart (EPP + InferencePool `pool-a`, FailOpen), the model
servers simulated by llm-d-inference-sim v1.2.0 with R2's fixed capacity (4
sequences in a batch, prefill and decode times growing with the batch) and a
**90 s cold start** (an init container, from the 101 s apply-to-Ready of
A-033 on one L4), Prometheus v3.15.0 (5 s scrapes), KEDA 2.21.0, the fake
dcgm-exporter (`fake_dcgm.py`: one fake L4 per model pod, Xid injectable).
C1, the capacity of one replica at the SLO (TTFT <= 1 s, TPOT <= 150 ms), is
calibrated in each job by R2's rule (`../slo-autoscaling/run.sh calibrate`).

Added for R3 (`run.sh up`):

- **OTel.** A trace backend in the cluster (Jaeger v2.23.0, the pin of
  ROADMAP T, OTLP gRPC in, query API out, in memory). The gateway traces
  through an `AgentgatewayPolicy` (`manifests/gateway-tracing.yaml`), the EPP
  through the chart's tracing values (`values/tracing.yaml`). Both follow
  the client's sampling decision (W3C `traceparent`), as ROADMAP T showed for
  Envoy, EPP and vLLM. The load client chooses every request's trace id, so a
  client row and its trace join exactly. The simulator writes no spans: the
  model-server hop of a trace (vLLM's own span) is ROADMAP T's result
  (D-0215, H1 198/198), not this one's.
- **Two traffic classes** (S2): InferenceObjective `interactive` (priority
  10) and `batch` (priority -10) on `pool-a`, CRD from llm-d-router v1.1.0
  pinned by SHA-256.
- **An Xid alert** (S3): Prometheus rule `GPUXidError`, any Xid on a GPU,
  evaluated every 5 s, no `for`.

The load (`load.py`, a pod, through the Gateway): Poisson arrivals at
multiples of C1, phase after phase; prompt and output lengths drawn from
R2's calibration set (Azure LLM inference trace, conversation, 2023); each
row records its wall-clock send time, so windows are cut around the events
`run.sh` writes. A request is **good** if 200, a first chunk came, TTFT <=
1 s and TPOT <= 150 ms (R2's rule).

## Scenarios and hypotheses

Every scenario runs in each of two jobs of the same workflow run (two
runners). **A hypothesis holds if it holds in both jobs.** Each threshold
is a pass line for R4 and R5, written before any number of this bench was
seen; where an earlier result informs one, it is named.

### S0 OTel through the Gateway (2 replicas, 0.5 x C1, 120 s, half the requests sampled)

| # | Hypothesis | Holds if |
|---|---|---|
| H0a | propagation | at least 95 % of the sampled requests answered 200 have one trace with a span of the gateway (service name with `gateway`) and a span of the EPP (service name with `epp`) |
| H0b | the edge decides | no request sent unsampled (`-00`) leaves a trace |

### S1 Burst (the loop of ADR 0006, 1-4 replicas, target 2.0 in flight per replica)

One replica; 0.5 x C1 for 120 s, then **3 x C1 for 600 s** (R2's peak: the
busiest minute of the trace window), then 0.5 x C1 for 180 s.

| # | Hypothesis | Holds if |
|---|---|---|
| H1a | scale-out in time | at least 3 Ready replicas within 180 s of the step (90 s cold start + KEDA's poll and window) |
| H1b | SLO back with the capacity | at least 95 % good among the requests sent from step + 240 s to the end of the step |
| H1c | overload is latency, not errors | 0 non-200 responses in the scenario |

The SLO budget burnt in the first 240 s of the step (before the new
replicas can help) is reported, not judged: it is the price of a cold start
that R2 already measured (H2, H3 of ADR 0006).

### S2 Capacity exhausted (4 replicas, the loop's maximum, offered 6 x C1 for 300 s)

1.5 times what the pool can serve, half `interactive`, half `batch`. Two
arms, in this order:

- `default`: the chart's EPP configuration at v1.1.0 (legacy admission:
  a request with priority < 0 is dropped when the utilization detector says
  the pool is saturated, queue depth 5 or KV cache 80 % per replica);
- `guardrail`: flow control (`values/guardrail.yaml`, the configuration of
  experiments/finops-guardrail run 3 on this path): saturation = requests
  in flight over 2 per replica (ADR 0006's target), batch held back at 0.5
  saturation, interactive at 1.0, a queued batch request shed with 429 after
  10 s, interactive never shed.

| # | Hypothesis | Holds if |
|---|---|---|
| H2a | declared backpressure | in both arms every non-200 response is a 429 to a batch request: 0 interactive non-200, 0 5xx, 0 connection errors, 0 client timeouts; and in `guardrail` at least 10 % of the batch requests are shed with 429 (the path is exercised) |
| H2b | interactive protected | in `guardrail` at least 90 % of the interactive requests are good |
| H2c | the policy is worth it | interactive good fraction, `guardrail` minus `default`, at least 0.10 |

Earlier on vLLM CPU behind the standalone router (finops-guardrail, run 3,
D-0170 line): the 429 path held in every rep, premium protection did not.

### S3 GPU lost (fixed pools, KEDA off, 0.5 x C1 for 120 + 300 s)

At 120 s Xid 79 is injected on one replica's fake GPU; the alert is
awaited (at most 60 s); then that replica is evicted with no grace (on a
real L4 the remediator's NoExecute rule evicts it, A-033 session 3: about
6 s after the Xid; here the eviction waits at least those 6 s); the Deployment
creates a replacement, which cold-starts. Two arms:

- `n2`: 2 replicas, one spare (N+1: one replica alone carries 0.5 x C1);
- `n1`: 1 replica, no spare.

| # | Hypothesis | Holds if |
|---|---|---|
| H3a | the fault pages | `GPUXidError` firing for the victim within 30 s of the injection (both arms) |
| H3b | N+1 hides the fault | `n2`: no request sent from fault + 5 s fails, and at least 95 % good among the requests sent from fault + 5 s to fault + 60 s |
| H3c | without a spare, an outage of one cold start | `n1`: the first good answer to a request sent after the fault comes within 180 s of it (the plan's line without N+1, R4 runbook) |
| H3d | failing fast | `n1`: at least 95 % of the requests that fail after the fault fail within 5 s (an error the client can act on, not a hang) |

The requests in flight on the victim at the fault are reported (the
replica's own gauges just before the eviction) with how many of them
failed.

### S4 Observability down (2 replicas fixed, KEDA off, 1.0 x C1 for 900 s, every request traced)

At 300 s Prometheus and the trace backend go to 0 replicas together for
180 s, then come back. KEDA is off so that only telemetry changes (what KEDA
does when Prometheus is gone is ADR 0006 H6: fallback to 4 replicas, held).

| # | Hypothesis | Holds if |
|---|---|---|
| H4a | serving does not depend on telemetry | 0 non-200 in the scenario, and the good fraction of the requests sent while both are gone is at least that of the 240 s before the outage minus 0.02 |
| H4b | no latency cost | TTFT p50 while both are gone within 10 % (or 20 ms, the larger) of the 240 s before |
| H4c | traces come back | at least 95 % of the requests sent from 60 s after the backend is Ready again to the end have a trace with the gateway's and the EPP's spans |

Reported, not judged: how many requests sent during the outage still have a
trace afterwards (the exporters buffering and retrying) and the gap in
Prometheus's own series.

### S5 Bad model promoted, rolled back (model-promotion-bridge e2e at v0.4.0)

The bridge's own end-to-end on kind (real MLflow, the signed operator chart,
vLLM on CPU, signed weights), at its release tag v0.4.0 (commit
`0341ebcb`), as a separate job of this workflow. Its hypotheses H1-H7 are
the bridge's, written before its first run (bridge `hack/e2e/run.sh`). R3
reads two of them and one time:

| # | Hypothesis | Holds if |
|---|---|---|
| H5a | a tampered revision never serves | the bridge's H3 holds (the new pod stops in its init container, the previous revision keeps serving, 0 failed requests, `RolloutStuck`) |
| H5b | rollback under traffic | the bridge's H4 holds (alias back to v1: the rollout ends on A, 0 failed requests) within 600 s of the alias change (bridge runs so far: 212 to 488 s) |

### S6 Deadline with teardown (the end of every job)

Under load, `deadline.sh start` detaches a watchdog (its own session, no
terminal) with the deadline now + 90 s, then the script that started it ends
(the person who started the session is gone). At the deadline the watchdog
deletes the cluster and lists what is left until nothing is. Then a second
watchdog for the same past deadline. On a live (R4) the same script runs on
optim-dev with the runbook's targeted destroy and the gcloud lists.

| # | Hypothesis | Holds if |
|---|---|---|
| H6a | on time, no human | the teardown starts within 10 s of the deadline |
| H6b | clean | the inventory is empty (no kind cluster, no kind node container) within 180 s of the deadline |
| H6c | idempotent | the second watchdog ends clean within 60 s with nothing to delete |

## Limits, said before

- **Simulated model servers on CPU.** The capacity, the cold start and the
  GPU are models fixed in R2 (README there); the numbers are about the
  platform's behaviour (routing, admission, scaling, telemetry, teardown),
  not about GPU serving. R4 and R5 re-measure on L4s with the same
  thresholds.
- **The GPU fault is an eviction.** A real Xid 79 also fails the requests in
  flight between the fault and the eviction (about 6 s on an L4, A-033); here
  the victim serves until it is evicted. The fault path (Xid read, NoExecute
  rule, eviction, no human) was proven on a real L4 in A-033 (D-0221).
- **One trace backend in memory**, no collector in front: on a live the
  gateway and the EPP export to a collector that forwards out of the cluster.
  The wire (OTLP) is the same.
- **The watchdog runs on the runner**, which outlives the cluster; on a live
  it must run on a host that outlives the session (optim-dev), not in the
  cluster it deletes.

## Run

`.github/workflows/failure-scenarios.yml`: a smoke job on every push to a
pull request that touches this directory (shortened lengths, mechanics only,
no verdicts), the measurement (two jobs plus the bridge job) when the pull
request is labelled `measure` and on demand. Locally (Linux with cgroup v2,
docker, kind, kubectl, helm, python3): `bash run.sh up && bash run.sh
calibrate && bash run.sh s0 && bash run.sh s1 && bash run.sh s3 n2 && bash
run.sh s3 n1 && bash run.sh s4 && bash run.sh s2 default && bash run.sh s2
guardrail && bash run.sh report && bash run.sh s6 && bash run.sh s6check`.

## Amendments

**1 (2026-12-17, after run 1, run 50165724622 at 24995de; both jobs on AMD
EPYC 9V74, C1 = 0.75 req/s in both).** Run 1 stays in the evidence with its
verdicts. Two things in it are not answers to the questions asked:

- **S2 did not exhaust the pool.** In the `default` arm, 6 x C1 (4.5 req/s on
  4 replicas) was served 99 % good in both jobs: C1, the highest rate at which
  *one replica alone* is at least 99 % good, understates what four replicas
  behind the EPP absorb together. So H2c compared two arms of which neither
  was overloaded, and the guardrail's batch refusals (37 % of batch, every
  one a 500 "external processing failed" after exactly the 10 s TTL, H2a
  refuted) refused traffic the pool could have served. Change: the offered
  load of S2 is **12 x C1** (`S2_X`), twice the per-replica rate that run 1
  served at 99 %. Arms, classes, configuration, hypotheses and thresholds
  unchanged.
- **H4c was refuted with no way to say why** (240/275 and 251/283 traces
  after the backend was back; 0 of the requests sent during the outage).
  Change, report only: for the requests sent after the backend is Ready
  without a full trace, the report prints when they were sent (10 s bins
  after Ready) and which services did write spans. S2 also keeps the EPP's
  whole log and prints its own error lines for refused requests, to tell the
  EPP's answer from the gateway's mapping of it.

S0, S1, S3, S4, S6 run again unchanged. Run 2 is the measurement of record
for S2; for the other scenarios a hypothesis holds if it holds in the jobs of
both runs.
