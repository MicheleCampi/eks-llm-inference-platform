# Experiment evidence: capacity and knee of one vLLM CPU replica, a load ladder on kind (2026-11-29)

The protocol and hypotheses are in [`experiments/capacity-knee/README.md`](../../experiments/capacity-knee/README.md), amendment 3, written before any run. It follows D-0184: one replica held 1.5 req/s within the SLO, and D-0181's capacity had been read on two contended replicas.

The workflow is `.github/workflows/finops-guardrail.yml`, jobs 9 and 10. The cost was 0: GitHub-hosted runners only, no AWS resources.

## Runs

| Job | Run | Order | CPU |
|---|---|---|---|
| 9 | [46244618067](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46244618067) | nopolicy 1.5, 2.0, 2.5, 3.0; m4, m8, m12 at 3.0 | Xeon 6975P-C, 4 vCPU |
| 10 | [46244506184](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46244506184) | nopolicy 3.0, 2.5, 2.0, 1.5; m12, m8, m4 at 3.0 | Xeon 6975P-C, 4 vCPU |

Job 9 was stopped twice at the runner check before any measurement, on a CPU other than the Xeon 6975P-C (runs 46244506184 and 46244575670). It was run again alone. Run 46244506184 shows as failed for that reason only, and its job 10 succeeded.

Set-up:
- one replica, pinned to cores 0-1 by vLLM's binding;
- SLO fixed at T 0.9 s, P 0.13 s;
- budgets of 1 % for premium and 5 % for batch;
- the same `conv` window and seed, re-thinned per arm, each rep 1200 s long.

The responses were 200, or a 429 for batch from the guardrail. There were 0 restarts in 14 reps.

| Rate (req/s) | Arm | Good / requests (job 9 / 10) | Good tokens (9 / 10) | EUR per M good tokens | Premium budget (9 / 10) | Batch budget (9 / 10) | Premium TTFT p95 (9 / 10) |
|---|---|---|---|---|---|---|---|
| 1.5 | nopolicy | 1800 / 1799 of 1804 | 36306 / 36302 | 0.84 | **71 % / 89 %** | 0 / 0 % | 0.35 / 0.34 s |
| 2.0 | nopolicy | 2346 / 2352 of 2363 | 47594 / 47621 | 0.64 | 221 % / 124 % | 1 / 2 % | 0.40 / 0.39 s |
| 2.5 | nopolicy | 2979 / 2964 of 3000 | 61072 / 60940 | 0.50 | 195 % / 292 % | 3 / 9 % | 0.45 / 0.48 s |
| 3.0 | nopolicy | 3568 / 3536 of 3607 | 72987 / 72769 | 0.42 | 299 % / 525 % | 5 / 10 % | 0.49 / 0.57 s |
| 3.0 | guardrail m4 | 1807 / 1809 | 37553 / 37608 | 0.82 | 145 % / 163 % | 1425 / 1422 % (1174 / 1181 batch 429) | 0.65 / 0.61 s |
| 3.0 | guardrail m8 | 3408 / 3330 | 69044 / 67808 | 0.45 | 45 % / 127 % | 155 / 210 % (95 / 127 batch 429) | 0.43 / 0.48 s |
| 3.0 | guardrail m12 | **3592 / 3597** | **73222 / 73256** | **0.42** | **127 % / 72 %** | 1 / 2 % | 0.42 / 0.42 s |

## Rules and hypotheses

| | Job 9 | Job 10 | Verdict |
|---|---|---|---|
| C1 (highest rate below the first that misses a budget) | 1.5 req/s (2.0 misses premium) | 1.5 req/s (2.0 misses premium) | **1.5 req/s** |
| m\* at 3.0 req/s (next m adds < 5 %) | 12 | 12 | **12**, the top of the sweep |
| H7: C1 >= 2.0 req/s | 1.5 | 1.5 | **refuted** |
| H8: the ladder brackets capacity | 2.0 misses | 2.0 misses | holds |
| H9: m\* <= 8 | 12 | 12 | **refuted** |
| H4: restarts | 0 | 0 | not observed |

**Declaration, by the written rule:** the smaller C1 and the larger m\* of the two jobs. One replica of Qwen2.5-0.5B on 2 cores of Intel Xeon 6975P-C is declared at **1.5 req/s** at this SLO, with the guardrail's `maxConcurrency` at **12** per replica. This replaces D-0181's reading per replica, which was 4.

## What the numbers say

1. **The premium tail limits capacity, not throughput.**
   - Good tokens rise in proportion to the load up to 3.0 req/s: 36300 at 1.5 and about 73000 at 3.0.
   - 98-99 % of all requests are good even at 3.0 req/s.
   - What misses first is the premium tenant's 1 % budget. At 2.0 req/s it misses 1.2-2.2 % of its requests.
   - The throughput knee is above 3.0 req/s and was not reached.
   - C1 = 1.5 is the strict-budget answer. With a 1 % budget and about 710 premium requests per rep at 2.0 req/s, it is decided by 9 to 16 premium misses.
2. **The declared 4 was too low for one replica.**
   - At 3.0 req/s, m4 serves half the good tokens: 1174-1181 batch requests are shed. That repeats D-0176's 1.71 x, for the same reason.
   - m8 still sheds 95-127 batch requests.
   - m12 serves as much as no policy.
   - m\* = 12 is the top of the sweep, so the real knee is 12 or above.
3. **At m12 the guardrail protected premium at no throughput cost.**
   - At 3.0 req/s, m12 cut the premium budget burned from 299-525 % to 72-127 %, 2.4-7.3 x less.
   - Over all requests it served 0.3-0.7 % more good tokens than no policy, with batch at 1-2 % of its budget.
   - It is the first configuration in steps 9, 6, 6b and 6c where the router's priority gate protects premium.
   - The earlier failures (D-0176, D-0181 H3) were measured with caps of 1-4 per replica, or on two contended replicas.
   - This was not a pre-written hypothesis. It is a candidate for the next amendment, not a claim.
4. **The cost per good token falls as the load rises:** 0.84 EUR per M good tokens at 1.5 req/s, 0.42 at 3.0. Declaring capacity at the strict premium budget leaves half the replica's throughput unused. A guardrail that protects premium (point 3) is what would let a replica run above C1.

## What this does and does not show

- **It shows:**
  - one replica's capacity at this SLO and budget: 1.5 req/s;
  - a guardrail cap per replica of at least 12;
  - the premium tail, not throughput, binds first.
- **It does not show:**
  - the throughput knee (above 3.0 req/s);
  - the knee in m (12 or above);
  - other models, CPUs or GPUs.

  The bench also does not yet reserve cores with the kubelet's `static` CPU manager. The engine is pinned by vLLM's binding on an otherwise unchanged bench, as amendment 3 says.

## Next

- **Amendment 4, at zero cost:** the guardrail at m12 and m16 at 2.0, 2.5 and 3.0 req/s, against nopolicy. The hypothesis, written first: with the gate, C1 reaches at least 2.5 req/s.
- **Reserved cores:** after amendment 4, the bench and the manifests move to the `static` CPU manager with Guaranteed QoS.
- **Step 6b's KEDA threshold of 4:** revisit it against these numbers.
