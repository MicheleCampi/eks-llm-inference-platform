# Zero-downtime rollout on kind, amendment 4 (ROADMAP step 7): results 2026-12-02

Protocol: `experiments/canary-rollback/README.md`, amendment 4 (written and
pushed in `d560541` before these runs). Cost 0 (GitHub-hosted runners).

## Runs

| Run | Job | CPU | Calibration | Valid |
|---|---|---|---|---|
| [46814733614](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46814733614) | 1 | Intel Xeon Platinum 8573C, no AMX | none | stopped by the amendment 3 rule, run again |
| [46814733614](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46814733614) | 2 | AMD EPYC 9V74 | T 4.4 s, P 0.15 s, C 0.25 req/s, replay 0.15 req/s | yes |
| [46814825746](https://github.com/MicheleCampi/eks-llm-inference-platform/actions/runs/46814825746) | 1 | Intel Xeon 6975P-C (AMX) | T 1.0 s, P 0.17 s, C 2 req/s, replay 1.2 req/s | yes |

## Per rep (from the job logs)

| Job | Rep | Requests | Failed | Failed during rollout | Abort after Ready | v1 only after Ready | Min pods serving | Restarts |
|---|---|---|---|---|---|---|---|---|
| 1 | baseline-1-1 | 1438 | 20 (18 connection refused) | n/a | n/a | n/a | n/a | 3 |
| 1 | good-canary-1 | 1438 | 0 | 0 | 91.1 s (false rollback) | 201.0 s | 2 | 1 |
| 1 | bad-canary-1 | 1438 | 19 (all HTTP 200, no first token) | 17 | 91.5 s | 248.8 s | 1 | 3 |
| 1 | bad-rolling-1 | 1438 | 0 | 0 | n/a | n/a | 2 | 1 |
| 1 | baseline-1-2 | 1438 | 29 (26 connection refused) | n/a | n/a | n/a | n/a | 3 |
| 2 | baseline-2-1 | 194 | 0 | n/a | n/a | n/a | n/a | 0 |
| 2 | bad-rolling-2 | 194 | 0 | 0 | n/a | n/a | 2 | 0 |
| 2 | bad-canary-2 | 194 | 0 | 0 | no abort | n/a | 2 | 1 |
| 2 | good-canary-2 | 194 | 0 | 0 | no abort (promoted) | n/a | 2 | 1 |
| 2 | baseline-2-2 | 194 | 0 | n/a | n/a | n/a | n/a | 0 |

## Verdicts

| Hypothesis | Verdict | Evidence |
|---|---|---|
| H1 zero downtime | **refuted** | job 1 bad-canary 19 failed; every other arm rep 0 in both jobs |
| H2 automatic rollback | **refuted** (job 2) | job 1: abort 91.5 s, v1 only 248.8 s after Ready (holds); job 2 at 0.15 req/s v2-bad was not slow enough to fail the analysis (as amendment 3 saw at low load) |
| H3 bounded damage | holds | job 1: bad-canary 1655 points over baseline, bad-rolling 8256 (20 %); job 2: bad-canary below baseline, bad-rolling +125 points |
| H4 no false rollback | **refuted** | job 1 good-canary aborted at 91.1 s (analysis on T_b = 1.0 s with a surge pod sharing the node); job 2 promoted |
| H5 drain | **refuted** | job 1 bad-canary 17 failed during the rollout; 0 in good-canary and bad-rolling of both jobs |
| H6 restart cause | **holds** | every restart has a cause in its previous log or in dmesg (below) |

## What the records show

1. **Drain works where the queue fits the drain window, not beyond it.**
   Rolling updates and promotions lost 0 requests in both jobs (D-0174's job
   2 lost 230 and 6 in the same arms). The 19 failures of bad-canary-1 are
   all HTTP 200 streams that ended without a first token: requests queued on
   the aborted v2-bad pod (`--max-num-seqs 1`) that were still waiting when
   the 45 s `--shutdown-timeout` ran out. A bounded drain cannot empty the
   queue of a server that serves one request at a time under a burst; only a
   retry on another pod (router or client) saves them.
2. **The restarts are memory, not the rollout.** H6 names two forms:
   - a running v1 pod: the host's memory cgroup killed `VLLM::Worker`
     (anon RSS about 3.3 GB, plus about 0.9 GB API server and 0.6 GB engine
     core, over the 4750Mi limit) at 1.2 req/s; the container exits 1, or 137
     once, so the pod is rarely marked OOMKilled. This is the "exit code 1"
     restart D-0174 left unexplained, and the source of the baselines'
     connection refused;
   - a restarting or surge pod: `RuntimeError: Available memory on node 0
     (0.02-0.37/4.64 GiB) ... less than requested memory for kv (0.5 GiB)`
     at start-up, so it crash-loops while the node is under memory pressure.
   Three Guaranteed vLLM pods at 4750Mi fill a 15.6 GiB runner: the limit is
   below the peak under load, and there is no room to raise it while a surge
   pod exists.
3. **Static CPU manager and Guaranteed pods** (6e, now standard) remove CPU
   contention between pods, but not memory pressure: isolation has to cover
   memory as well.

## What this does not show

One valid rep per arm per job, two CPUs with an 8 x load difference: a
direction and named causes, not an interval. No router, no GPU, no EKS.
