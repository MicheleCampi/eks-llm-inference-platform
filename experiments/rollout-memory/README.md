# Why two rollouts of the soak ran the VM out of memory, and the smallest change that stops it

Written 2026-12-26, before any run. Results go to
`docs/evidence/rollout-memory-<date>.md`; this file is not edited to fit
them: a change after the first measured run is a dated amendment at the end.
Cost: zero (kind on GitHub-hosted runners). It serves one decision: on
13 January 2027, whether the second soak (15-24 January, a CX53 again) may
start.

## Question

In the first soak (`docs/evidence/soak-2026-12-11.md`) two planned changes,
the slow version C6 on 16 December and the promotion C4 on 24 December, used
up the VM's memory: the kernel killed the router, DNS, telemetry and
controllers and left the model servers up (INC-004, INC-007). The second
soak plans more of these rollouts (C6 three times). Before it starts:

1. Why does a rollout of two replicas run more model copies than the VM can
   hold, when the Deployment says `maxSurge: 1`?
2. Does the action item the postmortems wrote first (memory limits on the
   kind nodes) stop it, or only look like it would?
3. What is the smallest change that keeps a rollout within three copies,
   with no loss of serving capacity, and what does it cost?

## What the soak's data says, and how sure it is

Checked on 26 December 2026 against the repository; the right column says
where each fact comes from.

| Fact | Source |
|---|---|
| The rollouts of C6 (16/12 19:20:05) and C4 (24/12 07:19:05) were followed by out-of-memory kills on the whole VM (`global_oom`, `CONSTRAINT_NONE`) at 19:25:07 and 19:37:22, and at 07:24:09 and 07:33:27 | INC-004, INC-007, from the host's kernel log read before the VM was deleted (the log itself stays on optim-dev `~/soak-report`, not in the repository) |
| The CPU explanation of 23 December is refuted: 2.9-4.5 cores of 16 in use around the gap | INC-004, Prometheus export of 26/12 |
| Victims were small platform processes (Envoy, endpoint picker, CoreDNS x2, Alloy, Kyverno, bridge, operator); no vLLM process was killed | INC-007 timeline, `lastState` |
| vLLM's working set: about 7.0-7.6 GiB of its 8 GiB limit; each model worker's kind node about 7.5 GB of the VM's 31 GB; no swap; no memory limit on the kind nodes | evidence "During the soak", H4 |
| 121 errors in 20 minutes on 24/12 (105 DNS lookups), 380 on 16/12; nothing paged on 24/12 | INC-007, INC-004, `results.json` |
| Rollouts that did **not** run out of memory: the C6 rollback at 01:20 (old copies were the slow version, about 7.0 GiB) and C5 (the new pod never started vLLM: its signature check failed) | the 26/12 reading of the kernel log (only 16/12 and 24/12, plus C11's own pods on 21/12); not re-read for this protocol |

So the cause is memory, the trigger is a rollout of the model, and the
margin is small: one rollout with slightly smaller copies passed.

## Why four copies (the mechanism, from the code)

The soak's `VllmService` is turned into a Deployment by
vllm-coldstart-operator v0.24.0 (`src/main.rs` at tag v0.24.0):

- `maxSurge: 1`, `maxUnavailable: 0`, declared on purpose (lines 658-674);
- a pre-stop sleep of 110 s and a termination grace of 120 s on every
  serving pod, so a stream in flight can finish (ADR-0019; lines 88-97, 590);
- memory request = limit, Guaranteed QoS.

The Deployment controller counts a terminating pod out of the rollout's
budget as soon as its deletion starts: with the default
`podReplacementPolicy` of a RollingUpdate (`TerminationStarted`, KEP-5882,
alpha in Kubernetes 1.36) the total "can exceed `.spec.replicas +
maxSurge`". With two replicas the rollout therefore goes:

1. new copy 1 created: old 1, old 2, new 1 (three copies);
2. new 1 Ready, old 1 starts its 120 s of grace **and new copy 2 is created
   at once**: old 1 (still holding its memory), old 2, new 1, new 2. If the
   new copy takes its memory within 120 s, four full copies coexist;
3. new 2 Ready, old 2 starts its grace; old 1 is gone by then.

Four copies of about 7.5 GB plus the rest of the cluster exceed 31 GB; three
fit with room to spare. The first soak's `maxSurge: 1, maxUnavailable: 0`
**was already this setting**: the action item that asks for it describes
what ran, and cannot be the fix. Each model worker holds two copies at its
peak (its old and its new one), so a per-node memory limit sized for two
copies does not prevent the fourth either; the arithmetic says it only
moves the kill, the runs below test it.

## Candidate fixes and the one tested

| Candidate | Why not, or why |
|---|---|
| Memory limits on the kind nodes (postmortems' first action item) | Each node must hold two copies at some point; the VM still sees four. **Tested as arm P**, the plausible fix |
| `podReplacementPolicy: TerminationComplete` (KEP-5882) | The upstream answer to this exact gap, but alpha in 1.36 (feature gates on the API server and the controller manager), not available on EKS, and the Deployment belongs to the operator. Named, not taken |
| `maxSurge: 0, maxUnavailable: 1` | One replica serves during the whole rollout, the damage of INC-004 at peak; and a new copy can still overlap a terminating one. Not taken |
| Smaller copies (KV cache, eager mode) or a larger VM | vLLM already uses 7.0-7.6 of 8 GiB; a 64 GB host is outside the 12 EUR cap of the second soak. Not taken |
| **A ResourceQuota on the model's namespace, `requests.memory` = 3.5 copies** | A quota counts a pod until it is gone, terminating pods included (`QuotaV1Pod`, `pkg/quota/v1/evaluator/core/pods.go`: only a pod past its deletion time plus grace is dropped). The ReplicaSet's create of the fourth copy is refused ("exceeded quota") and retried until the old copy has left. One object, a GA API that EKS has, no operator change. **Tested as arm Q** |

What the quota costs, said before measuring it: the second step of a
rollout waits for the old copy's grace (up to 120 s) plus the ReplicaSet
controller's retry back-off; `FailedCreate` events appear on every rollout,
which is expected and not an incident; every pod of the namespace must
declare a memory request (the soak's driver, router and calibration pods
already do); a quota sized in copies must change when the copy's limit does.

## Set-up (fixed here)

- **Runner:** `ubuntu-24.04` GitHub-hosted (4 vCPU, 16 GB), one fresh runner
  and cluster per run.
- **The VM:** docker is configured (`cgroup-parent`) to put every container
  under one cgroup, so the four kind nodes share one memory limit as they
  shared the CX53's RAM, without swap (`memory.swap.max` 0). An overrun is a
  memory-cgroup out-of-memory kill (`CONSTRAINT_MEMCG`) instead of a global
  one; the kernel chooses the victim by the same score (memory plus
  `oom_score_adj`, the kubelet's QoS-based value).
- **The VM's size, by rule:** S0 is the VM cgroup's `memory.current` with no
  model copy, S2 with the two replicas in steady state, both read 20-30 s
  after dropping the file cache; the copy size is C = (S2 - S0) / 2; the
  limit is **S2 + 1.5 C**. Three copies fit with half a copy to spare, four
  exceed by half a copy: the relation the soak showed (four ran out, three
  did not), not the soak's absolute sizes.
- **Cluster:** kind and node image as `experiments/soak/versions.env`
  (Kubernetes 1.36.4); one control plane, `system` worker, two `model`
  workers labelled `zone-a` and `zone-b`, as the soak. No CPU pinning.
- **Operator:** vllm-coldstart-operator **v0.24.0**, the soak's, from its OCI
  chart with the cosign signature and the chart's SHA-256 verified.
- **The model copy (twin):** `twin.py`, installed as the image's `vllm`, so
  the operator's own pod spec starts it. It takes 2048 MiB of anonymous
  memory evenly over its first 60 s and is Ready from 90 s (through the
  operator's real startup probe); it exits on SIGTERM. Limit 2560Mi
  (request = limit, Guaranteed, `cpuPolicy: Exclusive`, 1 core). Both times
  are inside the 120 s grace, as the soak's rollouts must have been to reach
  four copies (the kills came about 5 minutes after each start). The
  `VllmService` is the soak's (`manifests/vllmservice.yaml`), without the
  signed model.
- **Traffic:** `driver.py` on the system worker, 4 requests/s, a new DNS
  lookup and connection per request (as the soak's driver), 10 s timeout,
  every request logged.
- **The rollout:** the `VllmService`'s pod template changes (revision A to
  B), as a promotion does. One rollout per run; sampling from 60 s before
  to 60 s after it ends (or 900 s).

## Arms

| Arm | Besides the VM limit |
|---|---|
| **A** (as the soak) | nothing |
| **P** (the plausible fix) | `docker update --memory` on each kind node: a model worker gets its steady usage plus 1.25 C (its replica and one extra copy), the others 1.5 times their steady usage |
| **Q** (the candidate fix) | `manifests/quota.yaml`: `requests.memory` 8960Mi = 3.5 x 2560Mi in the namespace `soak` |

Three runs of each arm (label `measure` or on demand), each on its own
runner; a smoke run of each arm on every push checks the mechanics and
counts for nothing.

## Measurements (`poll.py`, `analyze.py`)

Once a second, from the runner outside the VM: the VM cgroup's memory and
`oom_kill` counter; for every model pod its readiness, deletion, container
state and its own cgroup's memory. A copy is **running** when its container
runs and **full** at 90 % of 2048 MiB. After the run: the kernel's
`oom-kill` lines (victim, its pod), the driver's log, events, the final
objects.

## Hypotheses (pass rules fixed here)

| | Hypothesis | Holds if |
|---|---|---|
| H1 | The mechanism: arm A reaches four full copies | in every A run, 4 full copies at once for at least 30 s |
| H2 | The fault is reproduced: arm A runs out of memory, and the platform dies first | in every A run, at least 1 OOM kill, at least 1 client error, and the first victim is not a model copy |
| H3 | Node memory limits are not the fix | in every P run 4 full copies at once, and in at least 2 of 3 an OOM kill or a client error |
| H4 | The quota keeps the rollout within three copies without losing capacity | in every Q run: at most 3 running copies, 0 OOM kills, 0 client errors, never fewer than 2 Ready replicas not terminating from the start to the end of the rollout |
| H5 | The quota's cost is acceptable | in every Q run the rollout ends within 600 s, the two replicas end on two nodes, the `VllmService` is `Ready` |

## What this cannot show

- kind on a 4-core runner is not the CX53: the VM's size is set by the rule
  above, so whether three real copies fit in 31 GB with the soak's other
  components is **not** shown here. That needs one measurement on the soak
  host (below).
- The twin is not vLLM: no compute, no page cache of weights, no init
  containers, a memory curve fixed in advance. The mechanism (counting) and
  the fix (quota admission) do not depend on what the process does with its
  memory; the timing does, and it is chosen inside the grace on purpose.
- The cluster has fewer small processes than the soak's (no router,
  Kyverno, Alloy, MLflow): in arm A the kernel may run out of small victims
  and kill a model copy too. The list of victims is reported, not predicted
  beyond the first.
- A memory-cgroup kill is not a global one; the victim rule is the same.
- Three runs per arm on shared runners: a pass is three of three, not a rate.

## Decision for 13 January 2027

- **Yes, the second soak starts on 15 January** if H2 holds (the test sees
  the fault), H4 and H5 hold in 3 of 3, and on the soak host, during phase 0,
  one promotion with the quota keeps the host's `MemAvailable` above 2 GB at
  its lowest (the measurement this experiment cannot make).
- **No, move the date** if H2 is refuted (the test cannot see the fault, so
  a pass of Q would prove nothing: find a faithful reproduction first), if
  H4 or H5 fails in any run (find the next candidate), or if the phase-0
  promotion on the host goes below 2 GB.
- Either way the result goes into the second soak's protocol as a proposal
  to Michele; this experiment does not change that protocol.

## Amendments

1. **2026-12-26, after the smoke runs of each arm and before any measured
   run.** The smoke runs (workflow run 51992359103, one per arm, count for
   nothing) found two things; this amendment acts on both, and replaces the
   hypothesis table above where they differ.
   - **H1 and H3 could not hold by construction.** The VM holds 3.5 copies,
     so four *full* copies can never coexist: smoke A had four copies
     running at once and at most three full, with 11 OOM kills. What the
     mechanism predicts is four copies **running** (containers up) at once.
     H1 now holds if in every A run four model copies run at once for at
     least 30 s; H3 asks for four running copies in every P run (and still
     an OOM kill or a client error in at least 2 of 3). "Full" stays in the
     table as reported data.
   - **The quota alone can lose the zone spread.** Smoke Q held three
     copies, 0 OOM kills, 0 errors, two Ready replicas throughout, and
     ended with **both replicas on one node**. The scheduler's spread does
     not count a terminating pod (`countPodsMatchSelector`, "Bypass
     terminating Pod", kubernetes #87621), and the constraint is only a
     filter (`DoNotSchedule` has no score). Without the quota the second new
     copy is created while the old one still holds its node's CPU and
     memory, so resource scoring sends it to the other node; with the quota
     it is created after the old copy has left, both nodes tie, and either
     can win. One replica per zone is part of the service's design
     (`zoneSpread: Required`), so this is a defect of the candidate, found
     before measuring. **New arm R** = arm Q plus `matchLabelKeys:
     [pod-template-hash]` on the operator's spread constraint
     (`manifests/spread-patch.yaml`, server-side apply under its own field
     manager, before the steady state): the spread then counts only pods of
     the incoming pod's revision, so the second new copy must go to the zone
     the first one is not in. Not standard, said here: a field patched into
     an object the operator owns; the standard way is the operator setting
     `matchLabelKeys` itself (one field in `src/main.rs`, a change to
     vllm-coldstart-operator, outside this experiment).
   - Arms are now A, P, Q, R, three runs each. **H4** must hold in every Q
     **and** every R run. **H5** is judged on **R** only. For Q the number
     of runs that end on one node is reported, with no rule (two equal
     choices: about half is expected). The decision for 13 January uses R.
