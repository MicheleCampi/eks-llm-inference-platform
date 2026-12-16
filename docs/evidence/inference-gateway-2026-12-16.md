# Experiment evidence: Gateway API + InferencePool against the standalone router, on kind (2026-12-16)

Protocol and hypotheses: [`experiments/inference-gateway/README.md`](../../experiments/inference-gateway/README.md),
written before any run, with amendment 1 written after run 1 and before run 2.
Workflow: `.github/workflows/inference-gateway.yml`. Decision it informs:
[ADR 0005](../adr/0005-gateway-api-inference-pool.md). Cost: 0 (GitHub-hosted
runners, no cloud resources).

Three complete runs, each on its own runner:

| Run | Commit | Runner CPU | Note |
|---|---|---|---|
| [49732671548](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/49732671548) | 3fad47c | Intel Xeon 6975P-C, 4 CPUs, 15.3 GiB | protocol as pre-registered |
| [49738677429](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/49738677429) | 81cc649 | AMD EPYC 9V74, 4 CPUs, 15.6 GiB | + amendment 1 (D1 arm, data-plane digest); replication |
| [49745027643](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/49745027643) | 7716abc | Intel Xeon 6975P-C, 4 CPUs, 15.3 GiB | same code as run 2 (triggered by a docs push); second replication |

Both: kind v0.33.0, Kubernetes v1.37.0, Gateway API v1.7.0 (standard
channel), GAIE v1.6.2 CRDs, agentgateway v1.8.1, llm-d-router v1.1.0 (both
charts, same EPP by digest), llm-d-inference-sim v1.2.0. Before kind pulled
them, both agentgateway images were **cosign-verified at the pinned digests**,
signed by `https://github.com/agentgateway/agentgateway/.github/workflows/release.yml@refs/tags/v1.8.1`;
the same check with another signer identity was refused. What ran: controller
`ghcr.io/agentgateway/controller@sha256:3020537a...` (both runs), data plane
`ghcr.io/agentgateway/agentgateway:v1.8.1@sha256:d6298255...` (run 2; run 1
did not record it, fixed by amendment 1).

## Verdicts

Run 3 (second replication): every hypothesis **holds** (H1 15 installs 0-1 s;
H2 0.638 vs 0.651, diff 0.013, 2.04x; H3 0 of 2400, max/min 1.10; H4 +1.2 ms
p50, +2.4 ms p99; H5, H6 as in runs 1-2, FailClose 2-3 of 360-361 served in
the window; H7 200 + 200; D1 0 of 2400, hit rate 0.639, 0.639, 0.645).
Service 0.305, 0.313, 0.325; standalone 0.651, 0.645, 0.658; gateway 0.654,
0.622, 0.638. The tables below are runs 1 and 2.

| # | Hypothesis | Run 1 | Run 2 (replication) |
|---|---|---|---|
| H1 | wiring <= 60 s | **holds**: 12 installs, 0-1 s | **holds**: 15 installs, 0-1 s |
| H2 | hit rate gateway vs standalone within 0.08, and >= 2x Service | **refuted**: parity holds (0.628 vs 0.670, diff 0.042), but 1.96x the Service | **holds**: 0.642 vs 0.639 (diff 0.003), 2.09x |
| H3 | 0 failed of 2400 through the Gateway, spread <= 2x | **holds**: 0 failed, max/min 1.12 | **holds**: 0 failed, max/min 1.10 |
| H4 | Gateway hop <= 5 ms p50, <= 20 ms p99 over the Service | **holds**: +1.0 ms p50, +1.7 ms p99 | **holds**: +1.1 ms p50, +2.4 ms p99 |
| H5 | FailOpen: >= 99 % served while the EPP is down | **holds**: 1076/1076 | **holds**: 1078/1078 |
| H6 | FailClose: >= 99 % refused while down, first 200 <= 30 s after Ready | **holds**: 1074/1077 refused, first 200 after 0.1-0.2 s | **holds**: 1071/1077 refused, first 200 after 0.1 s |
| H7 | two InferencePools, every request to its pool | **holds**: 200 + 200, 0 failed | **holds**: 200 + 200, 0 failed |
| D1 | (amendment 1) gateway in FailClose: requests the EPP did not schedule | not run | **0 of 2400** |

## Routing parity (H2, H3, D1)

800 requests per run at concurrency 16, 16 groups of a 768-word shared
prefix, 4 simulated replicas of 4352 tokens of cache, caches emptied and a
fresh EPP before every run. Prefix hit rate from the simulators' own counters.

| Run | Arm | Requests ok | Prefix hit rate (3 repetitions) | TTFT p50 s |
|---|---|---|---|---|
| 1 | service | 2400/2400 | 0.322, 0.300, 0.321 | 0.169 |
| 1 | standalone | 2400/2400 | 0.690, 0.670, 0.650 | 0.036 |
| 1 | **gateway** | 2400/2400 | **0.628, 0.620, 0.668** | 0.048 |
| 2 | service | 2400/2400 | 0.320, 0.307, 0.292 | 0.169 |
| 2 | standalone | 2400/2400 | 0.639, 0.632, 0.658 | 0.049 |
| 2 | **gateway** | 2400/2400 | **0.642, 0.633, 0.661** | 0.043 |
| 2 | gateway, FailClose (D1) | 2400/2400 | 0.627, 0.654, 0.615 | 0.053 |

Reading:

- **The same EPP routes the same way behind the Gateway.** Over the two runs
  the gateway repetitions span 0.620-0.668 and the standalone ones
  0.632-0.690: the ranges overlap, and the order of the two arms' medians
  flips between runs (standalone ahead by 0.042 in run 1, gateway ahead by
  0.003 in run 2).
- **D1 rules out a silent bypass.** With the pool in FailClose, a request the
  EPP did not schedule fails instead of being served by the Gateway's own
  pick. 0 of 2400 failed: at concurrency 16 the EPP scheduled every request,
  so FailOpen was not hiding EPP misses and run 1's lower gateway median is
  variation between repetitions.
- **Why run 1 refuted H2 anyway.** The 2x threshold, taken from the
  2026-11-23 evidence, sits at the edge of what this workload gives even
  without the Gateway: the standalone arm itself reached 2.09x (run 1) and
  2.08x (run 2). A gateway median 0.042 lower is enough to fall to 1.96x.
  The threshold is not changed after the fact; the verdict stands, the
  replication is reported beside it, and the decision on the ADR is
  Michele's (README, amendment 1).
- Simulator only: the TTFT follows the hit rate by construction (200 us per
  uncached token), so it is not a separate result.

## The cost of the hop (H4)

300 requests of one token, one at a time, after 20 warm-up requests.

| Run | Arm | ms p50 | ms p90 | ms p99 |
|---|---|---|---|---|
| 1 | service | 6.77 | 6.86 | 7.21 |
| 1 | standalone (Envoy sidecar + EPP) | 7.86 | 8.10 | 8.83 |
| 1 | gateway (agentgateway + EPP) | 7.81 | 8.19 | 8.95 |
| 2 | service | 6.89 | 6.96 | 7.51 |
| 2 | standalone | 7.99 | 8.58 | 9.58 |
| 2 | gateway | 8.03 | 9.01 | 9.92 |

The router hop costs about **1.1 ms at p50** on one node, and the shared
Gateway costs the same as the sidecar. One node: no real network between
the Gateway, the EPP and the pods.

## EPP outage (H5, H6)

Open-loop probe, 5 requests/s for 180 s; at +30 s the EPP Deployment is
scaled to 0, 30 s after its pod is gone it is scaled back to 1. Window =
from the scale-down command to the EPP Ready again. 3 drills per row per run.

| Run | Drill | Window s | 200 in the window | First 200 after EPP Ready | Errors in the window |
|---|---|---|---|---|---|
| 1 | gateway, FailOpen | 71.7-71.9 | **358/358, 359/359, 359/359** | 0.1-0.2 s | none |
| 1 | gateway, FailClose | 71.8-71.9 | 1/359 in each | 0.1-0.2 s | 358 x `500 external processing failed` per drill |
| 1 | standalone (contrast) | 87.1-87.9 | 54/435, 53/439, 56/437 | 0.1-0.2 s | connection refused 102-103, client timeout (10 s) 279-283 |
| 2 | gateway, FailOpen | 71.7-71.9 | **359/359, 359/359, 360/360** | 0.1-0.2 s | none |
| 2 | gateway, FailClose | 71.7 | 2/359 in each | 0.1 s | 357 x `500 external processing failed` per drill |
| 2 | standalone (contrast) | 86.9-87.0 | 55/435 in each | 0.0-0.1 s | connection refused 101, client timeout 279 |

Findings, not pre-registered:

- **The EPP takes about 36 s to leave** after the scale-down (graceful
  shutdown; the chart sets `terminationGracePeriodSeconds: 130`), and it
  stops answering ext-proc at once: in FailClose the pool refuses traffic
  for the whole 72 s window, not only the 30 s with no EPP pod. The chart's
  EPP uses the `Recreate` strategy, so **with FailClose an EPP rollout is an
  outage of the pool** unless the EPP runs with high availability
  (several replicas, leader election). ADR 0005 records this.
- In FailClose the Gateway answers **500** `external processing failed`,
  not 503: alerting on 5xx of a pool must include 500.
- Standalone: the 53-56 requests served in the window are the ones sent
  before the EPP pod (and the Envoy in it) stopped; after that every
  request was refused or timed out until the pod came back. Separating the
  proxy (`router.proxy.mode=service`) would change that; it is not measured
  here.

## Two pools behind one Gateway (H7)

Pool B: 2 more simulator replicas serving `sim-b`, its own EPP and
InferencePool, an HTTPRoute matching `X-Gateway-Base-Model-Name: sim-b` on
the same Gateway. 400 requests alternating A (no header) and B (header).
Both runs: **pool A pods served exactly 200, pool B pods exactly 200, 0
failed** (each pod's own `vllm:request_success_total` before and after);
run 2 latency p50 8.1 ms, p99 14.9 ms. The header is set by the client
here; in production the Body-Based Router sets it from the body.

## Limits

As declared in the README: simulator only (no vLLM, so the vLLM keep-alive
race is not re-checked for agentgateway); one node; one EPP replica; no
NetworkPolicy; the header for H7 set by the client.
