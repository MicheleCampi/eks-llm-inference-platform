# SLO autoscaling loop on kind: run 1 (2026-12-16)

Protocol and hypotheses: [experiments/slo-autoscaling/README.md](../../experiments/slo-autoscaling/README.md),
written before any run (ROADMAP R2). Decision it informs:
[ADR 0006](../adr/0006-autoscaling-signals.md), **proposed**. Zero cloud
cost: GitHub-hosted runners.

## Runs

| Run | Head | What |
|---|---|---|
| [49890975199](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/49890975199), [49892486752](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/49892486752), [49894444744](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/49894444744) | smoke | mechanics; the first two found the C1 ladder too coarse and the prefill too slow, changed before any measurement (README, C1 note) |
| [49907429276](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/49907429276) | 4ff80e8 | **run 1**: job 1 `fixed` then `slo`, job 2 `slo` then `fixed`, then both drills; AMD EPYC 9V74, 4 CPUs, 15.6 GiB |

## C1

| rate req/s | good / requests (job 1 = job 2) |
|---|---|
| 0.5 | 105 / 106 |
| 0.75 | 154 / 155 |
| 1.0 | 200 / 210 (fails 99 %) |

**C1 = 0.75 req/s** in both jobs. The load therefore peaks at 2.25 req/s
for a minute; per 5 minutes it offers 1.11 to 2.07 req/s.

## Arms (measured window, minutes 5 to 45)

| arm | requests | good | budget burned | TTFT p50 / p99 s | replica-s | mean pods | ups / downs / flaps | EPP avg running per pod |
|---|---|---|---|---|---|---|---|---|
| fixed-1 | 3777 | 3777 | 0 % | 0.050 / 0.167 | 9580 | 4.00 | 0 / 0 / 0 | 0.49 |
| slo-1 | 3777 | 3532 | **649 %** | 0.055 / 4.530 | 5555 | 2.32 | 7 / 5 / **4** | 1.33 |
| fixed-2 | 3777 | 3777 | 0 % | 0.049 / 0.167 | 9580 | 4.00 | 0 / 0 / 0 | 0.52 |
| slo-2 | 3777 | 3574 | **538 %** | 0.055 / 3.803 | 5485 | 2.29 | 7 / 5 / **4** | 1.31 |

Per 5 minutes (offered req/s / mean Ready replicas / bad %), `slo`:

| minute | 5 | 10 | 15 | 20 | 25 | 30 | 35 | 40 |
|---|---|---|---|---|---|---|---|---|
| offered | 1.41 | 1.67 | 1.85 | 2.07 | 1.72 | 1.46 | 1.30 | 1.11 |
| job 1 | 3.02 / 0 | 2.00 / 2.6 | **1.63 / 24.7** | 2.85 / 0.5 | 2.03 / 0.8 | 2.00 / 0 | 1.98 / 0.3 | **1.75 / 26.1** |
| job 2 | 3.05 / 0 | 2.00 / 2.0 | **1.65 / 24.4** | 2.73 / 0.5 | 2.00 / 0.8 | 2.00 / 0 | 2.00 / 0.3 | **1.62 / 15.0** |

Every replica the loop added served its first request 0.1-9.9 s after
Ready (7 and 8 replicas). No request failed outright: every miss is a 200
whose TTFT went over 1 s while it waited in a replica's queue.

## Drills

| drill | job 1 | job 2 | threshold |
|---|---|---|---|
| fallback: desired 4 with `Fallback=True` after Prometheus down | 43 s | 58 s | <= 120 s |
| fallback: model pods removed while blind (183-184 s) | 0 | 0 | 0 |
| fallback: `Fallback` cleared after Prometheus Ready | 11 s | 9 s | <= 120 s |
| fallback: good requests, outage to Ready + 60 s | 282 / 282 | 283 / 283 | >= 99 % |
| DCGM: series labelled with the model pod and namespace `bench` | yes | yes | yes |
| DCGM: desired 2 after the injection | 15 s | 15 s | <= 90 s |
| DCGM: pod removed in the 240 s after release | no | no | no |
| DCGM: back to 1 pod after release | 300 s | 300 s | <= 420 s |

## Verdicts

| # | | |
|---|---|---|
| H1 | fixed pool keeps the SLO | **holds** (0 % in both) |
| H2 | the loop keeps the SLO | **refuted** (649 %, 538 %) |
| H3 | the loop costs <= 0.85 x fixed | **holds** (0.58x, 0.57x) |
| H4 | 0 flaps, <= 4 pods | **refuted** (4 flaps each; never more than 4 pods) |
| H5 | added replicas serve within 30 s | **holds** |
| H6 | blind, the loop holds the cap | **holds** |
| H7 | the DCGM signal drives the loop | **holds** |

## Reading

- **The loop saves 42-43 % of replica-seconds and misses the SLO 5-6 times
  over budget.** The misses are where it ran fewer replicas than the load
  needed: in minutes 15-20 about 1.6 Ready replicas for 2.5 x C1, in
  minutes 40-45 about 1.7 for 1.5 x C1, after scale-downs.
- **Why it did not add replicas:** the target, 3 requests in flight per
  replica (0.75 x the batch of 4), is above what a replica holds at its
  capacity. Over the arm the EPP saw 1.31-1.33 running requests per pod on
  average; a replica was already queueing past the SLO before its in-flight
  count reached 3, so the HPA read headroom that was not there. Step 6b
  (D-0183) had chosen "requests in flight at the measured capacity" as the
  target; this protocol took the batch instead. Amendment 1 applies D-0183.
- **Flaps follow from the same cause:** the loop scaled down while the
  replicas left were already near their limit, then had to scale up again.
- **The safety parts hold.** With Prometheus gone for 3 minutes KEDA went
  to the cap within 43-58 s, removed nothing, and every request in the
  window was good; the GPU signal path through a dcgm-exporter label set
  drives the HPA in 15 s; the InferencePool picks up a new replica within
  10 s of Ready with no configuration.
- The two jobs agree to the request: the simulator is deterministic for a
  seed. This is reproducibility, not a second sample of traffic.

Next: run 2 with amendment 1 (target = in flight at C1, measured in the
job), reported beside this one.
