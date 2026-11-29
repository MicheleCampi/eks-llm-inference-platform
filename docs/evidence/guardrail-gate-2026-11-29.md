# Experiment evidence: the guardrail at m12 on one vLLM CPU replica, on kind (2026-11-29)

The protocol and hypotheses are in [`experiments/capacity-knee/README.md`](../../experiments/capacity-knee/README.md), amendment 4, written before any run. It tests what D-0185 saw but had not written down: at 3.0 req/s, m12 burned 2.4-7.3 x less premium budget than no policy, with the same good tokens.

The workflow is `.github/workflows/finops-guardrail.yml`, jobs 11 and 12. The cost was 0: GitHub-hosted runners only, no AWS resources.

## Runs

| Job | Run | Order | CPU |
|---|---|---|---|
| 11 | [46279641471](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46279641471) | nopolicy and m12 at 2.0, 2.5, 3.0; m16 at 3.0 | Xeon 6975P-C, 4 vCPU |
| 12 | [46279414493](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46279414493) | the reverse | Xeon 6975P-C, 4 vCPU |

Job 11 was stopped at the runner check before any measurement, on a CPU other than the Xeon 6975P-C (run 46279414493). It was run again alone. Run 46279414493 shows as failed for that reason only; its job 12 succeeded.

Both jobs ran at commit `9aa74b2`. The later merge of `main` into the branch adds two opt-in flags to `experiments/trace-replay/replay.py` (`--only-tenant`, `--start-at`, for the noisy-neighbor experiment). These jobs do not pass them, so the replay they ran is the same.

Set-up: amendment 3's. One replica, pinned to cores 0-1 by vLLM's binding; SLO fixed at T 0.9 s, P 0.13 s; budgets of 1 % for premium and 5 % for batch; the same `conv` window and seed, re-thinned per arm; each rep 1200 s. Every response was a 200: the guardrail never sent a 429. There were 0 restarts in 14 reps.

| Rate (req/s) | Arm | Good / requests (job 11 / 12) | Good tokens (11 / 12) | EUR per M good tokens | Premium budget (11 / 12) | Batch budget (11 / 12) | Premium TTFT p95 (11 / 12) |
|---|---|---|---|---|---|---|---|
| 2.0 | nopolicy | 2340 / 2357 of 2363 | 47493 / 47659 | 0.64-0.65 | 304 % / 69 % | 1 / 1 % | 0.42 / 0.37 s |
| 2.0 | guardrail m12 | 2347 / 2356 | 47589 / 47611 | 0.64 | 207 % / 83 % | 1 / 1 % | 0.46 / 0.37 s |
| 2.5 | nopolicy | 2955 / 2973 of 3000 | 60836 / 61016 | 0.50 | 422 % / 238 % | 6 / 5 % | 0.49 / 0.46 s |
| 2.5 | guardrail m12 | 2982 / 2992 | 61058 / 61145 | 0.50 | **173 % / 87 %** | 2 / 0 % | 0.48 / 0.40 s |
| 3.0 | nopolicy | 3523 / 3548 of 3607 | 72453 / 72781 | 0.42 | 625 % / 435 % | 12 / 9 % | 0.62 / 0.52 s |
| 3.0 | guardrail m12 | 3594 / 3596 | 73234 / 73246 | 0.42 | **109 % / 91 %** | 1 / 1 % | 0.47 / 0.44 s |
| 3.0 | guardrail m16 | 3569 / 3580 | 72948 / 73105 | 0.42 | 317 % / 217 % | 2 / 2 % | 0.53 / 0.47 s |

## Hypotheses, by the written rule (each to hold in both jobs)

| # | Job 11 | Job 12 | Verdict |
|---|---|---|---|
| H10: C1 with m12 >= 2.5 req/s | none: m12 misses at 2.0 (207 %) | 3.0 (no miss) | **refuted** |
| H11: at every rate, m12 premium <= 0.5 x nopolicy, good tokens >= 0.98 x | 2.0: 0.68 x (misses); 2.5: 0.41 x; 3.0: 0.17 x | 2.0: 1.2 x (misses); 2.5: 0.37 x; 3.0: 0.21 x | **refuted**, at 2.0 only. Good tokens >= 0.998 x everywhere |
| H12: m16 < 1.05 x m12 good tokens at 3.0 | 0.996 x | 0.998 x | holds |
| H4: restarts | 0 | 0 | not observed |

**Declaration, by the written rule:** H11 is refuted, so **D-0185 stands**: one replica at 1.5 req/s, `maxConcurrency` 12. H12 holds, so m16 does not replace m12.

## What the numbers say

1. **The gate protects premium only where it binds.**
   - At 2.5 and 3.0 req/s, in both jobs, m12 burned 2.4-5.7 x less premium budget than no policy, with as many good tokens or more. That is 4 of 4 comparisons; with D-0185's two reps at 3.0 req/s, 6 of 6 at 2.5-3.0 req/s.
   - At 2.0 req/s it did not: 0.68 x and 1.2 x. With fewer than 12 requests in flight, the cap rarely holds a batch request back, so there is nothing for the priority gate to reorder. H11 asked for protection "at every rate"; the data says "above the rate where the cap binds".
2. **Protection does not mean within budget.** m12's premium budget at 3.0 req/s, over the four reps of D-0185 and this amendment, was 72, 91, 109 and 127 %: around the 1 % limit, not under it. A capacity declared above 1.5 req/s would miss its premium budget about half the time. That is why H10 fails, and why the strict-budget capacity stays 1.5.
3. **Noise between jobs, on the same CPU model, is still large.** At 2.0 req/s with no policy, job 11 burned 304 % and job 12 69 %. Single-rep differences under about 4 x at one rate are not findings. The comparison that holds is the one inside a job, between neighbouring reps at the same rate.
4. **m12 is enough, and m16 is worse for premium.** m16 served the same good tokens as m12 (0.996-0.998 x) and burned 2.4-2.9 x more premium budget. A larger cap lets more batch into the engine at once, which is what the gate is there to stop.
5. **The cost per good token does not change with the gate:** 0.42 EUR per M good tokens at 3.0 req/s with or without it. The gate's value is the premium tail, not throughput.

## What this does and does not show

- **It shows:** on one replica at 2.5-3.0 req/s, the router's priority gate at `maxConcurrency` 12 cuts premium misses 2.4-5.7 x at no throughput cost, in 6 of 6 neighbouring comparisons; m16 is not better than m12.
- **It does not show:** that the gate lets a replica be declared above 1.5 req/s at a strict 1 % premium budget. It does not: the premium budget at 3.0 req/s with m12 sits at 72-127 %.
- **It does not cover:** other models, CPUs or GPUs; a bench with cores reserved by the kubelet's `static` CPU manager.

## Next

- **Reserved cores:** the bench and the manifests move to the `static` CPU manager with Guaranteed QoS, as D-0184 ruled. Then the ladder runs again on that bench; the between-job noise of point 3 is the first thing it should reduce.
- **A premium tail that stays within budget above C1** needs more than a gate in the router: engine-side priority scheduling in vLLM, or a separate premium pool (step 7b).
