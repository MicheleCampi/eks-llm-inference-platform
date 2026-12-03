# Zero-downtime rollout with the operator's own Deployment, on kind (amendment 6, ROADMAP step 7c): results 2026-12-03

Protocol: `experiments/canary-rollback/README.md`, amendment 6 (pushed in
`bc964f8` before this run). Cost 0 (GitHub-hosted runners). The operator is
vllm-coldstart-operator v0.18.0 (`ghcr.io/michelecampi/vllm-coldstart-operator:0.18.0`),
installed from its chart at the tag, measured as shipped.

## Run

[47046743484](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/47046743484),
both jobs on Intel Xeon 6975P-C (AMX), valid:

| Job | Calibration (on the operator's v1 pod) |
|---|---|
| 1 | T 1.1 s, P 0.17 s, C 1 req/s, replay 0.6 req/s, T_b 2.5 s |
| 2 | T 1.0 s, P 0.17 s, C 1 req/s, replay 0.6 req/s, T_b 1.0 s |

Every operator pod was **Burstable** with `Cpus_allowed_list: 0-3`: no
exclusive core, all four cores of the node shared with the control plane,
Prometheus and the other model pod (logged after every rep).

## Per rep (from the job logs)

| Rep | Requests | Failed | Good | Budget (span) | TTFT p95 | TPOT p95 | Surge pod Ready | All v2 | Restarts |
|---|---|---|---|---|---|---|---|---|---|
| baseline-1-1 / -1-2 | 724 / 724 | 0 / 0 | 717 / 718 | 100 % / 83 % | 0.57 / 0.53 s | 0.126 / 0.119 s | | | 0 / 0 |
| op-good-rolling-1 | 724 | 0 | 683 | 663 % | 0.61 s | 0.185 s | 81.5 s | 192.0 s | 0 |
| op-bad-rolling-1 | 724 | 0 | | 9652 % | | | 80.2 s | 191.0 s | 0 |
| baseline-2-1 / -2-2 | 724 / 724 | 0 / 0 | 718 / 718 | 83 % / 83 % | 0.53 / 0.53 s | 0.118 / 0.119 s | | | 0 / 0 |
| op-good-rolling-2 | 724 | 0 | 689 | 564 % | 0.58 s | 0.163 s | 80.4 s | 190.6 s | 0 |
| op-bad-rolling-2 | 724 | 0 | | 9668 % | | | 83.9 s | 195.1 s | 0 |

No retries and no 503 in any rep (the operator sets no admission cap; the
bad version queues instead).

## Verdicts

| Hypothesis | Verdict | Evidence |
|---|---|---|
| H9 operator drain | **holds** | 0 failed requests started while the operator's rollout moved pods, both arms, both jobs; the 110 s preStop drains without `--shutdown-timeout` |
| H10 operator good rollout | **refuted** | 0 failed requests, but span budget 663 % and 564 % against 1.5 x baseline 137 % and 124 % |
| H11 operator memory | **holds** | 0 restarts in 8 reps (6Gi, request = limit) |

## What the records show

1. **No request is lost.** The operator's rolling update of a good or a
   bad version loses 0 requests in both jobs: make-before-break plus a 110 s
   preStop is a drain, even with vLLM's `--shutdown-timeout` at 0.
2. **But a good rollout burns 5.6-6.6 x the baseline's budget, through
   TPOT.** TTFT stays inside its bucket (100 % and 95-100 % per pod), while
   TPOT p95 rises from 0.12 to 0.16-0.19 s, over P = 0.17 s: 41 and 35 bad
   requests against 6-7 in the baselines. The pods carry a CPU request and no limit,
   so the static CPU manager pins nothing; the stable pod and the surge pod
   (loading and warming the model, then serving) share the same four cores
   for about 190 s, until the old pod has finished its preStop. In
   amendment 5, with Guaranteed pods on exclusive cores, the same good
   rollout burned 100-133 % against a 100-116 % baseline, on the same CPU.
   This is the isolation rule of step 6e, missing in the operator.
3. **The canary's analysis would not have seen it.** It watches TTFT only
   (README, "SLO, analysis and measures"); the cost of this rollout is in
   decode speed.
4. **The bad version is the same story as the bench's bad-rolling without
   the valve:** 0 failed, about 100 x the baseline budget, all latency.

## Consequence for the operator (proposal, not done here)

vllm-coldstart-operator v0.19.0, in its own repository, with a test and an
ADR: on CPU serving pods, an option for CPU limit = request (Guaranteed QoS,
exclusive cores under the static CPU manager) next to today's request-only
default, whose reason (a limit throttles the tokenizer) holds for
fractional CPU but not for whole cores; and `--shutdown-timeout` set from
the grace period, so the drain does not depend on the preStop alone. Then
this amendment's arms run again against v0.19.0.

## What this does not show

One stable pod and its surge pod on one kind node, one CPU type, two jobs:
a direction with a named cause, not an interval. No router, no GPU, no EKS.
The TPOT cause is the shared cores by elimination (memory, restarts and
failures are ruled out; amendment 5 differs only in pinning and drain
flags); a per-core profile was not taken.
