# Gateway API + InferencePool in front of the endpoint picker, on kind

Written 2026-12-16, before any run (ROADMAP R1, platform-notes D-0220 and
D-0222). Results go to `docs/evidence/inference-gateway-<date>.md`; this
file is not edited to fit them. The decision it informs:
[ADR 0005](../../docs/adr/0005-gateway-api-inference-pool.md).

## Question

The platform routes with llm-d-router's **standalone** chart: the endpoint
picker (EPP) with an Envoy sidecar in the same pod, pods chosen by label, no
Gateway and no InferencePool. The standard shape in llm-d, GKE Inference
Gateway and the Gateway API Inference Extension (GAIE) is a **Gateway**
(Gateway API) with an **HTTPRoute** to an **InferencePool**, whose
`endpointPickerRef` names the same EPP. Moving to it:

1. does it route as well (same EPP, same load: same prefix hit rate)?
2. what does the extra hop through a shared Gateway cost?
3. what happens to traffic when the EPP is down (`failureMode`)?
4. does one Gateway route to two model pools correctly?

## Set-up

All pinned in `versions.env`, read 2026-12-16 (latest releases that day).
One kind node, Kubernetes **v1.37.0**, on a GitHub-hosted runner (4 CPUs,
16 GiB), zero cloud cost.

| | |
|---|---|
| Gateway API | **v1.7.0**, standard channel only |
| Inference Extension | **v1.6.2** CRDs (`InferencePool` `inference.networking.k8s.io/v1`) |
| Gateway | **agentgateway v1.8.1**, chart and images from ghcr.io pinned by digest, cosign signature checked in CI; one `Gateway` "inference-gateway" (ClusterIP Service: no load balancer on kind) |
| Router, gateway arm | llm-d-router **v1.1.0**, chart `llm-d-router-gateway`, provider `none`: EPP + InferencePool + HTTPRoute |
| Router, standalone arm | llm-d-router **v1.1.0**, chart `llm-d-router-standalone`, Envoy v1.40.2 sidecar, upstream idle timeout 4 s: what the platform runs today (`../prefix-routing/values/router.yaml` + `prefix.yaml`) |
| EPP | the same image (`v1.1.0@sha256:66cac0fb...`) and the chart's default plugins in both arms: queue-scorer 2, kv-cache-utilization-scorer 2, prefix-cache-scorer 3 |
| Backend | llm-d-inference-sim v1.2.0: pool A = 4 replicas (`../prefix-routing/manifests/sim.yaml`, unchanged), pool B = 2 replicas serving `sim-b` (H7 only) |
| Load | `../prefix-routing/loadgen.py` (H2, H3), unchanged; `probe.py` (H4-H7); both in pods |

## Arms and runs

| Run | What | Repetitions |
|---|---|---|
| `arm service`, `arm standalone`, `arm gateway` | the prefix-routing workload: 800 requests at concurrency 16, 16 groups of a 768-word shared prefix (0.75 x capacity x replicas), seeded; simulated caches emptied and a fresh EPP before each run | 3 each, order rotated |
| `latency service / standalone / gateway` | 300 requests of one token, one at a time, after 20 warm-up requests | 1 each |
| `drill gateway failopen`, `drill gateway failclose`, `drill standalone failopen` | open-loop probe at 5 req/s for 180 s; at +30 s the EPP Deployment is scaled to 0; 30 s after its pods are gone it is scaled back to 1 | 3 each |
| `pools` | pool A and pool B on the same Gateway; 400 requests alternating A (no header) and B (header `X-Gateway-Base-Model-Name: sim-b`) | 1 |

## Measures

- Conditions: `Gateway` `Programmed`; `HTTPRoute` parent `Accepted` and
  `ResolvedRefs`; `InferencePool` parent (the Gateway) `Accepted` and
  `ResolvedRefs`; seconds from the release being installed with its EPP Ready.
- Prefix-cache hit rate from the simulators' own counters, requests per
  replica, failures (loadgen.py, as in the prefix-routing evidence).
- Client-side latency of single requests (p50, p90, p99).
- In the drills, per request: send time, status. Outage window = from the
  scale-down command to the EPP pod Ready again.
- In `pools`, every pod's own `vllm:request_success_total` before and after.

## Hypotheses

| # | Hypothesis | Threshold |
|---|---|---|
| H1 | the Gateway API objects wire up on their own: Gateway Programmed, HTTPRoute and InferencePool Accepted with ResolvedRefs, in every install | <= 60 s after the release is installed |
| H2 | **routing parity**: the gateway arm's prefix hit rate is the standalone arm's, and still at least 2x the Service's | \|median gateway - median standalone\| <= 0.08 (the spread between runs of the same arm in the 2026-11-23 evidence: 0.60-0.69); median gateway >= 2 x median service |
| H3 | no request fails through the Gateway; no replica gets more than 2x the requests of another | 0 of 2400; max/min <= 2 |
| H4 | the shared Gateway hop is cheap | gateway p50 - service p50 <= 5 ms and p99 - p99 <= 20 ms; standalone reported beside it, no threshold |
| H5 | with `failureMode: FailOpen` (the chart default) an EPP outage does not stop traffic: the Gateway sends requests to the pool without the EPP | >= 99 % of the requests sent in the outage window get 200, in each of 3 drills. The standalone drill is the contrast: its Envoy lives in the EPP pod, so near 0 % is expected by construction; reported, no threshold |
| H6 | with `failureMode: FailClose` the Gateway refuses rather than route without the EPP, and recovers when the EPP is back | >= 99 % non-200 in the window; first 200 within 30 s of EPP Ready; >= 99 % 200 from Ready + 30 s on; in each of 3 drills |
| H7 | one Gateway, two InferencePools: every request reaches the pool of its model | 0 failures; pool A pods served exactly the A requests, pool B pods exactly the B requests |

If H2 fails, the Gateway changes what the EPP sees or does (body not
forwarded, a different endpoint subset); the evidence then says which, from
the EPP and gateway logs kept per run, and the ADR stays proposed. If H5
fails, FailOpen is not a safety net with this implementation and the ADR
says so.

## Limits, declared before the run

- Simulator only: the simulator's TTFT is computed from its own cache hits,
  so H2 is about where requests go, not engine speed. A vLLM CPU arm is not
  in this run (it starts only on AVX-512 runners and adds nothing to the
  routing question); the vLLM keep-alive race seen with Envoy
  (docs/evidence/keepalive-race-2026-11-26.md) is not re-checked here for
  agentgateway, and is a check before the first live (R4).
- One node: no network between gateway, EPP and pods; H4 is the cost of the
  extra proxy and the EPP call on one host, not of a real network hop.
- H7 routes on a header the client sets. In production the GAIE
  **Body-Based Router** sets `X-Gateway-Base-Model-Name` from the request's
  `model` field; it is not deployed here (next step, not this one).
- One EPP replica (the chart's recommended single active replica); EPP HA
  (leader election) is not tested. The drills test what the Gateway does
  without any EPP, which is the case HA does not cover.
- agentgateway reaches the EPP over TLS without verifying its certificate,
  as GAIE specifies for `endpointPickerRef` (ADR 0005, consequences).
- No NetworkPolicy in this cluster; the platform's policies are a separate
  change (ADR 0005).

## Run it

```bash
bash experiments/inference-gateway/run.sh up
bash experiments/inference-gateway/run.sh gateway
bash experiments/inference-gateway/run.sh backend
# three repetitions, arm order rotated: (service standalone gateway),
# (gateway service standalone), (standalone gateway service)
bash experiments/inference-gateway/run.sh arm service 1   # ... as the workflow does
for arm in service standalone gateway; do bash experiments/inference-gateway/run.sh latency $arm; done
for rep in 1 2 3; do
  bash experiments/inference-gateway/run.sh drill gateway failopen $rep
  bash experiments/inference-gateway/run.sh drill gateway failclose $rep
  bash experiments/inference-gateway/run.sh drill standalone failopen $rep
done
bash experiments/inference-gateway/run.sh pools
bash experiments/inference-gateway/run.sh report
bash experiments/inference-gateway/run.sh down
```

In CI: `.github/workflows/inference-gateway.yml` (on pull requests that
touch the experiment, and on demand).

## Amendment 1 (2026-12-16, after run 49732671548, before any other run)

Run 49732671548 refuted H2 on its second leg: the gateway arm's median hit
rate was 1.96x the Service's (threshold 2x), while the parity leg held
(|0.628 - 0.670| = 0.042 <= 0.08). **That verdict stands**; nothing above is
changed. Two additions, written before the next run:

- **D1, diagnostic.** With `failureMode: FailOpen` a request the EPP does not
  schedule in time (ext-proc error or timeout) is still served, by the
  Gateway's own pick, without any error: a silent loss of prefix affinity
  would look exactly like a lower hit rate. A fourth arm,
  `gateway-failclose` (same as `gateway`, pool in FailClose), runs 3 times
  right after the three repetitions; each of its failed requests is one the EPP did not
  schedule. Reading: 0 failures there means the EPP scheduled every request
  and the gap is routing noise between runs; any failure means FailOpen was
  hiding EPP misses at concurrency 16 and the ADR must say so.
- **Replication.** The next run repeats the whole protocol unchanged; its
  verdicts are reported beside those of run 49732671548 as a replication,
  not in place of them. The ADR's acceptance rule (H1, H2, H3, H5 holding)
  is unchanged: with H2 refuted once, the ADR stays proposed whatever the
  replication shows, and the decision goes to Michele with both runs.
- Also recorded from now on: the Gateway's data-plane image by digest
  (run 49732671548 recorded only the controller's).
