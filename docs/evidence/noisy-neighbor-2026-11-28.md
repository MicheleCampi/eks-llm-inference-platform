# Experiment evidence: noisy neighbor, separate premium pool vs shared pool, on kind (2026-11-28)

Protocol and hypotheses: [`experiments/noisy-neighbor/README.md`](../../experiments/noisy-neighbor/README.md),
written before any run. Amendment 1 (dated, after a calibration stop and
before any arm) changes only the lowest rungs of the calibration ladder.
Workflow: `.github/workflows/noisy-neighbor.yml`. Cost: 0 (GitHub-hosted
runners, no AWS resources).

Set-up, as in the protocol: kind with four nodes (control plane,
`pool=system`, `pool=premium` tainted, `pool=batch`) on a 4-CPU runner. The
same two vLLM CPU v0.34.0 replicas serve both arms: `model-premium` on cores
0-1 and `model-batch` on cores 2-3 (Qwen2.5-0.5B-Instruct). The tenants are
`tenant-premium` (a client Pod) and `tenant-batch` (a client Job admitted by
Kueue v0.20.8). In `shared`, both clients call Service `model`, which covers
both replicas. In `isolated`, each client calls its own replica, and the
serving NetworkPolicies admit only that tenant. Traffic is the `conv` window
of the replayed Azure trace at 1.5 x C, with 20 % of requests premium.

## Runs

| Run | Head | Job | Runner | Outcome |
|---|---|---|---|---|
| [46179788377](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46179788377) | `30c80a3` | 1 | AMD EPYC 9V74 (AVX-512) | stopped in calibration, before any arm: 0.25 req/s broke the SLO (1 of 14 requests) -> amendment 1 |
| same | `30c80a3` | 2 | Intel 8370C without AMX | stopped by the runner check |
| [46179850274](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46179850274), [46179894371](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46179894371) | `30c80a3` | 2 | AMD EPYC 7763 without AVX-512; cancelled | runner check; cancelled so that both jobs run amendment 1 |
| [46181280816](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46181280816) | `bc40dd2` | 2 | AMD EPYC 9V45 (AVX-512) | **measured** |
| same | `bc40dd2` | 1 | AMD EPYC 7763 without AVX-512 | stopped by the runner check |
| [46181328606](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46181328606) | `bc40dd2` | 1 | Intel Xeon 6975P-C (AMX) | **measured** |

## Calibration (amendment 1 ladder, step 7 rule)

| Job | T | P | C | Replay mean (1.5 x C) | Requests per rep (premium / batch) |
|---|---|---|---|---|---|
| job 1 (Intel 6975P-C) | 0.8 s | 0.12 s | 0.375 req/s | 0.5625 req/s | 140 / 530 |
| job 2 (AMD 9V45) | 1.9 s | 0.07 s | 0.375 req/s | 0.5625 req/s | 140 / 530 |

The window's own mean is 0.24 req/s, so 0.5625 req/s compresses time by
2.3 x (step 7 amendment 1). Each rep lasts about 8.5 min of replay.

## Results

| Job | Rep | Arm | Premium good / 140 | Premium budget burned | Premium TTFT p95 | Batch budget burned | Batch TTFT p95 | EUR per M good tokens |
|---|---|---|---|---|---|---|---|---|
| 1 | shared-1-1 | shared | 135 | 357 % | 0.55 s | 4 % | 0.52 s | 4.60 |
| 1 | isolated-1-1 | isolated | 132 | 571 % | 0.67 s | 0 % | 0.35 s | 4.64 |
| 1 | isolated-1-2 | isolated | 131 | 643 % | 0.67 s | 0 % | 0.35 s | 4.63 |
| 1 | shared-1-2 | shared | 132 | 571 % | 0.59 s | 4 % | 0.51 s | 4.63 |
| 2 | isolated-2-1 | isolated | 129 | 786 % | 1.05 s | 53 % | 0.97 s | 4.66 |
| 2 | shared-2-1 | shared | 133 | 500 % | 1.17 s | 53 % | 1.07 s | 4.63 |
| 2 | shared-2-2 | shared | 127 | 929 % | 1.06 s | 53 % | 0.92 s | 4.67 |
| 2 | isolated-2-2 | isolated | 134 | 429 % | 1.05 s | 49 % | 0.94 s | 4.64 |

Every request in every rep was answered with HTTP 200 (670 per rep, no
timeouts, no connection errors). Premium TTFT p95 is below T in every rep,
so premium's misses are in the tail: a TTFT above T or a TPOT above P on
6 to 13 requests of 140, against a budget of 1.4.

Guardrail checks, identical in both jobs:

| Check | Result | What was refused or allowed |
|---|---|---|
| H3a NetworkPolicy | pass | `tenant-batch` -> premium replica: TCP timeout; `tenant-batch` -> batch replica: open; `tenant-premium` -> premium replica: open |
| H3b ResourceQuota | pass | `pods "over-quota" is forbidden: exceeded quota: tenant-batch, requested: requests.cpu=2 ... limited: requests.cpu=1` |
| H3c taint | pass | pod selecting the premium node without the toleration stays Pending: `3 node(s) had untolerated taint(s)` |
| H3d admission | pass | toleration `pool=premium` and `operator: Exists` from `tenant-batch` both refused: `ValidatingAdmissionPolicy 'premium-pool-tenants-only' ... denied request`; the same pod from `tenant-premium` created (server dry run) |
| H4 Kueue | pass | job 1: kueue-b 19:46:42-19:47:25Z, kueue-a 19:47:26-19:48:09Z; job 2: kueue-b 19:44:40-19:45:23Z, kueue-a 19:45:24-19:46:07Z: the second Job starts only after the first finishes |

## Hypotheses

| # | Verdict | Numbers |
|---|---|---|
| H1 premium protected (isolated <= half of shared, <= 100 % every isolated rep) | **refuted** | job 1: 607 % isolated vs 464 % shared (worse with isolation); job 2: 607 % vs 714 %; worst isolated rep 786 % |
| H2 no waste (EUR per M good tokens isolated <= 1.1 x shared) | holds | job 1: 4.63 vs 4.61; job 2: 4.65 vs 4.65 |
| H3 guardrails hold | holds | 4 of 4 checks pass, both jobs |
| H4 Kueue holds batch to its quota | holds | no overlap, both jobs |

## What this means

1. **The guardrails hold, and each one is shown by a request it refused.**
   A batch-tenant pod cannot reach the premium replica, cannot exceed its
   quota, cannot land on the premium node, and cannot tolerate its way onto
   it. The last one is the one a taint alone does not give: a
   ValidatingAdmissionPolicy (core API, no controller) refuses it. Kueue
   admitted the batch tenant's second Job only after the first had finished.
   All of this is configuration in Git, and it is deterministic.
2. **The noisy neighbor never happened at this load, so pool separation had
   nothing to protect premium from (H1 refuted).** Batch kept its own SLO
   almost entirely in every arm: 0 to 4 % of its budget on Intel, about
   50 % on AMD, the same with or without its own pool. C is the
   SLO-capacity point of the step 7 rule (0.375 req/s here). At 1.5 x C
   the pool is still far from the throughput knee measured in step 6, so
   batch did not crowd premium out. Premium missed its tight SLO (T and P
   set at 2 x p95 one at a time) by itself, in both arms. The replica-contention
   run of the same night (eks #108, D-0184)
   gives the likely reason: two vLLM engines on the same 4 vCPUs contend
   even with separate cores, so on kind the noisy neighbor is the host, and
   a separate pool on the same host does not remove it. On EKS a premium
   pool means its own instances.
3. **Isolation with no neighbor costs premium a little.** On Intel, premium
   TTFT p95 went from 0.55-0.59 s shared to 0.67 s isolated, because in
   `shared` premium requests spread over two replicas and in `isolated` over
   one. That is the stranded-capacity cost the protocol named, and here it
   shows in latency, not in EUR: the pool is the same, so EUR per good
   token did not move (H2).
4. **The question of step 7b stays open.** Does a separate pool protect
   premium when batch really saturates the pool? To answer it, the batch
   load has to exceed the pool's throughput, not only its SLO capacity.
   Step 9 above capacity and step 6 at the knee are the reference points.
   Proposed as amendment 2 (not run): batch offered as a closed loop at a
   concurrency above the step 6 knee, premium unchanged at 0.3 x C, both
   arms. It is published here as a proposal, not as a result.

## What this does not show

As in the protocol: no GPU number, CPU isolation by core binding on one
host and not by separate machines, one premium replica sized by the 0.6 x
rule with C / 2 per replica assumed, no router in front. In addition, from
this run: 140 premium requests per rep make the premium budget 1.4
requests, so one request moves it by 71 points; the per-request split of
premium misses (TTFT or TPOT) is in the run artifacts, not in this file.
