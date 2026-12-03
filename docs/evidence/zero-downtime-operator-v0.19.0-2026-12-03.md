# Zero-downtime rollout with the operator v0.19.0 and exclusive cores, on kind (amendment 7, ROADMAP step 7c): results 2026-12-03

Protocol: `experiments/canary-rollback/README.md`, amendment 7 (pushed in
`38fb939` before run 1; the per-pod logging for H13 pushed in `7a851ae`
before run 2). Cost 0 (GitHub-hosted runners). The operator is
vllm-coldstart-operator v0.19.0 (`ghcr.io/michelecampi/vllm-coldstart-operator:0.19.0`,
digest `sha256:0009e18c…6cd3`, SLSA provenance attested), installed from its
chart at the tag, with `cpuPolicy: Exclusive` (ADR-0029). The only change from
amendment 6 (`docs/evidence/zero-downtime-operator-2026-12-03.md`).

## Runs

All four jobs on Intel Xeon 6975P-C (AVX-512, AMX), valid. Job 2 of run 1
was re-run alone three times before it landed on a valid runner (AMD without
AVX-512, a kind download 403, Intel without AMX: excluded by the rules).

| Run | Job | Calibration (on the operator's v1 pod) |
|---|---|---|
| 1: [47167114070](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/47167114070) | 1 | T 1.1 s, P 0.18 s, C 1.5 req/s, replay 0.9 req/s, T_b 2.5 s |
| 1: [47167536296](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/47167536296) | 2 | T 1.1 s, P 0.18 s, C 1 req/s, replay 0.6 req/s, T_b 2.5 s |
| 2: [47188855759](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/47188855759) | 1 | T 1.2 s, P 0.18 s, C 1.5 req/s, replay 0.9 req/s, T_b 2.5 s |
| 2: same run | 2 | T 1.0 s, P 0.17 s, C 0.75 req/s, replay 0.45 req/s, T_b 1.0 s |

## Per rep (from the job logs)

| Run / rep | Requests | Failed | Good | Budget (span) | TTFT p95 | TPOT p95 | Surge pod Ready | All v2 | Restarts |
|---|---|---|---|---|---|---|---|---|---|
| 1 baseline-1-1 / -1-2 | 1081 / 1081 | 0 / 0 | 1060 / 1062 | 221 % / 199 % | 0.59 / 0.58 s | 0.143 / 0.139 s | | | 0 / 0 |
| 1 op-good-rolling-1 | 1081 | 0 | 1065 | **166 %** | 0.58 s | 0.141 s | 55.2 s | 168.5 s | 0 |
| 1 op-bad-rolling-1 | 1081 | 0 | 216 | 9547 % | | | 53.7 s | 169.4 s | 0 |
| 1 baseline-2-1 / -2-2 | 724 / 724 | 0 / 0 | 716 / 718 | 116 % / 83 % | 0.57 / 0.55 s | 0.130 / 0.126 s | | | 0 / 0 |
| 1 op-good-rolling-2 | 724 | 0 | 719 | **66 %** | 0.56 s | 0.123 s | 55.1 s | 168.2 s | 0 |
| 1 op-bad-rolling-2 | 724 | 0 | 149 | 9519 % | | | 54.9 s | 168.2 s | 0 |
| 2 baseline-1-1 / -1-2 | 1081 / 1081 | 0 / 0 | 1062 / 1068 | 210 % / 143 % | 0.60 / 0.56 s | 0.144 / 0.136 s | | | 0 / 0 |
| 2 op-good-rolling-1 | 1081 | 0 | 1067 | **155 %** | 0.58 s | 0.136 s | 55.1 s | 168.3 s | 0 |
| 2 op-bad-rolling-1 | 1081 | 0 | 218 | 9536 % | | | 53.5 s | 169.0 s | 0 |
| 2 baseline-2-1 / -2-2 | 552 / 552 | 0 / 0 | 548 / 548 | 66 % / 66 % | 0.56 / 0.56 s | 0.111 / 0.109 s | | | 0 / 0 |
| 2 op-good-rolling-2 | 552 | 0 | 548 | **66 %** | 0.56 s | 0.112 s | 48.3 s | 163.3 s | 0 |
| 2 op-bad-rolling-2 | 552 | 0 | 287 | 5764 % | | | 54.5 s | 167.5 s | 0 |

No retries and no 503 in any rep.

## Cores (H13, run 2)

Every model pod, logged once while it ran during the rep: QoS `Guaranteed`;
the stable (v1) pod on `Cpus_allowed_list: 2`, the surge (v2) pod on
`Cpus_allowed_list: 1`, in all four rollout reps of run 2; arguments carry
`--shutdown-timeout 5`. Run 1 logged the stable pods only (all `Guaranteed`,
core 2), which is why run 2 exists.

## Verdicts

| Hypothesis | Verdict | Evidence |
|---|---|---|
| H12 operator good rollout, exclusive cores | **holds** | 0 failed; span budget 166 %, 66 %, 155 %, 66 % against 1.5 x baseline 315 %, 149 %, 265 %, 98 %; at or under the job's own baseline every time |
| H9 operator drain | **holds** | 0 failed requests started while the rollout moved pods, both arms, 4 jobs |
| H11 operator memory | **holds** | 0 restarts in 16 reps |
| H13 isolation is real | **holds** (run 2) | Guaranteed pods, stable on core 2, surge on core 1, never shared |

## What the records show

1. **The gap D-0193 named is closed.** With v0.18.0 (Burstable, all four
   cores shared) a good rollout burned 5.6-6.6 x its baseline's budget
   through TPOT. With v0.19.0 and `cpuPolicy: Exclusive` it burns 0.75-1.0 x
   the baseline's, and TPOT p95 during the rollout stays at the baseline's
   (0.112-0.141 s against 0.109-0.144 s), under P.
2. **Zero downtime still holds.** 0 failed requests in 16 reps, the drain
   now backed by vLLM's own `--shutdown-timeout 5` inside the 120 s grace.
3. **The bad version is unchanged:** 0 failed, 58-95 x the baseline budget,
   all latency. The operator's rolling update has no analysis; that is the
   canary's job (amendments 1-5), not this fix.

## What this does not show

One stable pod and its surge pod on one kind node, one CPU type, four jobs:
a consistent direction with a named mechanism, not an interval. No router,
no GPU, no EKS. Exclusive cores cost a whole core per pod and need the
kubelet's static CPU manager policy; without it the pods are Guaranteed
but not pinned (ADR-0029).
