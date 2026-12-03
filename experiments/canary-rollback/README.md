# Zero-downtime model rollout: canary with automatic rollback on the SLO, on kind

Written 2026-11-27, before any code or run. Results go to
`docs/evidence/canary-rollback-<date>.md`; this file is not edited to fit them.
Any change after the first run is a dated amendment at the end. Tool choice:
[ADR 0003](../../docs/adr/0003-canary-rollout-tool.md).

## Question

"How do you ship a new model or vLLM version without downtime, and what
happens when the new version is bad?" Under the replayed production-shaped
traffic of `experiments/trace-replay` (ROADMAP step 7):

1. Does the rollout drop requests (zero downtime), for a good and a bad
   version?
2. Does a canary with analysis on the SLO stop a bad version by itself, and
   how fast?
3. How much error budget does that save, compared with the rolling update
   the platform's own operator does today (`maxSurge 1`, `maxUnavailable 0`,
   no analysis: vllm-coldstart-operator v0.18.0, `src/main.rs`)?
4. Does the analysis leave a good version alone (no false rollback)?

## Set-up

- One kind node on a GitHub-hosted runner (4 CPUs), kubelet with the
  **static CPU manager policy**: every vLLM pod is Guaranteed QoS with
  **1 exclusive core**, so the 2 stable pods and the 1 surge pod of a
  rollout never share a core. The policy keeps the fourth core as the shared
  pool, where the control plane, Prometheus, the rollout controller and the
  replayer run (they request no CPU, so that 3 exclusive cores fit).
- vLLM CPU v0.34.0, Qwen2.5-0.5B-Instruct at the pinned commit
  (`../prefix-routing/versions.env`), `--max-model-len 2048`, default KV cache,
  2 replicas behind a ClusterIP Service (kube-proxy). No router: this
  experiment is about the rollout, and step 7 showed the router does not help
  unique prompts.
- **Argo Rollouts v1.10.2** (latest release, read 2026-11-27), canary
  without a traffic router: the split is the ratio of pods behind the
  Service. **Prometheus v3.16.0** scrapes every vLLM pod's `/metrics` every
  10 s.
- Readiness on `/health`; `terminationGracePeriodSeconds` 60 and a `preStop`
  sleep of 10 s, so that a pod leaves the Service endpoints before vLLM stops.
  The same values in every arm.
- Traffic: the conv window of `experiments/trace-replay` (same pinned CSV,
  same scaling rules), replayed open loop at 0.6 x C, with C measured on the
  same runner at the start of the job.

## Versions under test

- **v1 (stable):** the set-up above.
- **v2-good:** v1 with one environment variable changed in the pod template
  (`MODEL_REVISION_LABEL=v2`). A new revision, the same server: it tests the
  rollout mechanics, not a better model.
- **v2-bad:** v1 with `--max-num-seqs 1`, one wrong value in a values file:
  the server answers every request, one at a time, so under a burst the queue
  and TTFT grow. A realistic regression that a health check does not see.

## Arms

Every arm is one job on its own runner; each job measures its own baseline,
so arms are compared through their ratio to it, never across runners with
different CPUs (step 7: the CPU changed the calibrated SLO 6 x).

| Arm | Workload | New version | Strategy |
|---|---|---|---|
| `good-canary` | Argo Rollout | v2-good | canary with analysis |
| `bad-canary` | Argo Rollout | v2-bad | canary with analysis |
| `bad-rolling` | Deployment | v2-bad | RollingUpdate `maxSurge 1`, `maxUnavailable 0` (the operator's) |

Canary steps (fixed here): `setWeight: 50` (1 of 2 pods on the new version,
after a surge pod is Ready; same surge settings as the Deployment), then an
**analysis step**: 8 measurements every 30 s, the first 60 s after the step
starts (so that the canary pod has served requests), then `setWeight: 100`.
A failed analysis aborts the rollout: Argo Rollouts scales the canary to 0
and the stable pods back to 2.

Sequence in each job: calibrate (T, P, C as in step 7), then **baseline**
(replay, no rollout), **arm rep 1**, **arm rep 2**, **baseline**. In an arm
rep the rollout is started 240 s into the 20-minute replay, before the
busiest minute (the window is centred on it); between reps the workload is
reset to v1 and every pod is Ready again.

## SLO, analysis and measures (fixed here)

- **SLI and objective:** as step 7. A request is good if it completes
  without error, TTFT <= T and TPOT <= P; objective 99 %; T = 2 x TTFT p95 and
  P = 2 x TPOT p95 of a closed-loop run on v1.
- **Analysis (Argo Rollouts AnalysisTemplate, Prometheus provider):** the
  fraction of the **canary pods'** requests with TTFT at or under T_b, over
  the last 2 minutes, from vLLM's own histogram
  (`vllm:time_to_first_token_seconds`); T_b is the smallest bucket boundary
  of that histogram at or above T, read from `/metrics` and written in the
  report. Measured every 30 s. **Success:** the fraction is at least
  **0.856**, a burn rate of at most 14.4 x on a 99 % objective (the
  fast-burn paging threshold of the Google SRE workbook). **Abort:** 2
  failed measurements (`failureLimit: 1`); no data is a failed measurement.
  TPOT is in the client SLI but not in the analysis: the server histogram
  of time per output token has no boundary matched to P on every runner, and
  the bad version fails on TTFT first. Said here so that it is not found later.
- **Measures:** requests failed (HTTP error or connection error); error
  budget burned over the whole replay and over the span from rollout start to
  the end of the replay; time from rollout start to the canary pod Ready, to
  the abort, and to the stable version serving alone again (bad-canary) or to
  100 % new version (others), from the Rollout's and Deployment's status.

## Hypotheses

| # | Hypothesis | Arms |
|---|---|---|
| H1 | zero downtime: 0 failed requests in every rep of every arm, rollback included | all |
| H2 | automatic rollback: bad-canary aborts within 5 minutes of the canary pod becoming Ready, and only v1 pods serve again within 7 minutes of it, in both reps, without a person | bad-canary |
| H3 | bounded damage: from rollout start to the end of the replay, bad-canary burns at most half the error budget that bad-rolling burns over the same span, both taken as the excess over their own job's baseline (same span) | bad-canary vs bad-rolling |
| H4 | no false rollback: good-canary is promoted in both reps, and its budget burned over the span is at most 1.5 x its baseline's | good-canary |

A refuted hypothesis is published as refuted.

## What this does not show

- A GPU rollout or a real new model: the regression is a configuration
  value, and v2-good is the same server.
- Rollout of the platform's operator-managed services: the experiment uses
  an Argo Rollout and a Deployment directly. How the operator hands its
  Deployment to Argo Rollouts is in ADR 0003, Consequences.
- Low-traffic analysis: at about 0.1 req/s on the canary pod a 2-minute
  window holds about a dozen requests; the threshold is a burn rate, not a
  statistical test.
- An upgrade of Kubernetes or EKS itself: that is the live part of ROADMAP
  step 8, separately budgeted.

## Amendments

1. **2026-11-27, before any valid run, set-up only.** With 1 core and a
   4 GiB limit per pod, vLLM did not start: after `torch.compile` warm-up,
   0.74 of 4.64 GiB was left for the 1 GiB KV cache (`ValueError` in
   `determine_available_memory`; one pod OOMKilled), in run 45969472715.
   Three Guaranteed pods must fit a 15.6 GiB runner node, so the pods now run
   with `--enforce-eager` (no compile, less memory), a 512 MiB KV cache
   (`--kv-cache-memory-bytes`; about 40,000 tokens, against 2048 per request:
   in eager mode the three vLLM processes of a pod still reached the limit with
   1 GiB, run 45971594674) and a 4750Mi limit, and,
   since eager mode pays its warm-up on the first request, the startup probe
   is one real 16-token completion (Ready means warm, as
   vllm-coldstart-operator v0.17.0 does). Identical in v1, v2-good and
   v2-bad, and T, P and C are measured on this set-up. The vLLM binding now
   reads the process's CPU affinity. Rules, thresholds and hypotheses are
   unchanged.
2. **2026-11-27, after run 1, set-up and sequence only.** Run 1
   (run 45972564757, head `7fdee8d`, one job per arm as written above) is
   kept and published as run 1. It showed that the three jobs landed on
   different CPUs and calibrated different loads: bad-rolling on an AMD EPYC
   9V45 (T 2.1 s, replay 0.225 req/s), bad-canary and good-canary on an Intel
   Xeon 6975P-C (replay 1.8 and 0.9 req/s). H3 compares bad-canary with
   bad-rolling, and the ratio to each job's own baseline does not remove a
   change of load by 8 x, so H3 could not be judged. From run 2:
   - **Sequence.** Two jobs. Each runs every arm on the same runner after one
     calibration: baseline, good-canary, bad-canary, bad-rolling, baseline
     (job 1), and the reverse order of the arms (job 2), so that an arm is not
     always measured at the same point of the job. Each arm has one rep per
     job, two reps in all, as before; each job's baseline is the median of
     its two baselines.
   - **H3 inside one job.** bad-canary and bad-rolling are compared in the
     same job, against the same baselines; H3 holds if it holds in both
     jobs. H1, H2 and H4 and every threshold are unchanged.
   - **More recording, no new rule.** The watcher records container
     restarts, and after every rep the per-pod, per-minute request count and
     fraction with TTFT at or under T_b are read from Prometheus. Run 1 had
     failed requests in baselines too (4 and 37, 30 of them connection
     refused, cause not identified): these records are there to find the
     cause, not to exclude requests. Every failed request still counts.
3. **2026-11-27, after run 2, runner rule and recording only.** In run 2
   (head `d90d6b7`), job 2 (run 45987679316, Intel Xeon 6975P-C) ran as
   planned. Job 1 (run 45987792601) landed on an Intel Xeon Platinum 8573C
   whose VM exposes AVX-512 but not AMX: one request at a time had a TTFT p95
   of 13.4 s (1.1 s on the 6975P-C), the calibration gave C = 0.094 req/s
   and T = 26.8 s, and each 20-minute replay held 81 requests. At 0.06 req/s
   a server that takes one request at a time is not overloaded, so v2-bad
   was not bad there and the analysis passed it. Job 1 is published in full
   with its own verdicts. From now on a job on an **Intel runner without
   AMX** (`amx_tile` absent) stops before the set-up, like a runner without
   AVX-512, and is run again; job 1 is run again under this rule and that
   rerun is the second rep. AMD runners are unchanged (run 1's bad-rolling
   job ran on one). After each rep the job log also lists every restarted
   model container with its last termination reason, the OOM and probe
   events, and the host's OOM kills: in run 2, job 2, the v1 pods restarted
   in both baselines (3 and 2 restarts, 40 and 32 failed requests), and the
   cause has to be read, not guessed. Hypotheses and thresholds are
   unchanged.
4. **2026-12-02, before any run under it: ROADMAP step 7 (zero downtime,
   platform-notes D-0187), set-up and recording only.** D-0174 refuted H1 with
   two named causes. This amendment removes the first and records the second;
   it is written before any run with it.
   - **Drain on SIGTERM.** vLLM v0.34.0 aborts every in-flight request when it
     gets SIGTERM unless `--shutdown-timeout` is above 0 (default 0:
     `vllm/config/vllm.py`, `vllm/entrypoints/cli/serve.py` at v0.34.0; the
     same gap was fixed in llm-d-router's GPU examples on 2026-11-29, #4678).
     Run 1's failures were requests queued on the canary pod killed by the
     abort. Every pod, in v1, v2-good and v2-bad, now runs with
     `--shutdown-timeout 45`: preStop 10 s + 45 s < grace 60 s.
   - **Restart cause.** After every rep the job log also carries, for every
     restarted model container, the error lines and the last lines of its
     previous log (`kubectl logs --previous`), next to the exit code that
     amendment 3 already records.
   - **Core isolation is the standard, not a variable** (6e folded into step
     7 by D-0187): static CPU manager, Guaranteed pods, 1 exclusive core each,
     as since 2026-11-27.
   - **Pre-registered for this amendment.** H1 to H4 and every threshold are
     unchanged and judged again. Two more, judged on the same runs:
     - **H5 (drain).** 0 failed requests started while the rollout moves
       pods, from its start to its end (only v1 serving again after an
       abort, or all v2), in every rep of every arm (`report.py`). Refuted by
       one.
     - **H6 (restart cause).** If a v1 container restarts, its previous log
       names the cause (an error line before exit). Holds if every restart
       has one; a restart with no error line is reported as unexplained, not
       guessed.
   Outcome reported either way; a refuted H1 with H5 holding means the
   remaining failures are not the rollout's.
5. **2026-12-02, after the runs of amendment 4 and before any run under this
   one: ROADMAP step 7, second part (platform-notes D-0191), set-up, client
   and two hypotheses.** Amendment 4's evidence
   (`docs/evidence/zero-downtime-2026-12-02.md`) left two named causes. This
   amendment acts on both, with standard mechanisms only.
   - **Memory isolation.** Every restart was memory: `VLLM::Worker` peaked
     above the 4750Mi limit under load, and a surge or restarting pod could
     not allocate its KV cache while three pods filled the 15.6 GiB runner.
     A limit under the measured peak cannot be raised while three pods must
     fit, so the bench now runs **1 stable replica plus the surge pod**
     (`maxSurge 1`, `maxUnavailable 0`, as the operator does), each
     Guaranteed at **6Gi**: two pods take 12 GiB, the rest stays for the
     control plane, Prometheus, Argo Rollouts and the replayer. The rollout
     never has fewer serving pods than the stable count (make before break).
     One replica on a small node is what D-0184 measured as better than two.
     The canary step is unchanged: `setWeight: 50` with one stable pod gives
     one canary pod next to it. T, P and C are measured on this set-up
     (one pod), so they are not comparable with amendment 4's numbers;
     each job still compares only with its own baselines.
   - **Bounded admission in the engine.** vLLM v0.34.0 has
     `--max-num-queued-reqs` (`vllm/config/scheduler.py`): above that many
     in-flight requests (waiting plus running) the API server answers **HTTP
     503**, "so the client can retry on another instance", and the check runs
     **before the response of a stream starts** (`_preflight` in
     `vllm/entrypoints/generate/base/serving.py`, called first by
     `create_completion`; read at v0.34.0 on 2026-12-02). The cap is
     approximate (requests admitted at the same instant may pass it). Every pod, in v1, v2-good and v2-bad, now runs
     with `--max-num-queued-reqs 8`. Why 8: about twice the per-replica knee
     measured on 2 cores (D-0181: 4-6), so that it should not bind on v1 at
     0.6 x C; on v2-bad (one request at a time) it caps the queue that the
     45 s drain has to empty when the canary is aborted. The 17 requests lost
     in amendment 4 were HTTP 200 streams with no first token: once the
     headers are out, no proxy or client can retry safely, so the queue has
     to be bounded before them. The calibration runs with the valve on, so C
     is the capacity with it.
   - **Client retries, the SDK default.** The replayer now retries a request
     that got a connection error, HTTP 429 or a 5xx before any response body,
     at most **2 times**, with exponential backoff from 0.5 s capped at 8 s
     and jitter: the defaults of the OpenAI Python SDK (`max_retries=2`). A
     stream that got HTTP 200 is never retried, whatever happens after
     (the SDK does not either). TTFT is measured from the first attempt, so a
     retry costs its latency in the SLI. A request fails only when every
     attempt failed. Calibration requests are not retried (step 7's code,
     unchanged). The report counts retried requests and the 503s seen.
   - **Pre-registered for this amendment.** H1 to H6 and every threshold are
     unchanged and judged again (H1 and H5 now with retries, as a client
     using the SDK sees them). Two more:
     - **H7 (memory).** 0 restarts of a model container in every rep of both
       jobs, baselines included. Refuted by one.
     - **H8 (bounded drain).** In bad-canary, 0 requests lost as HTTP 200
       without a first token, in both jobs. Refuted by one; if refuted, the
       queue the valve allows still does not drain in 45 s on that runner,
       and the report says how many were lost that way.
   The valve or the retries could hide a slow version from the analysis (fewer
   requests wait on the canary): H2 and H4 are judged as before and a change
   is reported, not explained away.
6. **2026-12-03, before any run under it: ROADMAP step 7c (platform-notes
   D-0191), a new workload kind, the platform's operator.** Amendment 5
   proved the canary path on hand-written pods. What a team on this platform
   actually gets is a Deployment written by vllm-coldstart-operator from a
   `VllmService`. This amendment measures that Deployment's rolling update,
   unchanged, in the same bench.
   - **What the operator v0.18.0 writes** (`src/main.rs` at the tag, read
     2026-12-03): `maxSurge 1`, `maxUnavailable 0`; preStop `sleep` 110 s and
     grace 120 s on a CPU pod; memory request = limit; **CPU as a request
     only, no limit** (so the pod is Burstable and the static CPU manager
     gives it no exclusive core); **no `--shutdown-timeout`** (vLLM v0.34.0
     default 0: in-flight requests are aborted at SIGTERM, which comes after
     the 110 s preStop) and **no `--max-num-queued-reqs`**; a startup probe that
     sends one 16-token completion; its own Service and a default-deny
     NetworkPolicy. These are measured as shipped: nothing is added through
     `extraArgs` beyond what pins the model and matches the bench (revision,
     `--dtype bfloat16`, `--max-model-len 2048`, `--kv-cache-memory-bytes
     536870912`; `warmupStrategy: Eager` gives `--enforce-eager`).
   - **Set-up.** The operator is installed from its chart at the tag
     v0.18.0 (as `experiments/kind-serving` does), with the NetworkPolicy's
     metrics namespace set to the bench's namespace so that the replayer and
     Prometheus may reach the pods. The `VllmService` is named `model`, so the
     operator's Service has the bench's name and selector; 1 replica, `cpu:
     "1"`, `memory: 6Gi`, as amendment 5. v2-good changes one environment
     variable, v2-bad adds `--max-num-seqs 1`, through the `VllmService`,
     which the operator turns into a new pod template. Prometheus also scrapes
     the operator's pods (they carry no scrape annotation); the version of an
     operator pod is read from its environment, since the operator sets no
     `version` label.
   - **Jobs.** Two jobs, opposite orders, each on one runner after one
     calibration on the operator's v1 pod: baseline, `op-good-rolling`,
     `op-bad-rolling`, baseline (job 1) and the reverse (job 2). The client
     retries as in amendment 5. Runner rules unchanged.
   - **Pre-registered.**
     - **H9 (operator drain).** 0 failed requests started while the operator's
       rollout moves pods, in both arms of both jobs (H5 on the operator).
     - **H10 (operator good rollout).** op-good-rolling: 0 failed requests in
       the whole replay and a span budget at most 1.5 x the job's baseline (H4
       on the operator), both jobs.
     - **H11 (operator memory).** 0 restarts of a model container in every rep,
       baselines included.
     Recorded, not judged: the pods' QoS class and the cores the vLLM process
     may run on. If H9-H11 hold, the operator's rolling update is zero
     downtime for a good version as shipped, and `--shutdown-timeout` and the
     admission cap are hardening; if one fails, the cause goes to an operator
     release (v0.19.0) with its own test and ADR.
7. **2026-12-03, before any run under it: the operator's fix (platform-notes
   D-0193, D-0194; vllm-coldstart-operator v0.19.0, ADR-0029).** Amendment 6
   refuted H10: v0.18.0's good rollout lost nothing but burned 5.6-6.6 x the
   baseline's budget through TPOT, its Burstable pods sharing cores 0-3.
   v0.19.0 adds `spec.cpuPolicy: Exclusive` (CPU limit = request, so the
   pod is Guaranteed and the static CPU manager gives it its own core) and
   `--shutdown-timeout 5` on every serving pod (grace 120 s - preStop 110 s
   - 5 s exit margin).
   - **What changes, and only this:** `OPERATOR_VERSION` v0.19.0 (chart and
     image at the tag) and `cpuPolicy: Exclusive` on the `VllmService`
     (`OPERATOR_CPU_POLICY`, default Exclusive). Everything else is amendment
     6: `cpu: "1"`, `memory: 6Gi`, the same `extraArgs` and `env` (no
     `VLLM_CPU_NUM_OF_RESERVED_CPU`, no OpenMP binding set by the bench:
     the product's defaults), the same two jobs and arms, the same client.
   - **Pre-registered.**
     - **H12 (operator good rollout, exclusive cores).** op-good-rolling: 0
       failed requests in the whole replay and a span budget at most 1.5 x
       the job's baseline, both jobs (H10 again, now on v0.19.0).
     - **H9 and H11 again** on v0.19.0: 0 failed requests started while the
       rollout moves pods; 0 restarts of a model container in every rep.
     - **H13 (isolation is real).** Every operator pod is QoS `Guaranteed`
       with a `Cpus_allowed_list` of one core, and the stable and surge pods
       do not share it (from the per-rep logs). If H13 fails, H12 says
       nothing about the fix and the run is not valid for it.
     Recorded, not judged: `--shutdown-timeout 5` in the pods' arguments.
     If H12 holds, the operator's rolling update is zero downtime for a good
     version at the baseline's cost, the gap D-0193 named; if it fails with
     H13 holding, the cause is not the shared cores alone and goes back to
     the operator with what the records show.
     Run 1 (runs 47167114070 and 47167536296, 2026-12-03) logged the pods
     only at the start of each rep, so the stable pod's cores are recorded
     but the surge pod's are not: H13 is not shown there. From run 2 the
     rep also logs, once per model pod that runs during the replay (the
     surge pod included), its QoS, `Cpus_allowed_list` and the
     `--shutdown-timeout` value in its arguments. Same protocol otherwise;
     H13 is judged on run 2, H12, H9 and H11 on both runs.
