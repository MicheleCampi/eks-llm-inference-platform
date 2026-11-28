# Experiment evidence: autoscaling at the measured capacity, KEDA on kind (2026-11-28)

The protocol and hypotheses are in [`experiments/autoscaling-knee/README.md`](../../experiments/autoscaling-knee/README.md),
written before any run. The workflow is `.github/workflows/autoscaling-knee.yml`.
The cost was 0: GitHub-hosted runners only, no AWS resources.

Stack:
- KEDA 2.21.0, prometheus trigger on requests in flight (running + waiting, 1 min average) per replica.
- Prometheus v3.15.0.
- vLLM v0.34.0 CPU, Qwen2.5-0.5B-Instruct at a pinned revision.
- llm-d-router v1.0.0 with flow control off.
- kind with Kubernetes 1.36.4.

The SLO is the fixed one from D-0181: T 0.9 s, P 0.13 s, budget 1 % of requests.

## Runs

| Job | Run | Order | CPU | L (Little, 0.35 req/s) |
|---|---|---|---|---|
| 1 | [46185224909](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46185224909) | static2, knee, little | Xeon 6975P-C, 4 vCPU | 0.21 |
| 2 | [46185168278](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46185168278) | little, knee, static2 | Xeon 6975P-C, 4 vCPU | 0.39 |

The first dispatch of job 1, in run 46185168278, stopped at the runner check before any measurement. That runner was an AMD EPYC 7763.

Each rep sent the same step load: 811 requests, 0.3 req/s for 0-300 s, 1.0 req/s for 300-900 s, 0.3 req/s for 900-1200 s. Every response was a 200 and there were no restarts.

| Rep | Max replicas | Threshold | Good / 811 | Budget (window) | low1 / high / low2 | Good tokens | Replica-s | EUR per M good tokens | High at 2 Ready | Asked to Ready |
|---|---|---|---|---|---|---|---|---|---|---|
| knee-1 | 2 | 4 | 809 | 25 % | 0 / 32 / 0 % | 16430 | 1191 | **1.85** | 0 % (never scaled) | n/a |
| little-1 | 2 | 0.21 | 578 | 2873 % | 241 / 3639 / 467 % | 12105 | 2357 | 4.96 | 100 % | 148 s |
| static2-1 | 2 fixed | n/a | 511 | 3699 % | 723 / 4638 / 561 % | 11150 | 2384 | 5.45 | 100 % | n/a |
| knee-2 | 2 | 4 | **811** | **0 %** | 0 / 0 / 0 % | 16442 | 1196 | **1.85** | 0 % (never scaled) | n/a |
| little-2 | 2 | 0.39 | 687 | 1529 % | 120 / 1948 / 187 % | 14836 | 2357 | 4.05 | 100 % | 131 s |
| static2-2 | 2 fixed | n/a | 710 | 1245 % | 120 / 1594 / 93 % | 15216 | 2394 | 4.01 | 100 % | n/a |

## Hypotheses, by the written rule

| # | Job 1 | Job 2 | Verdict |
|---|---|---|---|
| H1: knee under-scales (2 Ready < 50 % of high, high budget >= 2 x static2) | 0 % at 2; 32 % vs 4638 % | 0 % at 2; 0 % vs 1594 % | **refuted**: it never scaled, and it met the SLO better than static2 |
| H2: little tracks the step (2 Ready >= 70 %, budget <= 2 x static2) | 100 %; 2873 % vs 3699 % | 100 %; 1529 % vs 1245 % | holds, but against a baseline that itself misses the SLO 12-37 x |
| H3: little cheaper (EUR <= 0.9 x static2) | 4.96 vs 5.45 (0.91 x) | 4.05 vs 4.01 (1.01 x) | **refuted** |
| H4: little's second replica Ready <= 240 s after the step | 0 s | 3 s | holds **trivially**: little had already scaled before the step |

## What the numbers say

1. **The protocol's premise was false on this bench.** The protocol assumed one replica could not carry the high segment at 1.0 req/s. Both knee reps carried it on one replica: 0.25 % and 0 % of requests missed the SLO, against a 1 % budget. Requests in flight stayed below 4, so the knee threshold correctly never asked for a second replica. The step did not test scale-up reaction at all.
2. **The second replica made the SLO worse, not better.** With two replicas, static2 and little missed 12 to 37 times the budget. In every segment, including the low ones at 0.3 req/s, they did worse than one replica. With the same load and the same order rule, knee served the most good tokens at half the replica-seconds: 1.85 EUR per M good tokens, against 4.01-5.45 (2.2-2.9 x).
   - **Probable cause (not isolated): CPU contention.** The runner has 4 vCPU. Replica 0 is pinned to cores 0-1 and replica 1 to cores 2-3. With two replicas, every core belongs to a vLLM engine. Envoy, the EPP, Prometheus, KEDA and the load generator then compete with them.
   - **Second candidate, not excluded:** a prefix-cache split across the two replicas.
   - The run does not separate the two.
3. **Little's law gives a threshold far below capacity.** L was 0.21 and 0.39 requests in flight per replica, against a knee of 4. Little therefore scaled during low1, at 0.3 req/s, and never scaled down. It cost what static2 cost (2357 vs 2384-2394 replica-s). The measured cold start, from HPA ask to Ready, was 131-148 s. That number is the second CPU replica's model load, not a reaction to the step.
4. **Noise between jobs is large on the same CPU model.** static2 missed 1245 % in job 2 and 3699 % in job 1. That is a 3 x spread with the same load and seed, consistent with D-0181's calibration noise. Single-rep differences under 3 x are not findings.

## What this does and does not show

- **It shows:** scaling on in-flight requests at the measured knee (4) did not over-provision. Little's-law scaling did, at 2.2-2.9 x the cost per good token. On a 4-vCPU node, a second vLLM replica cannot add capacity; a replica has to come with its own CPU.
- **It does not show:**
  - scale-up reaction time under a load above one replica's capacity;
  - behaviour with node provisioning (Karpenter);
  - anything on GPUs.
- **Open question on step 6.** D-0181's capacity was calibrated with two replicas on the same 4 vCPU. If contention is the cause, its "per replica" knee is a two-replicas-on-shared-CPU knee. A one-replica calibration at the same load would settle it.

## Next

To test reaction to a load above capacity, the second replica must get its own CPU. There are two ways:
- a larger runner (at least 8 vCPU, with the control plane on its own cores);
- EKS, where KEDA scales and Karpenter adds a node.

Both cost money and need a budget estimate and approval. On kind, the 1-replica vs 2-replica calibration answers the open question at zero cost.
