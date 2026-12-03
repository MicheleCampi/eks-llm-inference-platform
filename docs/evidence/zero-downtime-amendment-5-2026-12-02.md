# Zero-downtime rollout on kind, amendment 5 (ROADMAP step 7, second part): results 2026-12-02

Protocol: `experiments/canary-rollback/README.md`, amendment 5 (pushed in
`69c0242` before these runs). Cost 0 (GitHub-hosted runners). Previous
amendment: `zero-downtime-2026-12-02.md`.

## Runs

| Run | Job | CPU | Calibration | Valid |
|---|---|---|---|---|
| [46934806536](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46934806536) | 1 | AMD EPYC 9V74 | T 4.3 s, P 0.14 s, C 0.188 req/s, replay 0.113 req/s | yes |
| [46934806536](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46934806536) | 2 | AMD EPYC 9V74 | T 5.1 s, P 0.16 s, C 0.125 req/s, replay 0.075 req/s | yes |
| [46956953251](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46956953251) | 1 | Intel Xeon 6975P-C (AMX) | T 1.0 s, P 0.18 s, C 1 req/s, replay 0.6 req/s | yes |
| [46956953251](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46956953251) | 2 | AMD EPYC 7763, no AVX-512 | none | stopped by the runner gate (amendment 1), run again |
| [46957061134](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46957061134) | 2 | Intel Xeon 6975P-C (AMX) | T 1.0 s, P 0.17 s, C 1 req/s, replay 0.6 req/s | yes |

The first run landed both jobs on AMD at low load, where amendment 4 had
lost nothing either; the run was dispatched again, unchanged, to reach the
load at which amendment 4 lost requests. Every run is published. Per pod the
Intel load (0.6 req/s on one stable pod) is the same as amendment 4's
(1.2 req/s on two).

## Per rep (from the job logs)

| CPU | Rep | Requests | Failed | Retried | 503 seen | Lost after 200 | Budget (span) | Abort after Ready | v1 only after Ready | All v2 | Restarts |
|---|---|---|---|---|---|---|---|---|---|---|---|
| Intel | baseline-1-1 / -1-2 | 724 / 724 | 0 / 0 | 0 / 0 | 0 / 0 | 0 / 0 | 100 % / 100 % | | | | 0 / 0 |
| Intel | good-canary-1 | 724 | 0 | 0 | 0 | 0 | 100 % | no abort | | 338.2 s | 0 |
| Intel | bad-canary-1 | 724 | 0 | 0 | 0 | 0 | 199 % | 90.0 s | 103.2 s | | 0 |
| Intel | bad-rolling-1 | 724 | 65 | 113 | 266 | 0 | 8524 % | | | 69.7 s | 0 |
| Intel | baseline-2-1 / -2-2 | 724 / 724 | 0 / 0 | 0 / 0 | 0 / 0 | 0 / 0 | 133 % / 100 % | | | | 0 / 0 |
| Intel | good-canary-2 | 724 | 0 | 0 | 0 | 0 | 133 % | no abort | | 339.9 s | 0 |
| Intel | bad-canary-2 | 724 | 0 | 0 | 0 | 0 | 199 % | 90.7 s | 103.7 s | | 0 |
| Intel | bad-rolling-2 | 724 | 49 | 94 | 215 | 0 | 7960 % | | | 69.9 s | 0 |
| AMD | baselines job 1 / job 2 | 155 / 106 | 0 | 0 | 0 | 0 | 476-556 % / 241 % | | | | 0 |
| AMD | good-canary-1 / -2 | 155 / 106 | 0 / 0 | 0 | 0 | 0 | 238 % / 241 % | no abort | | 354.6 / 354.3 s | 0 |
| AMD | bad-canary-1 | 155 | 0 | 0 | 0 | 0 | 397 % | 90.9 s | 106.0 s | | 0 |
| AMD | bad-canary-2 | 106 | 0 | 0 | 0 | 0 | 0 % | no abort (promoted) | | 349.4 s | 0 |
| AMD | bad-rolling-1 / -2 | 155 / 106 | 0 / 0 | 0 | 0 | 0 | 397 % / 0 % | | | 84.9 / 79.7 s | 0 |

Budget is the error budget burned from the rollout start to the end of the
replay (99 % objective). The bad-rolling failures are all HTTP 503 "The
engine is currently busy" after the two retries: the bad version serving
alone, after the rollout ended (H5 counts 0 while pods moved).

## Verdicts (the two Intel jobs, where the bad version is bad; AMD in brackets)

| Hypothesis | Verdict | Evidence |
|---|---|---|
| H1 zero downtime | **refuted, by bad-rolling only** | 65 and 49 failed in bad-rolling; 0 in every canary rep (AMD: 0 everywhere) |
| H2 automatic rollback | **holds** | abort 90.0 and 90.7 s, v1 only 103.2 and 103.7 s after canary Ready (AMD job 2: v2-bad not slow at 0.075 req/s, promoted, as in amendments 3 and 4) |
| H3 bounded damage | **holds** | bad-canary 100 and 83 budget points over baseline, bad-rolling 8425 and 7844 (1.2 % and 1.1 %) (AMD: refuted, the bad version is not bad there) |
| H4 no false rollback | **holds** | good-canary promoted in both jobs, span budget 100 % and 133 % vs 1.5 x baseline 149 % and 174 % (amendment 4 had a false rollback on this CPU) |
| H5 drain | **holds** | 0 failed requests started while the rollout moved pods, every rep of every arm, both CPUs |
| H6 restart cause | not exercised | no restarts |
| H7 memory | **holds** | 0 restarts in 20 reps on two CPUs, baselines included (amendment 4: 1-3 per rep) |
| H8 bounded drain | **holds** | 0 requests lost after HTTP 200 in the four bad-canary reps (amendment 4: 17) |

## What the records show

1. **On kind, the canary path is zero downtime under this load.** A good
   version is promoted and a bad one is stopped by the SLO analysis in about
   90 s, each with 0 failed requests and 0 restarts, in two jobs on the CPU
   where amendment 4 lost 17. The causes were the two that amendment 4
   named: memory (fixed by sizing pods above the measured peak and counting
   the surge pod in the node's capacity) and the drain window (no request
   is lost after HTTP 200).
2. **The engine's own admission cap was not what saved the abort.** The
   valve (`--max-num-queued-reqs 8`) and the retries never fired in a canary
   or baseline rep: at 0.6 req/s per pod the bad canary's queue stayed
   inside the 45 s drain. What changed from amendment 4 is that the pods no
   longer restart, so no queue builds behind a crash-looping pod. The valve
   is proven only where a bad version serves all traffic.
3. **A rolling update of a bad version now fails loudly, not slowly.** In
   bad-rolling the valve rejected 266 and 215 attempts with 503 before the
   stream started; the SDK-default retries rescued 48 and 45 requests and 65
   and 49 still failed. In amendment 4 the same arm had 0 failed requests and
   the damage was hidden in queue latency. A declared 503 is what a client,
   a load balancer or an alert can act on; it is still the bad version's
   damage, and the canary is what prevents it (H3: about 1 % of the rolling
   update's budget).
4. **Low load hides a bad version.** On AMD at 0.075 req/s v2-bad was not
   slower than the SLO and was promoted (job 2), as in amendments 3 and 4: an
   SLO analysis can only stop a regression that the traffic exposes.

## What this does not show

One stable pod plus a surge pod on one kind node: no node failure, no
multi-replica spread, no router, no GPU, no EKS. Two valid Intel jobs and two
AMD jobs: a direction with named causes, not an interval. The admission cap
was not exercised on a canary. The operator (vllm-coldstart-operator v0.18.0)
does not yet set `--shutdown-timeout` or `--max-num-queued-reqs`: that is
ROADMAP step 7c.
