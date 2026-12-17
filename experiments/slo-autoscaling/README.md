# The SLO autoscaling loop, on kind

Written 2026-12-16, before any run (ROADMAP R2, platform-notes D-0220; R1
done in D-0223). Results go to `docs/evidence/slo-autoscaling-<date>.md`;
this file is not edited to fit them, and any change after the first run is
a dated amendment at the end. The design choice it informs:
[ADR 0006](../../docs/adr/0006-autoscaling-signals.md).

## Question

R1 put the model pool behind a Gateway, an InferencePool and the llm-d EPP
(ADR 0005). R2 closes the loop around it: something must decide how many
model replicas run. Step 6b (D-0183) chose the signal (requests in flight,
not Little's law) but on 4 vCPU it could show only 1 to 2 replicas, a step
load, and no failure of the metrics path. Questions:

1. Under real traffic, does a KEDA loop on the model servers' own requests
   in flight keep the SLO, with replicas that take as long to start as a GPU
   replica does?
2. What does it save against a pool sized for the peak?
3. Is it stable (no flapping), bounded (a replica cap) and does the pool
   follow it (the EPP sends traffic to a new replica without any change)?
4. What does it do when it cannot see (Prometheus down)?
5. Can a GPU signal (DCGM) drive it, end to end, with the labels a real
   dcgm-exporter gives?

## Set-up

R1's bench, unchanged and pinned in `../inference-gateway/versions.env`:
kind v0.33.0 with Kubernetes v1.37.0, Gateway API v1.7.0 (standard),
GAIE v1.6.2, agentgateway v1.8.1, llm-d-router v1.1.0 (gateway chart,
`FailOpen`, the chart's default scorers), llm-d-inference-sim v1.2.0. One
GitHub-hosted runner (4 CPUs, 16 GiB), zero cloud cost. Added here, pinned
in `versions.env` and `manifests/`:

| | |
|---|---|
| Autoscaler | KEDA 2.21.0 (step 6b's pins): one `ScaledObject` creating the HPA |
| Metrics | Prometheus v3.15.0, 5 s scrapes of the model pods, the fake dcgm-exporter and the EPP (authenticated `/metrics`, service-account token) |
| GPU signal | `fake_dcgm.py`: a stand-in for dcgm-exporter (section below) |
| Load | `../trace-replay/replay.py`, open loop, in a pod, through the Gateway |

### Model server (fixed)

The simulator stands in for vLLM, with fixed flags (`manifests/model.yaml`):
4 sequences in a batch (`--max-num-seqs 4`), more wait in its queue;
prefill 20 ms + 0.2 ms per prompt token (as in ../prefix-routing); 50 ms per output token; both grow
linearly with the batch up to 2x at 4 running requests
(`--time-factor-under-load 2`). It exports vLLM's gauges
(`vllm:num_requests_running`, `vllm:num_requests_waiting`).

**Cold start: 90 s.** A new replica waits 90 s in an init container before
the server starts: about the 101 s from apply to Ready of one vLLM replica
on an L4 in live A-033 session 2 (gke). Without it the simulator is Ready in
~2 s and no autoscaler could ever be late.

### SLO (fixed)

Good request: HTTP 200, TTFT <= **1.0 s** and TPOT <= **0.15 s**, measured by
the client. Error budget **1 %** of requests; budget burned = bad fraction /
1 %. With an idle replica TTFT is ~0.2 s and TPOT 50-100 ms: requests go
bad by waiting in a queue, which is what a missing replica causes.

### C1, the capacity of one replica (rule fixed here)

Measured in each job before the arms: one replica, through the Gateway,
after 20 requests sent one at a time and not counted, Poisson arrivals with
lengths from the window, 240 s at each rate of
0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0 req/s, stopping at the first rate
whose requests are less than 99 % good. **C1 = the last rate that held.**

(The first smoke run, 49890975199, before any measurement, found one
replica far over capacity at 2.0 req/s: 10 % good, TTFT p50 5.7 s; a batch
of 4 at up to 100 ms per token over ~24 output tokens serves about
1.5 req/s at most. The ladder above replaces 1.0-3.5 in steps of 0.5,
which would have measured C1 to a step of 50 %. The second smoke run,
49892486752, found one request of 21 bad at 0.5 req/s with TTFT 1.49 s: at
1 ms per prompt token the trace's longest prompts (up to ~2000 tokens after
the divisor) breach the 1 s TTFT on their own, so the SLO would have
measured prompt length, not queueing. Prefill per token is now 0.2 ms, the
value of ../prefix-routing. The third smoke run, 49894444744, still had 1
bad request of 30 at 0.5 req/s (TTFT 1.21 s, p50 0.05 s): with ~60
requests per rate one outlier fails the 99 % rule, so each rate now lasts
240 s and 20 uncounted requests warm the new pool first. Nothing else
changed; no measurement had run.)

### Load (fixed)

One window of the Azure LLM inference trace already used in step 7
(`AzureLLMInferenceTrace_conv.csv`, SHA-256 pinned): **18:25:00 to 19:10:00
of 2023-11-16, 45 minutes in real time**, so the loop sees the trace's own
minute-to-minute changes at their real speed, with lengths divided by 8 as in
step 7 (`profile.py`). The first 5 minutes are a warm-up and not counted; the
measured window is minutes 5 to 45. Arrivals are thinned with one seeded
probability for the whole window, chosen so that the busiest measured minute
offers **3 x C1**. With C1 = 1 req/s this is ~5,100 measured requests, from
~1.4 to 3 req/s (2.2x between the quietest and the busiest minute).

## Arms

| Arm | Replicas |
|---|---|
| `fixed` | **4**, fixed: the pool sized for the peak with a third of headroom (4 x C1 = 1.33 x the busiest minute) |
| `slo` | **1 to 4**, KEDA (`manifests/scaledobject.yaml`), starting from 1 |

### The loop (fixed)

- Trigger: `prometheus`, `sum(avg_over_time(vllm:num_requests_running[1m]))
  + sum(avg_over_time(vllm:num_requests_waiting[1m]))` over the model pods,
  `AverageValue` target **3 per replica** (0.75 x `--max-num-seqs`): the
  signal and the 1-minute average of step 6b, the target below the batch so a
  replica is added before requests queue.
- Bounds: `minReplicaCount` 1, `maxReplicaCount` **4**.
- HPA behaviour: scale-up stabilization 0 s; scale-down stabilization 300 s
  (the Kubernetes default); `pollingInterval` 15 s.
- `fallback`: after **3** failed reads of the metric, hold **4** replicas
  (the cap): when the loop is blind, pay rather than miss the SLO.
- The pool needs no change: the InferencePool selects `app=model`, so a
  Ready replica joins the EPP's candidates on its own.

Jobs: job 1 runs `fixed` then `slo`, job 2 `slo` then `fixed`, each on its
own runner, each with its own C1. Each job then runs both drills.

## Drills

| Drill | What |
|---|---|
| `fallback` | the loop from 2 Ready replicas under Poisson load at 1.5 x C1 for 900 s; at +240 s Prometheus is scaled to 0 for 180 s, then back |
| `dcgm` | no load, 1 replica, `manifests/scaledobject-dcgm.yaml` (the loop plus a trigger on `sum(DCGM_FI_DEV_GPU_UTIL)` of the model pods, target 80 per replica); after 60 s the fake GPU of the one replica is pinned at 95 % for 240 s, then released; observed for 480 s more |

### DCGM on kind

kind has no GPU, so `fake_dcgm.py` stands in for dcgm-exporter: every second
(the `--collect-interval` of gke's real exporter) it gives each Running model
pod one fake GPU and publishes `DCGM_FI_DEV_GPU_UTIL`, `_FB_USED`,
`_FB_FREE` and `_XID_ERROR` with the label set dcgm-exporter 4.9.0 uses when
it maps devices to pods (`gpu`, `UUID`, `device`, `modelName`, `Hostname`,
`container`, `namespace`, `pod`). Its utilisation is a model (100 when the
server has a running request at the collect, else 0); the arms do not use
it, and no number of this experiment depends on it. The drill tests the
**path** (exporter, scrape, labels, KEDA, HPA), and whether GPU utilisation
belongs in the loop is a question for a real L4 (R4), not for a stand-in.

## Measures

- Per request (replay.py): status, TTFT, TPOT, good or not, by offset.
- Every 5 s (`sampler.py`, API server only, so it keeps working while
  Prometheus is down): model pods (Ready, terminating), the HPA's desired and
  current replicas and each trigger's value, the ScaledObject's conditions
  (`Ready`, `Active`, `Fallback`), Prometheus's ready replicas.
- **Replica-seconds** in the measured window: model pods that exist,
  starting or Ready, which is what a GPU node is paid for.
- Per model pod, its own `vllm:request_success_total` over the arm (the time
  it first served a request).
- The EPP's pool view (`llm_d_epp_average_queue_size`, `_running_requests`,
  `_kv_cache_utilization`), recorded beside the trigger, not used by it.

## Hypotheses

Each must hold in **both** jobs.

| # | Hypothesis | Threshold |
|---|---|---|
| H1 | the pool sized for the peak keeps the SLO (precondition: if refuted, the load is too high for the cap and H2-H3 are not read) | `fixed` budget burned <= 100 % |
| H2 | **the loop keeps the SLO** on the trace, with 90 s cold starts | `slo` budget burned <= 100 % |
| H3 | **the loop costs less** | `slo` replica-seconds <= 0.85 x `fixed` |
| H4 | the loop is stable and bounded | 0 flaps (a drop of the HPA's desired replicas followed by a rise within 300 s); never more than 4 model pods |
| H5 | the pool follows the loop | every replica added during the `slo` arm and Ready for 60 s or more serves its first request within 30 s of Ready |
| H6 | **blind, the loop fails safe** (scenario 4) | HPA desired = 4 with `Fallback=True` within 120 s of Prometheus going down; 0 model pods removed while it is down; `Fallback` back to False within 120 s of Prometheus Ready; >= 99 % good requests from the outage to 60 s after Prometheus Ready |
| H7 | **the GPU signal drives the loop** end to end | the DCGM series carries the model pod's `pod` and `namespace`; HPA desired 2 within 90 s of the injection; no pod removed in the 240 s after release (scale-down stabilization); back to 1 pod within 420 s of release |

A refuted hypothesis is published as refuted. If H2 fails, the evidence
says when (per 5 minutes: offered rate, Ready replicas, bad %), so the
reason (cold start against the ramp, target too high) is read, not guessed.

## Limits, declared before the run

- **A simulator, not a GPU.** C1 and the latencies are the simulator's flags;
  the numbers say how the loop behaves against a server with a batch of 4, a
  queue and a 90 s start, not what an L4 serves. Capacity per GPU is R4.
- **A latency trigger is not tested.** The simulator's TTFT histogram starts
  when a request leaves the queue (`StartProcessingTime`), unlike vLLM's,
  which starts at arrival: on the simulator a TTFT trigger would not see
  queueing at all, the very thing it is for. Not run, rather than run on a
  signal known to be wrong.
- **One node.** Replicas start in an init container on the same node; node
  provisioning (Karpenter on EKS, the GKE autoscaler) adds its own minutes
  on a real cluster and is not in the 90 s.
- No overload beyond the cap: what happens above 4 x C1 (backpressure, 429)
  is scenario 2 of R3.
- KEDA 2.21.0, not the latest patch (2.21.2), so that step 6b's pins hold.

## Run it

```bash
bash experiments/slo-autoscaling/run.sh up
bash experiments/slo-autoscaling/run.sh calibrate
bash experiments/slo-autoscaling/run.sh arm fixed fixed-1
bash experiments/slo-autoscaling/run.sh arm slo slo-1
bash experiments/slo-autoscaling/run.sh drill fallback fallback-1
bash experiments/slo-autoscaling/run.sh drill dcgm dcgm-1
bash experiments/slo-autoscaling/run.sh report
bash experiments/slo-autoscaling/run.sh down
```

In CI: `.github/workflows/slo-autoscaling.yml`. On every push to a pull
request a smoke job runs the chain with a short load (mechanics only, no
verdicts); the measurement (two jobs, ~2.5 h each) runs when the pull
request gets the label `measure`, and on demand.

## Amendment 1 (2026-12-17, after run 49907429276, before any other run)

Run 49907429276 (two jobs, AMD EPYC 9V74 runners, C1 = 0.75 req/s in both)
refuted **H2** (the loop burned 649 % and 538 % of the budget) and **H4**
(4 flaps in each job); H1, H3, H5, H6 and H7 held. **Those verdicts
stand**; nothing above is changed. The misses sit where the loop had fewer
replicas than the load needed (minutes 15-20: ~1.6 Ready replicas for
1.85 req/s, 2.5 x C1; minutes 40-45: ~1.7 for 1.11 req/s), while the EPP's
pool average of running requests over the arm was 1.31-1.33 per replica:
the replicas were queueing below the target of 3. The target came from the
engine's batch (0.75 x `--max-num-seqs`), not from what a replica holds at
its measured capacity; D-0183 already chose "the requests in flight at the
measured capacity" for the target, and this protocol did not apply it.

Change, written before the next run:

- **Target = the requests in flight one replica held at C1.** During the C1
  ladder, after each rate, `avg_over_time` of `sum(running) + sum(waiting)`
  over the rate's 240 s is read from Prometheus; the value at C1, rounded to
  2 decimals, replaces the 3 of `manifests/scaledobject.yaml` in every
  ScaledObject of the job (`results/so-*.yaml`, recorded in `c1.json`).
  Nothing else changes: same load, arms, drills, hypotheses and thresholds.
- The next run is reported beside run 49907429276, not in place of it. The
  simulator is deterministic for a given seed: the two jobs of a run
  reproduce each other (the same request is the first bad one in both), so
  two jobs show the result is reproducible, not that it is robust to other
  traffic.

## Amendment 2 (2026-12-17, after run 49934655596, before any other run)

Run 49934655596 (amendment 1) held **H2** in both jobs (0 bad requests of
3777) and refuted **H3** (0.82x and 1.00x the fixed pool's replica-seconds)
and **H4** (2 flaps in one job). The target it used, the requests in flight
at C1, came out 1.02 on one runner and 0.79 on the other, and that
difference alone moved the saving from 18 % to none. **Those verdicts
stand.** Run 1 had shown that a target of 3 saves 42 % and misses the SLO.
The question left is where between ~1 and 3 the SLO stops holding.

Change, written before the next run:

- The `slo` arm runs at three **fixed** targets, **1.0, 1.5 and 2.0**
  requests in flight per replica (`arm slo:1.5`), each against the same
  fixed pool and the same 45 minutes; job 1 in the order fixed, 1.0, 1.5,
  2.0, job 2 in the reverse order. C1 is still measured (it sets the load).
- **Operating point** = the largest of the three targets whose budget
  burned is <= 100 % in both jobs. H2-H5 are read at that point with their
  thresholds unchanged; the table of all three targets is reported beside
  it. If no target holds H2 in both jobs, there is no operating point and
  the ADR keeps the target of amendment 1.
- The drills are not repeated: H6 and H7 held in all four jobs of runs 1
  and 2, and nothing they test changes.
- Reported beside runs 1 and 2, not in place of them.
