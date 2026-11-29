# Experiment evidence: one vLLM replica against two at the fixed SLO, on kind (2026-11-29)

The protocol and hypotheses are in [`experiments/capacity-knee/README.md`](../../experiments/capacity-knee/README.md), amendment 2, written before any run. It follows D-0183: in step 6b, on the 4-CPU runner, a second vLLM replica made the SLO worse.

The workflow is `.github/workflows/finops-guardrail.yml`, jobs 7 and 8. The cost was 0: GitHub-hosted runners only, no AWS resources.

## Runs

| Job | Run | Order | CPU |
|---|---|---|---|
| 7 | [46194632853](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46194632853) | r2, r1, r1/m4, r1/m8, r1, r2 | Xeon 6975P-C, 4 vCPU |
| 8 | [46194759208](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46194759208) | r1, r2, r1/m8, r1/m4, r2, r1 | Xeon 6975P-C, 4 vCPU |

Job 8 was stopped twice at the runner check before any measurement, on a CPU other than the Xeon 6975P-C (runs 46194632853 and 46194710287). It was run again alone.

Set-up:
- SLO fixed at T 0.9 s and P 0.13 s;
- the replay is 1.5 req/s (1804 requests: 560 premium, 1244 batch);
- replica 0 is pinned to cores 0-1. With one replica, cores 2-3 are left to Envoy, the EPP, the load generator and kind.

Every response was a 200, except one batch 429 at r1/m4 in job 8. There were 0 restarts.

| Rep | Replicas | Arm | Good / 1804 | Good tokens | EUR per M good tokens | Premium budget | Premium TTFT p95 | Batch queue p95 |
|---|---|---|---|---|---|---|---|---|
| r1-nopolicy-7-1 / 7-2 | 1 | nopolicy | 1801 / 1800 | 36308 / 36306 | **0.84** | **54 % / 71 %** | 0.33 s | n/a |
| r1-m4-7-1 | 1 | guardrail m4 | 1801 | 36235 | 0.85 | 54 % | 0.34 s | 4.2 s |
| r1-m8-7-1 | 1 | guardrail m8 | 1801 | 36310 | 0.84 | 54 % | 0.33 s | 0.45 s |
| r2-nopolicy-7-1 / 7-2 | 2 | nopolicy | 1537 / 1670 | 31301 / 34287 | 1.97 / 1.79 | 4357 % / 2143 % | 1.05 / 0.98 s | n/a |
| r1-nopolicy-8-1 / 8-2 | 1 | nopolicy | 1798 / 1799 | 36294 / 36302 | **0.84** | **107 % / 89 %** | 0.39 / 0.35 s | n/a |
| r1-m4-8-1 | 1 | guardrail m4 | 1796 | 36129 | 0.85 | 54 % | 0.37 s | 4.7 s |
| r1-m8-8-1 | 1 | guardrail m8 | 1799 | 36298 | 0.84 | 89 % | 0.39 s | 0.69 s |
| r2-nopolicy-8-1 / 8-2 | 2 | nopolicy | 1537 / 1563 | 31855 / 32119 | 1.93 / 1.92 | 4196 % / 3946 % | 1.14 / 1.00 s | n/a |

The price is per replica, 0.1067 USD per replica-hour.

## Hypotheses, by the written rule

| # | Job 7 | Job 8 | Verdict |
|---|---|---|---|
| H5: good tokens on 1 replica >= 0.6 x on 2 | 36307 vs 32794 (1.11 x) | 36298 vs 31987 (1.13 x) | **holds, and beyond what was written**: one replica serves more than two |
| H6: on 1 replica, m4 >= 0.9 x nopolicy and m8 < 1.05 x m4 | 36235 vs 36307; 36310 vs 36235 | 36129 vs 36298; 36298 vs 36129 | holds, but **uninformative**: see 2 below |
| H4: restarts | 0 | 0 | not observed |

## What the numbers say

1. **The amendment's premise was false for one replica.** The amendment assumed both configurations would be saturated at 1.5 req/s. One replica was not:
   - it served 1796-1801 of 1804 requests within the SLO;
   - its premium budget was 54-107 %, at or under the limit;
   - its premium TTFT p95 was 0.33-0.39 s.

   Two replicas, at the same load, missed 21-44 times the premium budget, with a TTFT p95 of 0.98-1.14 s. Good tokens therefore do not read capacity for one replica, only a lower bound: **one replica's capacity at this SLO is at least 1.5 req/s.**
2. **H6 says nothing about the knee.** Below capacity, throughput is flat whatever the cap is. The cap still shows: at m4, batch waits 4.2-4.7 s at p95, against 0.45-0.69 s at m8. That is within the batch SLO (10 x T), but it is cost the cap adds when it is not needed.
3. **D-0181's capacity was measured on a contended configuration.** It was calibrated with two replicas on these 4 vCPU. Its C = 1.0 req/s "for 2 replicas", and the knee "per replica" read from it, describe two engines competing for the cores with the router and the load generator. They do not describe one replica. D-0181's measurements stand. Its reading "per replica" does not.
4. **The second replica's harm is reproduced, with the same load and order rule, in 4 of 4 reps.** It has now been seen in two experiments (D-0183 and this one). CPU contention is the probable cause. A prefix-cache split between two replicas is still not excluded, because the run does not separate the two.
5. **The calibration step still runs on two replicas.** Its measured C was 0.5 req/s in both jobs, kept for the record only. The SLO and load are fixed.

## What this does and does not show

- **It shows:**
  - on a 4-vCPU node, one vLLM CPU replica of 2 cores serves 1.5 req/s within the SLO;
  - two replicas on the same node serve 10-12 % fewer good tokens at 2.1-2.3 x the cost per good token.
- **The platform rule that follows:** a vLLM CPU replica needs reserved cores, and the other pods must have cores of their own. The Kubernetes standard is the kubelet static CPU manager policy with Guaranteed QoS pods. Packing replicas onto every core of a node is a false saving.
- **It does not show:**
  - one replica's real capacity or knee, only that it is at or above 1.5 req/s;
  - anything on GPUs, other models or other CPUs.

## Next

A load ladder on one replica would find its capacity and knee at this SLO, at zero cost: 1.5, 2.0, 2.5 and 3.0 req/s, with the guardrail at m4, m8 and m12 where it binds. Its result re-declares D-0181's capacity per replica.
